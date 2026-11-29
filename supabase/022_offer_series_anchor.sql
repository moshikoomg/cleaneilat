-- 022: owner's free offer (hidden sanity guard), flexible timing (several days / whole week / weekly),
--      units per address, cleaner anchor point + priority radius, mobility, richer cleaner cards.

alter table public.tasks add column if not exists offer_price int, add column if not exists units int not null default 1,
  add column if not exists series_id uuid;
alter table public.cleaners add column if not exists anchor_lat double precision, add column if not exists anchor_lng double precision,
  add column if not exists radius_km numeric not null default 3, add column if not exists mobility text;
alter table public.cleaners add constraint cleaners_radius_chk check (radius_km between 1 and 5);
alter table public.cleaners add constraint cleaners_mobility_chk check (mobility is null or mobility in ('car','scooter','bike','public','walk'));
alter table public.cleaners add constraint cleaners_anchor_chk check (anchor_lat is null or (anchor_lat between 29.45 and 29.65 and anchor_lng between 34.85 and 35.05));

-- existing cleaners: anchor at their first neighbourhood, 3 km
update public.cleaners c set anchor_lat = z.lat, anchor_lng = z.lng
  from public.eilat_zones z where c.anchor_lat is null and z.key = c.zones[1];

create table if not exists public.order_series (
  id uuid primary key default gen_random_uuid(),
  apartment_id uuid not null references public.apartments(id),
  host_id uuid not null references public.profiles(id),
  weekdays int[] not null, start_time time, hours numeric not null, units int not null default 1, offer_price int not null,
  note text, preferred_cleaner uuid references public.profiles(id), active boolean not null default true,
  created_at timestamptz not null default now());
alter table public.order_series enable row level security;
create policy order_series_own on public.order_series for select using (host_id = auth.uid() or fn_is_admin());

create or replace function public.fn_km(la1 double precision, lo1 double precision, la2 double precision, lo2 double precision)
returns double precision language sql immutable as $$
  select 12742 * asin(sqrt(power(sin(radians(la2 - la1) / 2), 2) + cos(radians(la1)) * cos(radians(la2)) * power(sin(radians(lo2 - lo1) / 2), 2)))
$$;

-- hidden guard against unrealistic offers (thresholds are never shown to users)
create or replace function public.fn_offer_ok(p_offer numeric, p_hours numeric, p_units int)
returns boolean language sql immutable as $$
  select p_offer is not null and p_offer between 60 and 30000
     and p_offer / greatest(coalesce(p_hours, 3) * greatest(coalesce(p_units, 1), 1), 1) between 35 and 320
$$;
create or replace function public.offer_check(p_offer numeric, p_hours numeric, p_units int)
returns boolean language sql stable security definer set search_path = public as $$ select fn_offer_ok(p_offer, p_hours, p_units) $$;
grant execute on function public.offer_check(numeric, numeric, int) to anon, authenticated;
revoke all on function public.fn_offer_ok(numeric, numeric, int) from public, anon;

-- up to 4 best cleaners for an offer: within budget first, then those whose priority radius covers the pin, then distance.
-- Nobody free that day -> the nearest following day (tier 3). Positions shown are approximate (±~400 m), never the anchor itself.
create or replace function public.cleaners_offer_public(p_lat double precision, p_lng double precision, p_date date, p_time time,
  p_hours numeric, p_units int, p_ptype text, p_urgency text, p_offer int)
returns table (cid uuid, full_name text, avatar_url text, rating numeric, rating_count int, km numeric, price int,
               lat double precision, lng double precision, tier int, free_day date, in_budget boolean, priority boolean,
               jobs int, clients int, mobility text, verified boolean)
language plpgsql stable security definer set search_path = public as $$
declare v_hours numeric := least(greatest(coalesce(p_hours, 3), 1), 12); v_units int := least(greatest(coalesce(p_units, 1), 1), 20);
        d date; v_start time; v_end time; n int;
