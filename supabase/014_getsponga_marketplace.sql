-- 014: GetSponga marketplace layer — property types, Eilat zones, hourly pricing with fee split,
-- tiered broadcast to cleaners with a race-safe "take job", push outbox, 2-photo close-out.
-- Additive only: existing tables, auth and flows keep working.

-- ═════════ zones (approximate areas; no live location) ═════════
create table if not exists public.eilat_zones (
  key text primary key, name text not null, lat double precision not null, lng double precision not null, sort int not null default 0
);
alter table public.eilat_zones enable row level security;
create policy zones_read on public.eilat_zones for select using (true);
insert into public.eilat_zones (key, name, lat, lng, sort) values
  ('north_beach', 'חוף צפוני והמלונות', 29.5540, 34.9640, 1),
  ('center', 'מרכז העיר', 29.5577, 34.9519, 2),
  ('old_city', 'העיר העתיקה', 29.5545, 34.9480, 3),
  ('dekalim', 'הדקלים', 29.5600, 34.9440, 4),
  ('ganim', 'גנים', 29.5630, 34.9480, 5),
  ('shahamon', 'שחמון', 29.5700, 34.9370, 6),
  ('tzeelim', 'צאלים', 29.5655, 34.9425, 7),
  ('yaelim', 'יעלים', 29.5520, 34.9390, 8),
  ('tzofit', 'צופית', 29.5480, 34.9430, 9),
  ('mitzpe_yam', 'מצפה ים', 29.5450, 34.9370, 10),
  ('ofir', 'אופיר', 29.5610, 34.9340, 11),
  ('south_coast', 'חוף דרומי ואלמוג', 29.5100, 34.9250, 12)
on conflict (key) do nothing;

create or replace function public.fn_zone_km(a text, b text) returns double precision
language sql stable security definer set search_path = public as $$
  select case when a is null or b is null then null else
    6371 * 2 * asin(sqrt(power(sin(radians(z2.lat - z1.lat) / 2), 2) + cos(radians(z1.lat)) * cos(radians(z2.lat)) * power(sin(radians(z2.lng - z1.lng) / 2), 2))) end
  from eilat_zones z1, eilat_zones z2 where z1.key = a and z2.key = b $$;

-- ═════════ properties & cleaners ═════════
alter table public.apartments add column if not exists property_type text;   -- vacation_apt | villa | building_lobby
alter table public.apartments add column if not exists zone text references public.eilat_zones(key);
update public.apartments set property_type = case when kind = 'building' then 'building_lobby' else 'vacation_apt' end where property_type is null;

alter table public.profiles add column if not exists zone text references public.eilat_zones(key);
alter table public.profiles add column if not exists on_call boolean not null default false;
alter table public.profiles add column if not exists on_call_at timestamptz;
alter table public.profiles add column if not exists work_types text[] not null default '{vacation_apt,villa,building_lobby}';

create or replace function public.set_on_call(p_on boolean, p_zone text default null) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if fn_role() is distinct from 'cleaner' then raise exception 'רק מנקים'; end if;
  update profiles set on_call = p_on, on_call_at = case when p_on then now() else on_call_at end,
                      zone = coalesce(p_zone, zone) where id = auth.uid();
  return p_on;
end $$;

