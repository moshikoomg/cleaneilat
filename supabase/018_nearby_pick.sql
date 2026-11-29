-- 018: smart filtering around the property + booking with a chosen cleaner
alter table public.tasks add column if not exists preferred_cleaner uuid references public.profiles(id);

-- price a cleaner asks, by property type (vacation apt = vacation-round rate when set)
create or replace function public.fn_cleaner_price(c cleaners, p_ptype text, p_hours numeric, p_urgency text)
returns int language sql stable set search_path = public as $$
  select round(
    (case when p_ptype = 'vacation_apt' and c.vacation_rate is not null then c.vacation_rate else c.hourly_rate * p_hours end)
    * (case when p_urgency = 'urgent' then (select greatest(1, s.rate_urgent / nullif(s.rate_scheduled, 0)) from settings s where s.id = 1) else 1 end))::int
$$;

-- up to 4 nearby cleaners free in the window. Positions are approximate (zone centre + small fixed offset), never home addresses.
create or replace function public.cleaners_nearby_public(p_lat double precision, p_lng double precision, p_date date, p_time time,
  p_hours numeric, p_ptype text, p_urgency text default 'urgent')
returns table (cid uuid, first_name text, rating numeric, rating_count int, km numeric, price int, lat double precision, lng double precision, on_call boolean)
language plpgsql stable security definer set search_path = public as $$
declare v_start time; v_end time; v_hours numeric := least(greatest(coalesce(p_hours, 3), 1), 12);
begin
  if p_lat is null or p_lng is null or p_lat not between 29.45 and 29.65 or p_lng not between 34.85 and 35.05 then return; end if;
  if p_date is null or p_date < fn_today() or p_date > fn_today() + 60 then return; end if;
  v_start := coalesce(p_time, case when p_date = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end);
  v_end := case when extract(epoch from v_start) / 60 + v_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (v_hours * 60)::int) end;
  return query
  select x.id, x.fname, x.rating, x.rating_count, round(x.d::numeric, 1), x.price,
         x.zlat + ((('x' || substr(md5(x.id::text), 1, 4))::bit(16)::int % 100) - 50) / 40000.0,
         x.zlng + ((('x' || substr(md5(x.id::text), 5, 4))::bit(16)::int % 100) - 50) / 35000.0,
         x.on_call
  from (
    select distinct on (p.id) p.id, split_part(coalesce(c.full_name, p.full_name, ''), ' ', 1) fname,
           round(coalesce(p.rating, 0)::numeric, 1) rating, coalesce(p.rating_count, 0)::int rating_count,
           fn_cleaner_price(c, coalesce(p_ptype, 'vacation_apt'), v_hours, p_urgency) price,
           z.lat zlat, z.lng zlng, p.on_call,
           12742 * asin(sqrt(power(sin(radians(z.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(z.lat)) * power(sin(radians(z.lng - p_lng) / 2), 2))) d
    from cleaners c join profiles p on p.id = c.id join eilat_zones z on z.key = any (c.zones)
    where c.status = 'approved' and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
      and coalesce(p_ptype, 'vacation_apt') = any (c.work_types)
      and (c.available_days is null or c.available_days = '{}' or extract(dow from p_date)::int = any (c.available_days))
      and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = p_date and o.status not in ('cancelled','approved','submitted')
                      and o.window_start < v_end and coalesce(o.window_end, '23:59') > v_start)
    order by p.id, d
  ) x
  where x.d <= 6
  order by x.d, x.on_call desc, x.price
  limit 4;
end $$;
grant execute on function public.cleaners_nearby_public(double precision, double precision, date, time, numeric, text, text) to anon, authenticated;

-- tier 1 goes to the chosen cleaner alone; after tier2_after_sec everyone eligible gets it (unchanged)
create or replace function public.fn_broadcast_targets(p_task uuid, p_tier integer)
returns setof uuid language sql stable security definer set search_path = public as $$
  select x.id from (
    select p.id, c.hourly_rate
    from tasks t join apartments a on a.id = t.apartment_id cross join settings s, profiles p left join cleaners c on c.id = p.id
    where t.id = p_task and s.id = 1 and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
      and coalesce(c.status, 'approved') = 'approved'
      and coalesce(a.property_type, 'vacation_apt') = any (coalesce(c.work_types, p.work_types))
      and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = t.task_date and o.status not in ('cancelled','approved','submitted')
                      and o.window_start < coalesce(t.window_end, '23:59') and coalesce(o.window_end, '23:59') > coalesce(t.window_start, '00:00'))
      and (p_tier >= 2
           or (t.preferred_cleaner is not null and p.id = t.preferred_cleaner)
           or (t.preferred_cleaner is null and p.on_call
            and (c.available_days is null or c.available_days = '{}' or extract(dow from t.task_date)::int = any (c.available_days))
            and (a.zone = any (coalesce(c.zones, array[p.zone]))
                 or coalesce((select min(fn_zone_km(z, a.zone)) from unnest(coalesce(c.zones, array[p.zone])) z), 99) <= s.tier1_km)))
    order by c.hourly_rate nulls last
    limit case when p_tier >= 2 then 100000 else 5 end) x $$;