begin
  if p_lat is null or p_lng is null or p_lat not between 29.45 and 29.65 or p_lng not between 34.85 and 35.05 then return; end if;
  if p_date is null or p_date < fn_today() or p_date > fn_today() + 60 then return; end if;
  for i in 0..14 loop
    d := p_date + i;
    v_start := case when i = 0 then coalesce(p_time, case when d = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end)
                    else coalesce(p_time, '09:00') end;
    v_end := case when extract(epoch from v_start) / 60 + v_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (v_hours * 60)::int) end;
    return query
    select x.id, x.full_name, x.avatar_url, x.rating, x.rating_count, round((x.dist * 2)::numeric) / 2, x.price,
           x.alat + ((('x' || substr(md5(x.id::text), 1, 4))::bit(16)::int % 100) - 50) / 12000.0,
           x.alng + ((('x' || substr(md5(x.id::text), 5, 4))::bit(16)::int % 100) - 50) / 10500.0,
           case when i > 0 then 3 when x.dist <= 3 then 1 else 2 end, d,
           p_offer is null or x.price <= p_offer, x.dist <= x.radius_km, x.jobs, x.clients, x.mobility, true
    from (
      select p.id, coalesce(nullif(trim(c.full_name), ''), p.full_name) full_name, p.avatar_url,
             round(coalesce(p.rating, 0)::numeric, 1) rating, coalesce(p.rating_count, 0)::int rating_count,
             fn_cleaner_price(c, coalesce(p_ptype, 'vacation_apt'), v_hours, p_urgency) * v_units price,
             coalesce(c.anchor_lat, z.lat) alat, coalesce(c.anchor_lng, z.lng) alng, c.radius_km, c.mobility,
             fn_km(p_lat, p_lng, coalesce(c.anchor_lat, z.lat), coalesce(c.anchor_lng, z.lng)) dist,
             (select count(*) from tasks t where t.primary_cleaner = p.id and t.status in ('submitted','approved'))::int jobs,
             (select count(distinct a.host_id) from tasks t join apartments a on a.id = t.apartment_id where t.primary_cleaner = p.id and t.status in ('submitted','approved'))::int clients
      from cleaners c join profiles p on p.id = c.id left join eilat_zones z on z.key = c.zones[1]
      where c.status = 'approved' and c.invoice_ok and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
        and coalesce(c.anchor_lat, z.lat) is not null and c.hourly_rate is not null
        and coalesce(p_ptype, 'vacation_apt') = any (c.work_types)
        and (c.available_days is null or c.available_days = '{}' or extract(dow from d)::int = any (c.available_days))
        and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = d and o.status not in ('cancelled','approved','submitted')
                        and o.window_start < v_end and coalesce(o.window_end, '23:59') > v_start)
    ) x
    order by (p_offer is null or x.price <= p_offer) desc, (x.dist <= x.radius_km) desc, x.dist, x.price
    limit 4;
    get diagnostics n = row_count;
    exit when n > 0;
  end loop;
end $$;
grant execute on function public.cleaners_offer_public(double precision, double precision, date, time, numeric, int, text, text, int) to anon, authenticated;

-- wave 1: the chosen cleaner alone; otherwise cleaners within the offer, closest first (priority radius first), max 5.
-- wave 2 (after tier2_after_sec): every eligible cleaner, at the offered price.
create or replace function public.fn_broadcast_targets(p_task uuid, p_tier integer)
returns setof uuid language sql stable security definer set search_path = public as $$
  select x.id from (
    select p.id, c.hourly_rate,
           fn_km(coalesce(a.lat, az.lat), coalesce(a.lng, az.lng), coalesce(c.anchor_lat, cz.lat), coalesce(c.anchor_lng, cz.lng)) dist, c.radius_km
    from tasks t join apartments a on a.id = t.apartment_id left join eilat_zones az on az.key = a.zone cross join settings s,
         profiles p left join cleaners c on c.id = p.id left join eilat_zones cz on cz.key = coalesce(c.zones[1], p.zone)
    where t.id = p_task and s.id = 1 and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
      and coalesce(c.status, 'approved') = 'approved'
      and coalesce(a.property_type, 'vacation_apt') = any (coalesce(c.work_types, p.work_types))
      and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = t.task_date and o.status not in ('cancelled','approved','submitted')
                      and o.window_start < coalesce(t.window_end, '23:59') and coalesce(o.window_end, '23:59') > coalesce(t.window_start, '00:00'))
      and (p_tier >= 2
           or (t.preferred_cleaner is not null and p.id = t.preferred_cleaner)
           or (t.preferred_cleaner is null and t.offer_price is not null and c.hourly_rate is not null
               and (c.available_days is null or c.available_days = '{}' or extract(dow from t.task_date)::int = any (c.available_days))
               and (t.urgency <> 'urgent' or p.on_call)
               and fn_cleaner_price(c, coalesce(a.property_type, 'vacation_apt'), coalesce(t.est_hours, 3), t.urgency) * coalesce(t.units, 1) <= t.offer_price)
           or (t.preferred_cleaner is null and t.offer_price is null and p.on_call
               and (c.available_days is null or c.available_days = '{}' or extract(dow from t.task_date)::int = any (c.available_days))
               and (a.zone = any (coalesce(c.zones, array[p.zone]))
                    or coalesce((select min(fn_zone_km(z, a.zone)) from unnest(coalesce(c.zones, array[p.zone])) z), 99) <= s.tier1_km)))
  ) x
  order by (x.dist <= x.radius_km) desc nulls last, x.dist nulls last, x.hourly_rate nulls last
  limit case when p_tier >= 2 then 100000 else 5 end $$;