create or replace function public.set_work_prefs(p_zone text, p_types text[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  if fn_role() is distinct from 'cleaner' then raise exception 'רק מנקים'; end if;
  if p_types is null or not (p_types <@ array['vacation_apt','villa','building_lobby']) then raise exception 'סוגי נכסים לא תקינים'; end if;
  update profiles set zone = p_zone, work_types = p_types where id = auth.uid();
end $$;

-- ═════════ pricing settings ═════════
alter table public.settings add column if not exists rate_scheduled numeric not null default 80;
alter table public.settings add column if not exists rate_urgent numeric not null default 100;
alter table public.settings add column if not exists platform_fee_pct numeric not null default 20;
alter table public.settings add column if not exists tier1_km numeric not null default 3;
alter table public.settings add column if not exists tier2_after_sec int not null default 120;

-- ═════════ task fields ═════════
alter table public.tasks add column if not exists urgency text;              -- scheduled | urgent
alter table public.tasks add column if not exists est_hours numeric;
alter table public.tasks add column if not exists hourly_rate numeric;
alter table public.tasks add column if not exists total_client_price numeric;
alter table public.tasks add column if not exists cleaner_payout numeric;
alter table public.tasks add column if not exists platform_fee numeric;
alter table public.tasks add column if not exists voice_note_path text;
alter table public.tasks add column if not exists broadcast_status text;     -- broadcasting | assigned | expired
alter table public.tasks add column if not exists broadcast_tier int;
alter table public.tasks add column if not exists broadcast_at timestamptz;
alter table public.tasks add column if not exists assigned_at timestamptz;
create index if not exists tasks_broadcast_idx on public.tasks (broadcast_status) where broadcast_status = 'broadcasting';

-- ═════════ push ═════════
create table if not exists public.push_subs (
  endpoint text primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  p256dh text not null, auth text not null,
  created_at timestamptz not null default now()
);
alter table public.push_subs enable row level security;
create policy push_own_read on public.push_subs for select to authenticated using (user_id = auth.uid());
create policy push_own_ins on public.push_subs for insert to authenticated with check (user_id = auth.uid());
create policy push_own_upd on public.push_subs for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- queued notifications; the push edge function sends unsent rows (calling it from outside only drains the queue)
create table if not exists public.push_outbox (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  title text not null, body text not null default '', url text not null default './',
  tag text, created_at timestamptz not null default now(), sent_at timestamptz, result text
);
alter table public.push_outbox enable row level security;   -- service role only

create table if not exists public.app_keys (name text primary key, value text not null);
alter table public.app_keys enable row level security;      -- service role only

create or replace function public.fn_kick_push() returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post('https://qmcvdjvnpaaclgestgtp.supabase.co/functions/v1/push', '{}'::jsonb, '{}'::jsonb, '{"Content-Type":"application/json"}'::jsonb, 8000);
exception when others then null;
end $$;

-- ═════════ broadcast ═════════
-- eligible cleaners for a task at a tier: approved, not blocked, does this property type, free at that time;
-- tier 1 = on call and within tier1_km of the property zone; tier 2 = everyone eligible.
create or replace function public.fn_broadcast_targets(p_task uuid, p_tier int) returns setof uuid
language sql stable security definer set search_path = public as $$
  select p.id from tasks t join apartments a on a.id = t.apartment_id cross join settings s, profiles p
  where t.id = p_task and s.id = 1 and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
    and coalesce(a.property_type, 'vacation_apt') = any (p.work_types)
    and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = t.task_date and o.status not in ('cancelled','approved','submitted')
                    and o.window_start < coalesce(t.window_end, '23:59') and coalesce(o.window_end, '23:59') > coalesce(t.window_start, '00:00'))
    and (p_tier >= 2 or (p.on_call and coalesce(fn_zone_km(p.zone, a.zone), 99) <= s.tier1_km)) $$;

create or replace function public.fn_broadcast_push(p_task uuid, p_tier int) returns int
language plpgsql security definer set search_path = public as $$
declare n int; t tasks; a apartments; z text;
begin
  select * into t from tasks where id = p_task; select * into a from apartments where id = t.apartment_id;
  select name into z from eilat_zones where key = a.zone;
  insert into push_outbox (user_id, title, body, url, tag)
  select x, case when t.urgency = 'urgent' then 'עבודה דחופה ליד' else 'עבודה חדשה' end,
         concat_ws(' · ', case a.property_type when 'villa' then 'וילה' when 'building_lobby' then 'לובי בניין' else 'דירת נופש' end, z,
                   to_char(t.est_hours, 'FM90.0') || ' שעות', '₪' || round(t.cleaner_payout)::text),
         './?job=' || t.id, 'job-' || t.id
  from fn_broadcast_targets(p_task, p_tier) x
  where not exists (select 1 from push_outbox o where o.user_id = x and o.tag = 'job-' || t.id);
  get diagnostics n = row_count;
  if n > 0 then perform fn_kick_push(); end if;
  return n;
end $$;

create or replace function public.book_cleaning(p_apt uuid, p_date date, p_time time, p_urgency text, p_hours numeric, p_note text, p_voice text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare a apartments; s settings; v_rate numeric; v_total numeric; v_fee numeric; v_id uuid; v_start time; v_n int;
begin
  if not fn_owns_apartment(p_apt) then raise exception 'הנכס לא שייך לך'; end if;
  if p_urgency not in ('scheduled','urgent') then raise exception 'סוג הזמנה לא תקין'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 12 then raise exception 'משך הניקיון: בין שעה ל-12 שעות'; end if;
  if p_date < fn_today() or p_date > fn_today() + 60 then raise exception 'בחרו תאריך מהיום ועד חודשיים קדימה'; end if;
  if p_voice is not null and p_voice !~ ('^' || p_apt::text || '/') then raise exception 'קובץ הקלטה לא תקין'; end if;
  if (select count(*) from tasks where requested_by = auth.uid() and created_at > now() - interval '1 hour') >= 10 then raise exception 'יותר מדי הזמנות בשעה האחרונה'; end if;
  select * into a from apartments where id = p_apt; select * into s from settings where id = 1;
  v_rate := case when p_urgency = 'urgent' then s.rate_urgent else s.rate_scheduled end;
  v_total := round(v_rate * p_hours); v_fee := round(v_total * s.platform_fee_pct / 100);
  v_start := coalesce(p_time, case when p_date = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end);
  insert into tasks (apartment_id, task_date, window_start, window_end, status, source, requested_by, request_note, is_urgent,
                     urgency, est_hours, hourly_rate, total_client_price, cleaner_payout, platform_fee, price,
                     voice_note_path, broadcast_status, broadcast_tier, broadcast_at, offer_status)
  values (p_apt, p_date, v_start,
          case when extract(epoch from v_start) / 60 + p_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (p_hours * 60)::int) end, 'pending', 'host', auth.uid(), nullif(trim(p_note), ''),
          p_urgency = 'urgent', p_urgency, p_hours, v_rate, v_total, v_total - v_fee, v_fee, v_total - v_fee,
          p_voice, 'broadcasting', 1, now(), 'none')
  returning id into v_id;
  v_n := fn_broadcast_push(v_id, 1);
  if v_n = 0 then update tasks set broadcast_tier = 2 where id = v_id; perform fn_broadcast_push(v_id, 2); end if;
  return v_id;
end $$;

-- jobs a cleaner may take now
create or replace function public.broadcast_jobs() returns table (id uuid, task_date date, window_start time, window_end time, urgency text, est_hours numeric,
  cleaner_payout numeric, property_type text, zone text, zone_name text, km double precision, tier int, broadcast_at timestamptz, note text)
language sql stable security definer set search_path = public as $$
  select t.id, t.task_date, t.window_start, t.window_end, t.urgency, t.est_hours, t.cleaner_payout, a.property_type, a.zone, z.name,
         fn_zone_km(me.zone, a.zone), t.broadcast_tier, t.broadcast_at, left(t.request_note, 140)
  from tasks t join apartments a on a.id = t.apartment_id left join eilat_zones z on z.key = a.zone cross join profiles me
  where me.id = auth.uid() and t.broadcast_status = 'broadcasting' and t.primary_cleaner is null and t.status = 'pending'
    and auth.uid() in (select fn_broadcast_targets(t.id, t.broadcast_tier))
  order by (t.urgency = 'urgent') desc, t.task_date, t.window_start $$;

-- race-safe: the first cleaner locks the job; everyone after gets a friendly refusal
create or replace function public.take_job(p_task uuid) returns json
language plpgsql security definer set search_path = public as $$
declare t tasks; a apartments; me profiles;
begin
  select * into me from profiles where id = auth.uid();
  if me.role is distinct from 'cleaner' or me.status <> 'approved' or me.blocked_at is not null then raise exception 'רק מנקים מאושרים'; end if;
  select * into t from tasks where id = p_task for update;
  if t.id is null or t.broadcast_status is distinct from 'broadcasting' or t.primary_cleaner is not null then
    raise exception 'המשימה כבר נתפסה, נעדכן בקריאה הבאה'; end if;
  if auth.uid() not in (select fn_broadcast_targets(t.id, t.broadcast_tier)) then raise exception 'המשימה עוד לא פתוחה עבורך'; end if;
  update tasks set primary_cleaner = auth.uid(), offer_status = 'accepted', broadcast_status = 'assigned', assigned_at = now() where id = p_task;
  select * into a from apartments where id = t.apartment_id;
  insert into connections (host_id, cleaner_id, status) values (a.host_id, auth.uid(), 'accepted')
  on conflict (host_id, cleaner_id) do update set status = 'accepted';
  insert into notices (audience, user_id, kind, title, body, expires_at)
  values ('user', a.host_id, 'notice', 'המנקה ' || coalesce(split_part(me.full_name, ' ', 1), '') || ' אישר/ה את הניקיון',
          coalesce(a.address, a.name) || ' · ' || to_char(t.task_date, 'DD.MM') || '. אפשר לדבר איתו/ה בצ׳אט.', now() + interval '3 days');
  insert into push_outbox (user_id, title, body, url, tag)
  values (a.host_id, 'המנקה ' || coalesce(split_part(me.full_name, ' ', 1), '') || ' אישר/ה ובדרך', coalesce(a.address, a.name), './', 'assigned-' || t.id);
  perform fn_kick_push();
  return json_build_object('id', t.id, 'address', a.address);
end $$;

-- every minute: widen tier 1 → 2 after tier2_after_sec, expire jobs whose time passed
create or replace function public.broadcast_tick() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in select t.id from tasks t cross join settings s where s.id = 1 and t.broadcast_status = 'broadcasting' and t.broadcast_tier = 1
           and t.broadcast_at < now() - make_interval(secs => s.tier2_after_sec) loop
    update tasks set broadcast_tier = 2 where id = r.id;
    perform fn_broadcast_push(r.id, 2); n := n + 1;
  end loop;
  for r in select t.id, t.requested_by, t.task_date from tasks t where t.broadcast_status = 'broadcasting'
           and (t.task_date < fn_today() or (t.task_date = fn_today() and t.window_end < (now() at time zone 'Asia/Jerusalem')::time)) loop
    update tasks set broadcast_status = 'expired', status = 'cancelled' where id = r.id;
    if r.requested_by is not null then
      insert into notices (audience, user_id, kind, title, body, expires_at)
      values ('user', r.requested_by, 'alert', 'לא נמצא מנקה בזמן', 'ההזמנה ל-' || to_char(r.task_date, 'DD.MM') || ' בוטלה ולא חויבתם. אפשר להזמין שוב.', now() + interval '3 days');
    end if;
  end loop;
  return n;
end $$;
select cron.schedule('broadcast-tick', '* * * * *', 'select public.broadcast_tick()');

-- map + timeline for owners: approximate zones, no exact locations
create or replace function public.cleaner_map() returns table (zone text, name text, lat double precision, lng double precision, available int, on_call int, first_names text[])
language sql stable security definer set search_path = public as $$
  select z.key, z.name, z.lat, z.lng,
         count(p.id)::int, count(p.id) filter (where p.on_call)::int,
         (array_agg(split_part(p.full_name, ' ', 1) order by p.on_call desc, p.rating desc nulls last) filter (where p.id is not null))[1:3]
  from eilat_zones z left join profiles p on p.zone = z.key and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
  where auth.uid() is not null
  group by z.key, z.name, z.lat, z.lng, z.sort order by z.sort $$;

create or replace function public.day_availability(p_days int default 7) returns table (day date, free int)
language sql stable security definer set search_path = public as $$
  select d::date, (select count(*) from profiles p where p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
                   and (select count(*) from tasks o where o.primary_cleaner = p.id and o.task_date = d::date and o.status <> 'cancelled') < 2)::int
  from generate_series(fn_today(), fn_today() + greatest(1, least(p_days, 14)) - 1, interval '1 day') d
  where auth.uid() is not null $$;

-- a fixed cleaner on the property must not swallow a broadcast job
create or replace function public.tg_task_defaults() returns trigger
language plpgsql security definer set search_path = public as $$
declare a apartments;
begin
  select * into a from apartments where id = new.apartment_id;
  new.host_id := a.host_id;
  if new.primary_cleaner is null and new.broadcast_status is null and a.cleaner_id is not null and fn_connected(a.host_id, a.cleaner_id) then
    new.primary_cleaner := a.cleaner_id;
    new.offer_status := 'offered';
  end if;
  if new.primary_cleaner is not null and new.price is null then
    new.price := fn_price(new.primary_cleaner, a.size);
  end if;
  return new;
end $$;

-- legacy pool must not show broadcast jobs (they have their own flow and pricing)
create or replace function public.open_pool()
returns table (id uuid, task_date date, window_start time, window_end time, apartment text, complex text, address text, size text, pay numeric)
language sql stable security definer set search_path = public as $$
  select t.id, t.task_date, t.window_start, t.window_end, a.name, c.name, a.address, a.size, fn_price(auth.uid(), a.size)
  from tasks t join apartments a on a.id = t.apartment_id left join complexes c on c.id = a.complex_id
  where fn_role() = 'cleaner' and t.primary_cleaner is null and t.status = 'pending' and t.task_date >= fn_today() and t.broadcast_status is null
  order by t.task_date, t.window_start;
$$;

-- close-out: 2 required photos (living room + bathroom, or lobby + stairs); more are welcome
create or replace function public.finish_cleaning(p_task uuid, p_photos jsonb, p_checklist jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare t tasks; k text; v_kind text;
begin
  select * into t from tasks where id = p_task for update;
  if t.id is null or t.primary_cleaner is distinct from auth.uid() then raise exception 'המשימה לא משובצת אליך'; end if;
  if t.status not in ('in_progress','needs_fix') then raise exception 'הניקיון לא התחיל'; end if;
  select kind into v_kind from apartments where id = t.apartment_id;
  foreach k in array case when v_kind = 'building' then array['entrance','stairs'] else array['living','bath'] end loop
    if coalesce(p_photos->>k, '') = '' then raise exception 'חסרות תמונות סיום'; end if;
  end loop;
  if exists (select 1 from jsonb_each(p_checklist) where value <> 'true'::jsonb) or p_checklist = '{}'::jsonb then
    raise exception 'יש לסמן את כל סעיפי הצ׳ק-ליסט'; end if;
  update tasks set status = 'submitted', finished_at = now(), photos = p_photos, checklist = p_checklist where id = p_task;
end $$;

-- voice notes: private bucket, owner uploads under <apartment_id>/, assigned cleaner reads via signed URL from the app
insert into storage.buckets (id, name, public) values ('voice-notes', 'voice-notes', false) on conflict (id) do nothing;
create policy voice_owner_ins on storage.objects for insert to authenticated
  with check (bucket_id = 'voice-notes' and fn_owns_apartment(fn_safe_uuid(split_part(name, '/', 1))));
create policy voice_read on storage.objects for select to authenticated
  using (bucket_id = 'voice-notes' and (fn_owns_apartment(fn_safe_uuid(split_part(name, '/', 1))) or fn_is_admin()
         or exists (select 1 from tasks t where t.voice_note_path = name and auth.uid() in (t.primary_cleaner, t.backup_cleaner))));

revoke execute on function public.fn_broadcast_targets(uuid, int), public.fn_broadcast_push(uuid, int), public.broadcast_tick(), public.fn_kick_push() from public, anon, authenticated;
revoke execute on function public.book_cleaning(uuid, date, time, text, numeric, text, text), public.broadcast_jobs(), public.take_job(uuid),
  public.cleaner_map(), public.day_availability(int), public.set_on_call(boolean, text), public.set_work_prefs(text, text[]) from anon;
grant execute on function public.book_cleaning(uuid, date, time, text, numeric, text, text), public.broadcast_jobs(), public.take_job(uuid),
  public.cleaner_map(), public.day_availability(int), public.set_on_call(boolean, text), public.set_work_prefs(text, text[]) to authenticated;

-- (applied separately as guest_first_order) cleaner_map_public, day_availability_public, owner_quick_start — see 015_guest_first_order.sql
