-- 016: cleaner sign-up & profile. One row per cleaner (1:1 with profiles), ready for future dynamic pricing.
-- profiles keeps role/status for auth & routing; cleaners holds the work preferences, rates and notification settings.

create table if not exists public.cleaners (
  id uuid primary key references public.profiles(id) on delete cascade,
  full_name text not null,
  phone text not null,
  email text,
  zones text[] not null default '{}',                                        -- eilat_zones keys
  work_types text[] not null default '{vacation_apt,villa,building_lobby}',
  available_days int[] not null default '{}',                                -- 0=Sunday … 6=Saturday; empty = any day
  hourly_rate numeric check (hourly_rate is null or hourly_rate between 20 and 500),
  vacation_rate numeric check (vacation_rate is null or vacation_rate between 50 and 3000),
  invoice_ok boolean not null default false,
  notify_email boolean not null default true,
  notify_whatsapp boolean not null default false,                            -- ready for Green-API / webhook
  pricing_rules jsonb not null default '{}',                                 -- future: {"dow":{"5":1.2,"6":1.3},"bundle":{"building+apts":0.9}}
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  reject_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  approved_at timestamptz
);
create index if not exists cleaners_status_rate_idx on public.cleaners (status, hourly_rate);
create index if not exists cleaners_zones_idx on public.cleaners using gin (zones);
alter table public.cleaners enable row level security;
create policy cleaners_own_read on public.cleaners for select to authenticated using (id = auth.uid() or fn_is_admin());
create policy cleaners_admin on public.cleaners for all to authenticated using (fn_is_admin()) with check (fn_is_admin());

-- existing cleaners move in as approved
insert into public.cleaners (id, full_name, phone, email, zones, work_types, status, approved_at)
select p.id, coalesce(p.full_name, ''), coalesce(p.phone, ''), p.email, case when p.zone is null then '{}' else array[p.zone] end,
       p.work_types, case when p.status = 'approved' then 'approved' when p.status = 'rejected' then 'rejected' else 'pending' end,
       case when p.status = 'approved' then now() end
from public.profiles p where p.role = 'cleaner' or p.desired_role = 'cleaner'
on conflict (id) do nothing;

create or replace function public.fn_valid_zones(z text[]) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(bool_and(exists (select 1 from eilat_zones e where e.key = x)), true) from unnest(z) x $$;

-- "שגר בקשת הצטרפות"
create or replace function public.cleaner_apply(p_full_name text, p_phone text, p_email text, p_zones text[], p_types text[],
  p_days int[], p_hourly numeric, p_vacation numeric, p_invoice boolean) returns text
language plpgsql security definer set search_path = public as $$
declare me profiles;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null then raise exception 'not signed in'; end if;
  if me.role in ('host','admin') then raise exception 'החשבון הזה רשום כבעל נכס. להצטרפות כמנקה צריך חשבון Google נפרד.'; end if;
  if length(trim(coalesce(p_full_name, ''))) < 2 then raise exception 'נא למלא שם מלא'; end if;
  if regexp_replace(coalesce(p_phone, ''), '\D', '', 'g') !~ '^(972|0)?5\d{8}$' then raise exception 'נא למלא מספר נייד תקין'; end if;
  if coalesce(array_length(p_zones, 1), 0) = 0 or not fn_valid_zones(p_zones) then raise exception 'בחרו לפחות שכונה אחת'; end if;
  if coalesce(array_length(p_types, 1), 0) = 0 or not (p_types <@ array['vacation_apt','villa','building_lobby']) then raise exception 'בחרו לפחות סוג ניקיון אחד'; end if;
  if exists (select 1 from unnest(coalesce(p_days, '{}')) d where d < 0 or d > 6) then raise exception 'ימים לא תקינים'; end if;
  if p_hourly is null or p_hourly < 20 or p_hourly > 500 then raise exception 'תעריף לשעה: בין 20 ל-500 ₪'; end if;
  if not coalesce(p_invoice, false) then raise exception 'כדי לעבוד דרך GetSponga צריך אפשרות להוציא קבלה או חשבונית'; end if;
  insert into cleaners (id, full_name, phone, email, zones, work_types, available_days, hourly_rate, vacation_rate, invoice_ok, status)
  values (me.id, trim(p_full_name), trim(p_phone), coalesce(nullif(trim(p_email), ''), me.email), p_zones, p_types, coalesce(p_days, '{}'), p_hourly, p_vacation, true, 'pending')
  on conflict (id) do update set full_name = excluded.full_name, phone = excluded.phone, email = excluded.email, zones = excluded.zones,
    work_types = excluded.work_types, available_days = excluded.available_days, hourly_rate = excluded.hourly_rate,
    vacation_rate = excluded.vacation_rate, invoice_ok = true, updated_at = now(),
    status = case when cleaners.status = 'approved' then 'approved' else 'pending' end, reject_reason = null;
  update profiles set full_name = trim(p_full_name), phone = trim(p_phone), desired_role = 'cleaner',
    zone = p_zones[1], work_types = p_types, rejection_reason = null,
    status = case when role = 'cleaner' and status = 'approved' then status else 'submitted' end
  where id = me.id;
  return (select status from cleaners where id = me.id);
end $$;