create or replace function public.fn_offer_task(p_apt uuid, p_date date, p_time time, p_hours numeric, p_units int, p_offer int,
  p_note text, p_voice text, p_cleaner uuid, p_series uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare s settings; v_fee int; v_id uuid; v_start time; v_urg text; v_ok boolean;
begin
  select * into s from settings where id = 1;
  v_urg := case when p_date = fn_today() and p_time is null then 'urgent' else 'scheduled' end;
  v_start := coalesce(p_time, case when p_date = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end);
  v_fee := round(p_offer * s.platform_fee_pct / 100);
  insert into tasks (apartment_id, task_date, window_start, window_end, status, source, requested_by, request_note, is_urgent,
                     urgency, est_hours, hourly_rate, total_client_price, cleaner_payout, platform_fee, price, voice_note_path,
                     broadcast_status, broadcast_tier, broadcast_at, offer_status, preferred_cleaner, offer_price, units, series_id)
  values (p_apt, p_date, v_start,
          case when extract(epoch from v_start) / 60 + p_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (p_hours * 60)::int) end,
          'pending', 'host', auth.uid(), nullif(trim(p_note), ''), v_urg = 'urgent', v_urg, p_hours, round(p_offer / p_hours / p_units),
          p_offer, p_offer - v_fee, v_fee, p_offer - v_fee, p_voice, 'broadcasting', 1, now(), 'none', p_cleaner, p_offer, p_units, p_series)
  returning id into v_id;
  if p_cleaner is not null and not exists (select 1 from fn_broadcast_targets(v_id, 1) x where x = p_cleaner) then
    update tasks set preferred_cleaner = null where id = v_id;
  end if;
  if fn_broadcast_push(v_id, 1) = 0 then update tasks set broadcast_tier = 2 where id = v_id; perform fn_broadcast_push(v_id, 2); end if;
  return v_id;
end $$;
revoke all on function public.fn_offer_task(uuid, date, time, numeric, int, int, text, text, uuid, uuid) from public, anon, authenticated;

-- one-time / several days / whole week: p_dates. Weekly: p_weekly = weekdays (0=Sunday), first 14 days generated now, the rest nightly.
create or replace function public.book_offer(p_apt uuid, p_dates date[], p_time time, p_hours numeric, p_units int, p_offer int,
  p_note text, p_voice text, p_cleaner uuid, p_weekly int[] default null)
