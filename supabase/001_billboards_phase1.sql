-- מפת השלטים הארצית: שלב 1. טבלאות נפרדות, לא נוגע בטבלאות הקיימות של הפרויקט.
create table public.billboard_hunters (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text,
  specialty text,
  phone text,
  plan text not null default 'free' check (plan in ('free','pro')),
  created_at timestamptz not null default now()
);

create table public.billboards (
  id uuid primary key default gen_random_uuid(),
  icon_type text not null check (icon_type in ('led','billboard','bus_stop','indoor')),
  title text,
  city text,
  address text,
  lat double precision not null check (lat between 29.3 and 33.5),
  lng double precision not null check (lng between 34.2 and 35.95),
  photo_path text,
  width_m numeric(6,2) check (width_m is null or width_m between 0.2 and 200),
  height_m numeric(6,2) check (height_m is null or height_m between 0.2 and 200),
  operator_name text,
  operator_phone text,
  hours_mode text not null default '24_7' check (hours_mode in ('24_7','range')),
  hours_from time,
  hours_to time,
  slot_type text not null default 'static_monthly' check (slot_type in ('loop','static_weekly','static_monthly')),
  slot_seconds int check (slot_seconds is null or slot_seconds between 1 and 600),
  loop_seconds int check (loop_seconds is null or loop_seconds between 5 and 3600),
  availability text not null default 'now' check (availability in ('now','from')),
  available_from date,
  owner_user_id uuid references auth.users(id) on delete set null,
  ownership_expires_at timestamptz,
  views int not null default 0,
  leads int not null default 0,
  created_at timestamptz not null default now(),
  check (hours_mode = '24_7' or (hours_from is not null and hours_to is not null)),
  check (availability = 'now' or available_from is not null),
  check (slot_type <> 'loop' or (slot_seconds is not null and loop_seconds is not null))
);
create index billboards_latlng on public.billboards (lat, lng);
create index billboards_owner on public.billboards (owner_user_id, ownership_expires_at);

alter table public.billboard_hunters enable row level security;
alter table public.billboards enable row level security;

-- השלטים הם אינדקס ציבורי: כולם רואים. כתיבה רק דרך הפונקציות.
create policy billboards_read on public.billboards for select using (true);
create policy hunters_read_self on public.billboard_hunters for select using (user_id = auth.uid());
create policy hunters_update_self on public.billboard_hunters for update using (user_id = auth.uid()) with check (user_id = auth.uid() and plan = (select h.plan from public.billboard_hunters h where h.user_id = auth.uid()));

-- פרטי המשווק הציבוריים (בלי טלפון)
create view public.billboard_marketers with (security_invoker = false) as
  select user_id, display_name, specialty from public.billboard_hunters;
grant select on public.billboard_marketers to anon, authenticated;

create or replace function public.bb_distance_m(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
returns double precision language sql immutable as $$
  select 2 * 6371000 * asin(sqrt(power(sin(radians(lat2 - lat1) / 2), 2)
    + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)));
$$;

-- בדיקת כפילות: שלט מאותו סוג ברדיוס 20 מטר
create or replace function public.billboard_nearby(p_type text, p_lat double precision, p_lng double precision, p_radius int default 20)
returns table (id uuid, distance_m double precision, owned boolean)
language sql stable security definer set search_path = public as $$
  select b.id, bb_distance_m(p_lat, p_lng, b.lat, b.lng), (b.ownership_expires_at > now())
  from billboards b
  where b.icon_type = p_type
    and b.lat between p_lat - 0.001 and p_lat + 0.001
    and b.lng between p_lng - 0.0012 and p_lng + 0.0012
    and bb_distance_m(p_lat, p_lng, b.lat, b.lng) <= least(greatest(p_radius, 1), 200)
  order by 2;
$$;

create or replace function public.billboard_quota()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_plan text; v_used int;
begin
  if auth.uid() is null then return jsonb_build_object('plan','free','used',0,'limit',3); end if;
  select plan into v_plan from billboard_hunters where user_id = auth.uid();
  select count(*) into v_used from billboards where owner_user_id = auth.uid() and ownership_expires_at > now();
  return jsonb_build_object('plan', coalesce(v_plan,'free'), 'used', v_used, 'limit', case when v_plan = 'pro' then null else 3 end);
end $$;