create or replace function public.book_cleaning_pick(p_apt uuid, p_date date, p_time time, p_urgency text, p_hours numeric, p_note text, p_cleaner uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare a apartments; s settings; c cleaners; v_total numeric; v_fee numeric; v_id uuid; v_start time; v_rate numeric; v_ok boolean;
begin
  if p_cleaner is null then return book_cleaning(p_apt, p_date, p_time, p_urgency, p_hours, p_note, null); end if;
  if not fn_owns_apartment(p_apt) then raise exception 'הנכס לא שייך לך'; end if;
  if p_urgency not in ('scheduled','urgent') then raise exception 'סוג הזמנה לא תקין'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 12 then raise exception 'משך הניקיון: בין שעה ל-12 שעות'; end if;
  if p_date < fn_today() or p_date > fn_today() + 60 then raise exception 'בחרו תאריך מהיום ועד חודשיים קדימה'; end if;
  if (select count(*) from tasks where requested_by = auth.uid() and created_at > now() - interval '1 hour') >= 10 then raise exception 'יותר מדי הזמנות בשעה האחרונה'; end if;
  select * into a from apartments where id = p_apt; select * into s from settings where id = 1;
  select * into c from cleaners where id = p_cleaner and status = 'approved';
  if c.id is null then return book_cleaning(p_apt, p_date, p_time, p_urgency, p_hours, p_note, null); end if;
  v_total := fn_cleaner_price(c, coalesce(a.property_type, 'vacation_apt'), p_hours, p_urgency);
  v_fee := round(v_total * s.platform_fee_pct / 100);
  v_rate := c.hourly_rate;
  v_start := coalesce(p_time, case when p_date = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end);
  insert into tasks (apartment_id, task_date, window_start, window_end, status, source, requested_by, request_note, is_urgent,
                     urgency, est_hours, hourly_rate, total_client_price, cleaner_payout, platform_fee, price,
                     broadcast_status, broadcast_tier, broadcast_at, offer_status, preferred_cleaner)
  values (p_apt, p_date, v_start,
          case when extract(epoch from v_start) / 60 + p_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (p_hours * 60)::int) end,
          'pending', 'host', auth.uid(), nullif(trim(p_note), ''), p_urgency = 'urgent', p_urgency, p_hours, v_rate,
          v_total, v_total - v_fee, v_fee, v_total - v_fee, 'broadcasting', 1, now(), 'none', p_cleaner)
  returning id into v_id;
  select exists (select 1 from fn_broadcast_targets(v_id, 1) t where t = p_cleaner) into v_ok;
  if v_ok then perform fn_broadcast_push(v_id, 1);
  else update tasks set preferred_cleaner = null, broadcast_tier = 2 where id = v_id; perform fn_broadcast_push(v_id, 2); end if;
  return v_id;
end $$;
revoke all on function public.book_cleaning_pick(uuid, date, time, text, numeric, text, uuid) from public, anon;
grant execute on function public.book_cleaning_pick(uuid, date, time, text, numeric, text, uuid) to authenticated;
revoke all on function public.fn_cleaner_price(cleaners, text, numeric, text) from public, anon;