-- profile edits (availability toggle uses set_on_call)
create or replace function public.cleaner_update(p_zones text[], p_types text[], p_days int[], p_hourly numeric, p_vacation numeric,
  p_notify_email boolean, p_notify_whatsapp boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from cleaners where id = auth.uid()) then raise exception 'אין פרופיל מנקה'; end if;
  if coalesce(array_length(p_zones, 1), 0) = 0 or not fn_valid_zones(p_zones) then raise exception 'בחרו לפחות שכונה אחת'; end if;
  if coalesce(array_length(p_types, 1), 0) = 0 or not (p_types <@ array['vacation_apt','villa','building_lobby']) then raise exception 'בחרו לפחות סוג ניקיון אחד'; end if;
  if p_hourly is null or p_hourly < 20 or p_hourly > 500 then raise exception 'תעריף לשעה: בין 20 ל-500 ₪'; end if;
  if p_vacation is not null and (p_vacation < 50 or p_vacation > 3000) then raise exception 'תעריף לסבב: בין 50 ל-3,000 ₪'; end if;
  update cleaners set zones = p_zones, work_types = p_types, available_days = coalesce(p_days, '{}'), hourly_rate = p_hourly,
    vacation_rate = p_vacation, notify_email = coalesce(p_notify_email, true), notify_whatsapp = coalesce(p_notify_whatsapp, false), updated_at = now()
  where id = auth.uid();
  update profiles set zone = p_zones[1], work_types = p_types where id = auth.uid();
end $$;

-- admin approval (admin_review_user) keeps cleaners.status in sync
create or replace function public.tg_sync_cleaner_status() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status is distinct from old.status and (new.role = 'cleaner' or new.desired_role = 'cleaner') then
    update cleaners set status = case new.status when 'approved' then 'approved' when 'rejected' then 'rejected' else 'pending' end,
      approved_at = case when new.status = 'approved' then coalesce(approved_at, now()) else approved_at end,
      reject_reason = case when new.status = 'rejected' then new.rejection_reason end, updated_at = now()
    where id = new.id;
  end if;
  return new;
end $$;
create or replace trigger sync_cleaner_status after update on public.profiles for each row execute function public.tg_sync_cleaner_status();

-- admin ranking: approved cleaners, zone match first, then cheapest hourly rate (waves go cheapest → next tier)
create or replace function public.admin_rank_cleaners(p_zone text default null, p_type text default null, p_date date default null)
returns table (id uuid, full_name text, phone text, zones text[], hourly_rate numeric, vacation_rate numeric, on_call boolean,
               zone_match boolean, km double precision, day_ok boolean, wave int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not fn_is_admin() then raise exception 'admins only'; end if;
  return query
  with r as (
    select c.id, c.full_name, c.phone, c.zones, c.hourly_rate, c.vacation_rate, p.on_call,
           (p_zone is null or p_zone = any (c.zones)) as zone_match,
           (select min(fn_zone_km(z, p_zone)) from unnest(c.zones) z) as km,
           (p_date is null or c.available_days = '{}' or extract(dow from p_date)::int = any (c.available_days)) as day_ok
    from cleaners c join profiles p on p.id = c.id
    where c.status = 'approved' and p.blocked_at is null and (p_type is null or p_type = any (c.work_types)))
  select r.*, (case when r.zone_match and r.day_ok then 1 when coalesce(r.km, 99) <= 3 then 2 else 3 end)::int as wave
  from r order by wave, r.hourly_rate nulls last, r.on_call desc;
end $$;

-- broadcast: wave 1 = available cleaners serving the property's area (or ≤ tier1_km), free that day, cheapest first (up to 5);
-- wave 2 (after tier2_after_sec) = every approved cleaner who does this type and is free.
create or replace function public.fn_broadcast_targets(p_task uuid, p_tier int) returns setof uuid
language sql stable security definer set search_path = public as $$
  select x.id from (
    select p.id, c.hourly_rate
    from tasks t join apartments a on a.id = t.apartment_id cross join settings s, profiles p left join cleaners c on c.id = p.id
    where t.id = p_task and s.id = 1 and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
      and coalesce(c.status, 'approved') = 'approved'
      and coalesce(a.property_type, 'vacation_apt') = any (coalesce(c.work_types, p.work_types))
      and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = t.task_date and o.status not in ('cancelled','approved','submitted')
                      and o.window_start < coalesce(t.window_end, '23:59') and coalesce(o.window_end, '23:59') > coalesce(t.window_start, '00:00'))
      and (p_tier >= 2 or (p.on_call
            and (c.available_days is null or c.available_days = '{}' or extract(dow from t.task_date)::int = any (c.available_days))
            and (a.zone = any (coalesce(c.zones, array[p.zone]))
                 or coalesce((select min(fn_zone_km(z, a.zone)) from unnest(coalesce(c.zones, array[p.zone])) z), 99) <= s.tier1_km)))
    order by c.hourly_rate nulls last
    limit case when p_tier >= 2 then 100000 else 5 end) x $$;

revoke execute on function public.fn_broadcast_targets(uuid, int), public.tg_sync_cleaner_status() from public, anon, authenticated;
revoke execute on function public.cleaner_apply(text, text, text, text[], text[], int[], numeric, numeric, boolean),
  public.cleaner_update(text[], text[], int[], numeric, numeric, boolean, boolean), public.admin_rank_cleaners(text, text, date), public.fn_valid_zones(text[]) from public, anon;
grant execute on function public.cleaner_apply(text, text, text, text[], text[], int[], numeric, numeric, boolean),
  public.cleaner_update(text[], text[], int[], numeric, numeric, boolean, boolean), public.admin_rank_cleaners(text, text, date), public.fn_valid_zones(text[]) to authenticated;