-- "מצאתי שלט": יוצר שלט ונותן בעלות שיווקית ל-365 יום
create or replace function public.claim_billboard(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_plan text; v_used int; v_id uuid; v_exp timestamptz;
  v_type text := p->>'icon_type'; v_lat double precision := (p->>'lat')::double precision; v_lng double precision := (p->>'lng')::double precision;
begin
  if v_uid is null then raise exception 'צריך להתחבר כדי לתפוס שלט'; end if;
  if v_type is null or v_lat is null or v_lng is null then raise exception 'חסר סוג שלט או מיקום'; end if;
  if coalesce(nullif(trim(p->>'photo_path'),''), '') = '' then raise exception 'צריך תמונה של השלט מהשטח'; end if;
  if (p->>'photo_path') not like v_uid::text || '/%' then raise exception 'התמונה לא שייכת לחשבון שלך'; end if;

  insert into billboard_hunters (user_id, display_name, phone)
  values (v_uid, nullif(trim(p->>'display_name'),''), nullif(trim(p->>'hunter_phone'),''))
  on conflict (user_id) do update set
    display_name = coalesce(billboard_hunters.display_name, excluded.display_name),
    phone = coalesce(billboard_hunters.phone, excluded.phone);
  select plan into v_plan from billboard_hunters where user_id = v_uid;

  perform pg_advisory_xact_lock(hashtext('bb:' || v_type || ':' || round(v_lat::numeric, 3) || ':' || round(v_lng::numeric, 3)));
  if exists (select 1 from billboard_nearby(v_type, v_lat, v_lng, 20)) then
    raise exception 'כבר קיים שלט מהסוג הזה ברדיוס 20 מטר מהנקודה';
  end if;

  select count(*) into v_used from billboards where owner_user_id = v_uid and ownership_expires_at > now();
  if v_plan <> 'pro' and v_used >= 3 then
    raise exception 'במסלול החינמי אפשר להחזיק עד 3 שלטים. לשלט נוסף צריך לשדרג ל-PRO';
  end if;

  v_exp := now() + interval '365 days';
  insert into billboards (icon_type, title, city, address, lat, lng, photo_path, width_m, height_m, operator_name, operator_phone,
    hours_mode, hours_from, hours_to, slot_type, slot_seconds, loop_seconds, availability, available_from, owner_user_id, ownership_expires_at)
  values (v_type, nullif(trim(p->>'title'),''), nullif(trim(p->>'city'),''), nullif(trim(p->>'address'),''), v_lat, v_lng, p->>'photo_path',
    nullif(p->>'width_m','')::numeric, nullif(p->>'height_m','')::numeric, nullif(trim(p->>'operator_name'),''), nullif(trim(p->>'operator_phone'),''),
    coalesce(p->>'hours_mode','24_7'), nullif(p->>'hours_from','')::time, nullif(p->>'hours_to','')::time,
    coalesce(p->>'slot_type','static_monthly'), nullif(p->>'slot_seconds','')::int, nullif(p->>'loop_seconds','')::int,
    coalesce(p->>'availability','now'), nullif(p->>'available_from','')::date, v_uid, v_exp)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'ownership_expires_at', v_exp);
end $$;

revoke all on function public.claim_billboard(jsonb) from public, anon;
grant execute on function public.claim_billboard(jsonb) to authenticated;
grant execute on function public.billboard_nearby(text, double precision, double precision, int) to anon, authenticated;
grant execute on function public.billboard_quota() to anon, authenticated;

-- תמונות השלטים: קריאה ציבורית, העלאה רק לתיקייה של המשתמש
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('billboard-photos', 'billboard-photos', true, 6291456, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
create policy "billboard photos upload own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'billboard-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- הגדרות (טוקן GovMap וכו'): קריאה ציבורית, כתיבה רק מהשרת
create table public.billboard_settings (key text primary key, value text, updated_at timestamptz not null default now());
alter table public.billboard_settings enable row level security;
create policy billboard_settings_read on public.billboard_settings for select using (true);

-- תיקוני בדיקת האבטחה
alter view public.billboard_marketers set (security_invoker = true);
alter function public.bb_distance_m(double precision, double precision, double precision, double precision) set search_path = public;
create or replace function public.billboard_marketer_names()
returns table (user_id uuid, display_name text, specialty text)
language sql stable security definer set search_path = public as $$
  select h.user_id, h.display_name, h.specialty from billboard_hunters h
  where exists (select 1 from billboards b where b.owner_user_id = h.user_id and b.ownership_expires_at > now());
$$;
grant execute on function public.billboard_marketer_names() to anon, authenticated;