returns uuid[] language plpgsql security definer set search_path = public as $$
declare v_ids uuid[] := '{}'; d date; v_series uuid; v_units int := coalesce(p_units, 1);
begin
  if not fn_owns_apartment(p_apt) then raise exception 'הנכס לא שייך לך'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 12 then raise exception 'משך הניקיון: בין שעה ל-12 שעות'; end if;
  if v_units < 1 or v_units > 20 then raise exception 'מספר יחידות לא תקין'; end if;
  if not fn_offer_ok(p_offer, p_hours, v_units) then raise exception 'ההצעה לא ריאלית לנכס כזה. נסו סכום אחר.'; end if;
  if p_voice is not null and p_voice !~ ('^' || p_apt::text || '/') then raise exception 'קובץ הקלטה לא תקין'; end if;
  if (select count(*) from tasks where requested_by = auth.uid() and created_at > now() - interval '1 hour') >= 30 then raise exception 'יותר מדי הזמנות בשעה האחרונה'; end if;
  if coalesce(array_length(p_weekly, 1), 0) > 0 then
    if exists (select 1 from unnest(p_weekly) w where w < 0 or w > 6) then raise exception 'ימים לא תקינים'; end if;
    insert into order_series (apartment_id, host_id, weekdays, start_time, hours, units, offer_price, note, preferred_cleaner)
    values (p_apt, auth.uid(), p_weekly, p_time, p_hours, v_units, p_offer, nullif(trim(p_note), ''), p_cleaner) returning id into v_series;
    for i in 0..13 loop
      d := fn_today() + i;
      if extract(dow from d)::int = any (p_weekly) and (d > fn_today() or p_time is null or p_time > (now() at time zone 'Asia/Jerusalem')::time) then
        v_ids := v_ids || fn_offer_task(p_apt, d, coalesce(p_time, '09:00'), p_hours, v_units, p_offer, p_note, p_voice, p_cleaner, v_series);
      end if;
    end loop;
    return v_ids;
  end if;
  if coalesce(array_length(p_dates, 1), 0) = 0 or array_length(p_dates, 1) > 7 then raise exception 'בחרו בין יום אחד ל-7 ימים'; end if;
  foreach d in array (select array_agg(distinct x order by x) from unnest(p_dates) x) loop
    if d < fn_today() or d > fn_today() + 60 then raise exception 'בחרו תאריך מהיום ועד חודשיים קדימה'; end if;
    v_ids := v_ids || fn_offer_task(p_apt, d, p_time, p_hours, v_units, p_offer, p_note, p_voice, p_cleaner, null);
  end loop;
  return v_ids;
end $$;
revoke all on function public.book_offer(uuid, date[], time, numeric, int, int, text, text, uuid, int[]) from public, anon;
grant execute on function public.book_offer(uuid, date[], time, numeric, int, int, text, text, uuid, int[]) to authenticated;

create or replace function public.series_tick() returns int language plpgsql security definer set search_path = public as $$
declare r record; d date; n int := 0;
begin
  for r in select * from order_series where active loop
    for i in 0..13 loop
      d := fn_today() + i;
      if extract(dow from d)::int = any (r.weekdays)
         and (d > fn_today() or coalesce(r.start_time, '09:00') > (now() at time zone 'Asia/Jerusalem')::time)
         and not exists (select 1 from tasks t where t.series_id = r.id and t.task_date = d) then
        perform set_config('request.jwt.claims', json_build_object('sub', r.host_id, 'role', 'authenticated')::text, true);
        perform fn_offer_task(r.apartment_id, d, coalesce(r.start_time, '09:00'), r.hours, r.units, r.offer_price, r.note, null, r.preferred_cleaner, r.id);
        n := n + 1;
      end if;
    end loop;
  end loop;
  return n;
end $$;
revoke all on function public.series_tick() from public, anon, authenticated;

create or replace function public.series_stop(p_series uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  update order_series set active = false where id = p_series and (host_id = auth.uid() or fn_is_admin());
  if not found then raise exception 'הסדרה לא נמצאה'; end if;
end $$;
grant execute on function public.series_stop(uuid) to authenticated;

-- cleaner: anchor point + priority radius + mobility
create or replace function public.cleaner_set_anchor(p_lat double precision, p_lng double precision, p_radius numeric, p_mobility text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_lat not between 29.45 and 29.65 or p_lng not between 34.85 and 35.05 then raise exception 'סמנו נקודה בתוך אילת'; end if;
  if p_radius not between 1 and 5 then raise exception 'רדיוס: בין 1 ל-5 ק״מ'; end if;
  if p_mobility is not null and p_mobility not in ('car','scooter','bike','public','walk') then raise exception 'אמצעי ניידות לא תקין'; end if;
  update cleaners set anchor_lat = p_lat, anchor_lng = p_lng, radius_km = p_radius, mobility = coalesce(p_mobility, mobility), updated_at = now()
   where id = auth.uid();
  if not found then raise exception 'קודם ממלאים את טופס ההצטרפות'; end if;
end $$;
revoke all on function public.cleaner_set_anchor(double precision, double precision, numeric, text) from public, anon;
grant execute on function public.cleaner_set_anchor(double precision, double precision, numeric, text) to authenticated;

select cron.schedule('series-tick', '41 2 * * *', 'select public.series_tick()');
