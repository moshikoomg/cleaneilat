-- מפת השלטים הארצית — סכמה מלאה לפרויקט Supabase ייעודי (לא משותף עם אף מערכת אחרת).
-- מריצים פעם אחת על פרויקט חדש. כל הכתיבה עוברת דרך פונקציות שבודקות הרשאות.

-- ============ טבלאות ============
create table public.billboard_hunters (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text check (char_length(display_name) <= 40),
  specialty text check (char_length(specialty) <= 80),
  phone text check (char_length(phone) <= 20),
  plan text not null default 'free' check (plan in ('free','pro')),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.billboards (
  id uuid primary key default gen_random_uuid(),
  icon_type text not null check (icon_type in ('led','billboard','bus_stop','indoor')),
  sign_kind text check (sign_kind is null or sign_kind ~ '^s[1-3]_[0-2][0-9]$'),   -- סוג מדויק מתוך הקטלוג
  title text check (char_length(title) <= 80),
  city text, address text,
  lat double precision not null check (lat between 29.3 and 33.5),
  lng double precision not null check (lng between 34.2 and 35.95),
  photo_path text,
  width_m numeric(6,2) check (width_m is null or width_m between 0.2 and 200),
  height_m numeric(6,2) check (height_m is null or height_m between 0.2 and 200),
  operator_name text check (char_length(operator_name) <= 80),
  operator_phone text check (char_length(operator_phone) <= 20),
  hours_mode text not null default '24_7' check (hours_mode in ('24_7','range')),
  hours_from time, hours_to time,
  slot_type text not null default 'static_monthly' check (slot_type in ('loop','static_weekly','static_monthly')),
  slot_seconds int check (slot_seconds is null or slot_seconds between 1 and 600),
  loop_seconds int check (loop_seconds is null or loop_seconds between 5 and 3600),
  availability text not null default 'now' check (availability in ('now','from')),
  available_from date,
  owner_user_id uuid references auth.users(id) on delete set null,
  ownership_expires_at timestamptz,
  hunter_user_id uuid references auth.users(id) on delete set null,   -- מי מיפה את השלט במקור
  hidden boolean not null default false,
  views int not null default 0,
  leads int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (hours_mode = '24_7' or (hours_from is not null and hours_to is not null)),
  check (availability = 'now' or available_from is not null),
  check (slot_type <> 'loop' or (slot_seconds is not null and loop_seconds is not null))
);
create index billboards_latlng on public.billboards (lat, lng);
create index billboards_owner on public.billboards (owner_user_id, ownership_expires_at);

create table public.billboard_leads (
  id uuid primary key default gen_random_uuid(),
  billboard_id uuid not null references public.billboards(id) on delete cascade,
  owner_user_id uuid references auth.users(id) on delete set null,     -- המשווק בזמן הפנייה
  sender_user_id uuid references auth.users(id) on delete set null,
  kind text not null check (kind in ('contact','slot_request')),
  name text not null check (char_length(name) between 2 and 60),
  phone text not null check (char_length(phone) between 7 and 20),
  email text check (char_length(email) <= 120),
  company text check (char_length(company) <= 80),
  message text check (char_length(message) <= 1000),
  wanted_from date, wanted_to date,
  status text not null default 'new' check (status in ('new','handled')),
  created_at timestamptz not null default now(),
  check (wanted_to is null or wanted_from is null or wanted_to >= wanted_from)
);
create index billboard_leads_owner on public.billboard_leads (owner_user_id, created_at desc);

create table public.billboard_banners (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) <= 60),
  body text check (char_length(body) <= 160),
  link_url text check (link_url ~ '^https://'),
  image_url text check (image_url is null or image_url ~ '^https://'),
  city text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table public.billboard_settings (key text primary key, value text, updated_at timestamptz not null default now());

-- ============ הרשאות שורה ============
alter table public.billboard_hunters enable row level security;
alter table public.billboards enable row level security;
alter table public.billboard_leads enable row level security;
alter table public.billboard_banners enable row level security;
alter table public.billboard_settings enable row level security;

create policy billboards_read on public.billboards for select using (not hidden or owner_user_id = auth.uid());
create policy hunters_read_self on public.billboard_hunters for select using (user_id = auth.uid());
create policy hunters_update_self on public.billboard_hunters for update using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy leads_read_owner on public.billboard_leads for select using (owner_user_id = auth.uid());
create policy banners_read on public.billboard_banners for select using (active);
create policy settings_read on public.billboard_settings for select using (true);

-- משתמש לא יכול לשנות לעצמו מסלול או הרשאת מנהל
create or replace function public.bb_protect_hunter() returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('anon','authenticated') and (new.plan is distinct from old.plan or new.is_admin is distinct from old.is_admin) then
    raise exception 'אין הרשאה לשנות מסלול או הרשאות';
  end if;
  return new;
end $$;
create trigger bb_protect_hunter before update on public.billboard_hunters for each row execute function public.bb_protect_hunter();

-- ============ עזר ============
create or replace function public.bb_distance_m(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
returns double precision language sql immutable set search_path = public as $$
  select 2 * 6371000 * asin(sqrt(power(sin(radians(lat2 - lat1) / 2), 2)
    + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)));
$$;

create or replace function public.bb_is_admin() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from billboard_hunters where user_id = auth.uid()), false);
$$;

create or replace function public.bb_ensure_hunter(p_name text) returns text language plpgsql security definer set search_path = public as $$
declare v_plan text;
begin
  insert into billboard_hunters (user_id, display_name) values (auth.uid(), nullif(trim(p_name), ''))
  on conflict (user_id) do update set display_name = coalesce(billboard_hunters.display_name, excluded.display_name);
  select plan into v_plan from billboard_hunters where user_id = auth.uid();
  return v_plan;
end $$;

create or replace function public.bb_check_quota(p_plan text) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_plan <> 'pro' and (select count(*) from billboards where owner_user_id = auth.uid() and ownership_expires_at > now()) >= 3 then
    raise exception 'במסלול החינמי אפשר להחזיק עד 3 שלטים. לשלט נוסף צריך לשדרג ל-PRO';
  end if;
end $$;

-- ============ ציבורי ============
create or replace function public.billboard_nearby(p_type text, p_lat double precision, p_lng double precision, p_radius int default 20)
returns table (id uuid, distance_m double precision, owned boolean)
language sql stable security definer set search_path = public as $$
  select b.id, bb_distance_m(p_lat, p_lng, b.lat, b.lng), coalesce(b.ownership_expires_at > now(), false)
  from billboards b
  where b.icon_type = p_type
    and b.lat between p_lat - 0.002 and p_lat + 0.002
    and b.lng between p_lng - 0.0024 and p_lng + 0.0024
    and bb_distance_m(p_lat, p_lng, b.lat, b.lng) <= least(greatest(p_radius, 1), 200)
  order by 2;
$$;

create or replace function public.billboard_marketer_names()
returns table (user_id uuid, display_name text, specialty text)
language sql stable security definer set search_path = public as $$
  select h.user_id, h.display_name, h.specialty from billboard_hunters h
  where exists (select 1 from billboards b where b.owner_user_id = h.user_id and b.ownership_expires_at > now());
$$;

create or replace function public.billboard_view(p_id uuid) returns void language sql security definer set search_path = public as $$
  update billboards set views = views + 1 where id = p_id and not hidden;
$$;

create or replace function public.billboard_quota()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_plan text; v_used int; v_admin boolean;
begin
  if auth.uid() is null then return jsonb_build_object('plan','free','used',0,'limit',3,'admin',false); end if;
  select plan, is_admin into v_plan, v_admin from billboard_hunters where user_id = auth.uid();
  select count(*) into v_used from billboards where owner_user_id = auth.uid() and ownership_expires_at > now();
  return jsonb_build_object('plan', coalesce(v_plan,'free'), 'used', v_used, 'limit', case when v_plan = 'pro' then null else 3 end, 'admin', coalesce(v_admin,false));
end $$;

-- פנייה למשווק / בקשת שיבוץ. פתוח גם בלי התחברות, עם הגבלת קצב.
create or replace function public.submit_lead(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare v_b billboards; v_id uuid; v_phone text := regexp_replace(coalesce(p->>'phone',''), '[^0-9+]', '', 'g');
begin
  select * into v_b from billboards where id = (p->>'billboard_id')::uuid and not hidden;
  if v_b.id is null then raise exception 'השלט לא נמצא'; end if;
  if char_length(v_phone) < 9 then raise exception 'צריך מספר טלפון תקין'; end if;
  if char_length(trim(coalesce(p->>'name',''))) < 2 then raise exception 'צריך שם'; end if;
  if (select count(*) from billboard_leads where phone = v_phone and created_at > now() - interval '1 day') >= 8 then
    raise exception 'נשלחו יותר מדי פניות מהמספר הזה היום. נסו שוב מחר';
  end if;
  if exists (select 1 from billboard_leads where phone = v_phone and billboard_id = v_b.id and created_at > now() - interval '10 minutes') then
    raise exception 'כבר שלחת פנייה לשלט הזה עכשיו. המשווק יחזור אליך';
  end if;
  insert into billboard_leads (billboard_id, owner_user_id, sender_user_id, kind, name, phone, email, company, message, wanted_from, wanted_to)
  values (v_b.id, case when v_b.ownership_expires_at > now() then v_b.owner_user_id end, auth.uid(),
    coalesce(p->>'kind','contact'), trim(p->>'name'), v_phone, nullif(trim(p->>'email'),''), nullif(trim(p->>'company'),''),
    nullif(trim(p->>'message'),''), nullif(p->>'wanted_from','')::date, nullif(p->>'wanted_to','')::date)
  returning id into v_id;
  update billboards set leads = leads + 1 where id = v_b.id;
  return v_id;
end $$;

-- ============ צייד / משווק ============
create or replace function public.claim_billboard(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_plan text; v_id uuid; v_exp timestamptz;
  v_type text := p->>'icon_type'; v_lat double precision := (p->>'lat')::double precision; v_lng double precision := (p->>'lng')::double precision;
begin
  if v_uid is null then raise exception 'צריך להתחבר כדי לתפוס שלט'; end if;
  if v_type is null or v_lat is null or v_lng is null then raise exception 'חסר סוג שלט או מיקום'; end if;
  if coalesce(trim(p->>'photo_path'), '') = '' then raise exception 'צריך תמונה של השלט מהשטח'; end if;
  if (p->>'photo_path') not like v_uid::text || '/%' then raise exception 'התמונה לא שייכת לחשבון שלך'; end if;
  v_plan := bb_ensure_hunter(p->>'display_name');
  perform pg_advisory_xact_lock(hashtext('bb:' || v_type || ':' || round(v_lat::numeric, 3) || ':' || round(v_lng::numeric, 3)));
  if exists (select 1 from billboard_nearby(v_type, v_lat, v_lng, 20)) then
    raise exception 'כבר קיים שלט מהסוג הזה ברדיוס 20 מטר מהנקודה';
  end if;
  perform bb_check_quota(v_plan);
  v_exp := now() + interval '365 days';
  insert into billboards (icon_type, sign_kind, title, city, address, lat, lng, photo_path, width_m, height_m, operator_name, operator_phone,
    hours_mode, hours_from, hours_to, slot_type, slot_seconds, loop_seconds, availability, available_from, owner_user_id, ownership_expires_at, hunter_user_id)
  values (v_type, nullif(p->>'sign_kind',''), nullif(trim(p->>'title'),''), nullif(trim(p->>'city'),''), nullif(trim(p->>'address'),''), v_lat, v_lng, p->>'photo_path',
    nullif(p->>'width_m','')::numeric, nullif(p->>'height_m','')::numeric, nullif(trim(p->>'operator_name'),''), nullif(trim(p->>'operator_phone'),''),
    coalesce(p->>'hours_mode','24_7'), nullif(p->>'hours_from','')::time, nullif(p->>'hours_to','')::time,
    coalesce(p->>'slot_type','static_monthly'), nullif(p->>'slot_seconds','')::int, nullif(p->>'loop_seconds','')::int,
    coalesce(p->>'availability','now'), nullif(p->>'available_from','')::date, v_uid, v_exp, v_uid)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'ownership_expires_at', v_exp);
end $$;

-- שלט שהבעלות עליו פגה: אפשר לתפוס אותו מחדש לשנה
create or replace function public.claim_existing(p_id uuid, p_name text default null) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_plan text; v_exp timestamptz;
begin
  if auth.uid() is null then raise exception 'צריך להתחבר כדי לתפוס שלט'; end if;
  perform 1 from billboards where id = p_id and not hidden for update;
  if not found then raise exception 'השלט לא נמצא'; end if;
  if exists (select 1 from billboards where id = p_id and ownership_expires_at > now()) then raise exception 'לשלט הזה כבר יש משווק רשמי'; end if;
  v_plan := bb_ensure_hunter(p_name);
  perform bb_check_quota(v_plan);
  v_exp := now() + interval '365 days';
  update billboards set owner_user_id = auth.uid(), ownership_expires_at = v_exp, updated_at = now() where id = p_id;
  return jsonb_build_object('id', p_id, 'ownership_expires_at', v_exp);
end $$;

-- המשווק מעדכן זמינות, שעות וסלוט של שלט שבבעלותו
create or replace function public.update_my_billboard(p_id uuid, p jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from billboards where id = p_id and owner_user_id = auth.uid() and ownership_expires_at > now()) then
    raise exception 'אפשר לעדכן רק שלט שבבעלותך';
  end if;
  update billboards set
    title = coalesce(nullif(trim(p->>'title'),''), title),
    availability = coalesce(p->>'availability', availability),
    available_from = case when p ? 'availability' then nullif(p->>'available_from','')::date else available_from end,
    hours_mode = coalesce(p->>'hours_mode', hours_mode),
    hours_from = case when p ? 'hours_mode' then nullif(p->>'hours_from','')::time else hours_from end,
    hours_to = case when p ? 'hours_mode' then nullif(p->>'hours_to','')::time else hours_to end,
    slot_type = coalesce(p->>'slot_type', slot_type),
    slot_seconds = case when p ? 'slot_type' then nullif(p->>'slot_seconds','')::int else slot_seconds end,
    loop_seconds = case when p ? 'slot_type' then nullif(p->>'loop_seconds','')::int else loop_seconds end,
    updated_at = now()
  where id = p_id;
end $$;

create or replace function public.update_lead_status(p_id uuid, p_status text) returns void language plpgsql security definer set search_path = public as $$
begin
  update billboard_leads set status = p_status where id = p_id and owner_user_id = auth.uid();
  if not found then raise exception 'הפנייה לא נמצאה'; end if;
end $$;

create or replace function public.save_my_profile(p jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'צריך להתחבר'; end if;
  insert into billboard_hunters (user_id, display_name, specialty, phone)
  values (auth.uid(), nullif(trim(p->>'display_name'),''), nullif(trim(p->>'specialty'),''), nullif(trim(p->>'phone'),''))
  on conflict (user_id) do update set display_name = excluded.display_name, specialty = excluded.specialty, phone = excluded.phone;
end $$;

-- ============ מנהל ============
create or replace function public.admin_overview() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return jsonb_build_object(
    'signs', (select count(*) from billboards), 'owned', (select count(*) from billboards where ownership_expires_at > now()),
    'hidden', (select count(*) from billboards where hidden), 'hunters', (select count(*) from billboard_hunters),
    'pro', (select count(*) from billboard_hunters where plan = 'pro'), 'leads', (select count(*) from billboard_leads),
    'leads_week', (select count(*) from billboard_leads where created_at > now() - interval '7 days'),
    'views', (select coalesce(sum(views),0) from billboards),
    'users', (select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]') from (
      select jsonb_build_object('user_id', h.user_id, 'display_name', h.display_name, 'plan', h.plan, 'is_admin', h.is_admin, 'created_at', h.created_at,
        'signs', (select count(*) from billboards b where b.owner_user_id = h.user_id and b.ownership_expires_at > now())) x
      from billboard_hunters h order by h.created_at desc limit 200) t));
end $$;

create or replace function public.admin_set_plan(p_user uuid, p_plan text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  update billboard_hunters set plan = p_plan where user_id = p_user;
end $$;

create or replace function public.admin_hide_billboard(p_id uuid, p_hidden boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  update billboards set hidden = p_hidden, updated_at = now() where id = p_id;
end $$;

create or replace function public.admin_release_billboard(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  update billboards set owner_user_id = null, ownership_expires_at = null, updated_at = now() where id = p_id;
end $$;

create or replace function public.admin_save_banner(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid := nullif(p->>'id','')::uuid;
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  if v_id is null then
    insert into billboard_banners (title, body, link_url, image_url, city, active)
    values (p->>'title', nullif(p->>'body',''), nullif(p->>'link_url',''), nullif(p->>'image_url',''), nullif(p->>'city',''), coalesce((p->>'active')::boolean, true))
    returning id into v_id;
  else
    update billboard_banners set title = p->>'title', body = nullif(p->>'body',''), link_url = nullif(p->>'link_url',''),
      image_url = nullif(p->>'image_url',''), city = nullif(p->>'city',''), active = coalesce((p->>'active')::boolean, active) where id = v_id;
  end if;
  return v_id;
end $$;

create or replace function public.admin_banners() returns setof billboard_banners language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return query select * from billboard_banners order by created_at desc;
end $$;

create or replace function public.admin_set_setting(p_key text, p_value text) returns void language plpgsql security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  if p_key not in ('govmap_token') then raise exception 'הגדרה לא מוכרת'; end if;
  insert into billboard_settings (key, value, updated_at) values (p_key, p_value, now())
  on conflict (key) do update set value = excluded.value, updated_at = now();
end $$;

create or replace function public.admin_leads() returns setof billboard_leads language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return query select * from billboard_leads where owner_user_id is null order by created_at desc limit 200;
end $$;

-- ============ הרשאות הרצה ============
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.billboard_nearby(text, double precision, double precision, int), public.billboard_marketer_names(),
  public.billboard_view(uuid), public.billboard_quota(), public.submit_lead(jsonb), public.bb_distance_m(double precision, double precision, double precision, double precision)
  to anon, authenticated;
grant execute on function public.claim_billboard(jsonb), public.claim_existing(uuid, text), public.update_my_billboard(uuid, jsonb), public.update_lead_status(uuid, text), public.save_my_profile(jsonb),
  public.admin_overview(), public.admin_set_plan(uuid, text), public.admin_hide_billboard(uuid, boolean), public.admin_release_billboard(uuid),
  public.admin_save_banner(jsonb), public.admin_banners(), public.admin_set_setting(text, text), public.admin_leads()
  to authenticated;
-- טריגר ההגנה צריך לרוץ גם כשהמשתמש מעדכן את הפרופיל שלו
grant execute on function public.bb_protect_hunter() to authenticated;
-- כתיבה ישירה לטבלאות סגורה; רק עדכון שם/התמחות/טלפון בפרופיל
revoke insert, update, delete on public.billboards, public.billboard_leads, public.billboard_banners, public.billboard_settings from anon, authenticated;
revoke insert, delete on public.billboard_hunters from anon, authenticated;
revoke update on public.billboard_hunters from anon;

-- ============ תמונות ============
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('billboard-photos', 'billboard-photos', true, 6291456, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
create policy "billboard photos upload own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'billboard-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- ============ מנהלים אוטומטיים ============
create table public.bb_admin_emails (email text primary key);
alter table public.bb_admin_emails enable row level security;
revoke all on public.bb_admin_emails from anon, authenticated;
-- insert into public.bb_admin_emails values ('<המייל של המנהל>');
create or replace function public.bb_on_new_user() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from bb_admin_emails where lower(email) = lower(new.email)) then
    insert into billboard_hunters (user_id, display_name, is_admin) values (new.id, 'מנהל', true)
    on conflict (user_id) do update set is_admin = true;
  end if;
  return new;
end $$;
create or replace function public.bb_confirm_admin_email() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.email_confirmed_at is null and exists (select 1 from bb_admin_emails where lower(email) = lower(new.email)) then
    new.email_confirmed_at := now();
  end if;
  return new;
end $$;
revoke execute on function public.bb_on_new_user(), public.bb_confirm_admin_email() from public, anon, authenticated;
create trigger bb_on_new_user after insert on auth.users for each row execute function public.bb_on_new_user();
create trigger bb_confirm_admin_email before insert on auth.users for each row execute function public.bb_confirm_admin_email();
-- ============ v2 (דצמבר 2026): ביטול "בעלות". שלושה תפקידים: יוצר הכרטיס (hunter), שותף עמלות (partner), זכיין מאומת (franchisee).
alter table public.billboards rename column owner_user_id to partner_user_id;
alter table public.billboards rename column ownership_expires_at to partner_expires_at;
alter table public.billboards
  add column franchisee_user_id uuid references auth.users(id) on delete set null,
  add column franchisee_name text check (char_length(franchisee_name) <= 80),
  add column franchisee_verified_at timestamptz,
  add column review_status text not null default 'ok' check (review_status in ('ok','under_review')),
  add column photo_hidden boolean not null default false,
  add column gps_lat double precision, add column gps_lng double precision, add column gps_accuracy real,
  add column pin_gps_distance_m real, add column photo_taken_at timestamptz;
alter index if exists billboards_owner rename to billboards_partner;
alter table public.billboard_leads rename column owner_user_id to recipient_user_id;
alter table public.billboard_leads add column partner_user_id uuid references auth.users(id) on delete set null,
  add column routed_to text not null default 'partner' check (routed_to in ('franchisee','partner','admin'));

create table public.billboard_reports (
  id uuid primary key default gen_random_uuid(),
  billboard_id uuid not null references public.billboards(id) on delete cascade,
  reporter_user_id uuid references auth.users(id) on delete set null,
  kind text not null check (kind in ('franchisee_claim','error','removal','privacy')),
  name text not null check (char_length(name) between 2 and 60),
  phone text check (char_length(phone) <= 20),
  email text check (char_length(email) <= 120),
  company text check (char_length(company) <= 80),
  message text check (char_length(message) <= 1500),
  doc_path text,
  status text not null default 'open' check (status in ('open','approved','rejected')),
  admin_note text,
  created_at timestamptz not null default now(),
  handled_at timestamptz
);
alter table public.billboard_reports enable row level security;
create policy reports_read_own on public.billboard_reports for select using (reporter_user_id = auth.uid());
revoke insert, update, delete on public.billboard_reports from anon, authenticated;

alter policy leads_read_owner on public.billboard_leads rename to leads_read_recipient;
alter policy billboards_read on public.billboards using (not hidden or partner_user_id = auth.uid() or franchisee_user_id = auth.uid());

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('billboard-docs', 'billboard-docs', false, 10485760, array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict (id) do nothing;
create policy "billboard docs upload own folder" on storage.objects for insert to authenticated
  with check (bucket_id = 'billboard-docs' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "billboard docs admin read" on storage.objects for select to authenticated
  using (bucket_id = 'billboard-docs' and public.bb_is_admin());
-- פונקציות מעודכנות לשמות החדשים
create or replace function public.bb_check_quota(p_plan text) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_plan <> 'pro' and (select count(*) from billboards where partner_user_id = auth.uid() and partner_expires_at > now()) >= 3 then
    raise exception 'במסלול החינמי אפשר להחזיק עד 3 שיוכים פעילים. לשיוך נוסף צריך לשדרג ל-PRO';
  end if;
end $$;

create or replace function public.billboard_nearby(p_type text, p_lat double precision, p_lng double precision, p_radius int default 20)
returns table (id uuid, distance_m double precision, owned boolean)
language sql stable security definer set search_path = public as $$
  select b.id, bb_distance_m(p_lat, p_lng, b.lat, b.lng), coalesce(b.partner_expires_at > now(), false)
  from billboards b
  where b.icon_type = p_type
    and b.lat between p_lat - 0.002 and p_lat + 0.002
    and b.lng between p_lng - 0.0024 and p_lng + 0.0024
    and bb_distance_m(p_lat, p_lng, b.lat, b.lng) <= least(greatest(p_radius, 1), 200)
  order by 2;
$$;

create or replace function public.billboard_marketer_names()
returns table (user_id uuid, display_name text, specialty text)
language sql stable security definer set search_path = public as $$
  select h.user_id, h.display_name, h.specialty from billboard_hunters h
  where exists (select 1 from billboards b where (b.partner_user_id = h.user_id and b.partner_expires_at > now()) or b.franchisee_user_id = h.user_id or b.hunter_user_id = h.user_id);
$$;

create or replace function public.billboard_quota()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_plan text; v_used int; v_admin boolean;
begin
  if auth.uid() is null then return jsonb_build_object('plan','free','used',0,'limit',3,'admin',false); end if;
  select plan, is_admin into v_plan, v_admin from billboard_hunters where user_id = auth.uid();
  select count(*) into v_used from billboards where partner_user_id = auth.uid() and partner_expires_at > now();
  return jsonb_build_object('plan', coalesce(v_plan,'free'), 'used', v_used, 'limit', case when v_plan = 'pro' then null else 3 end, 'admin', coalesce(v_admin,false));
end $$;

-- פנייה: לזכיין מאומת, אחרת לשותף פעיל, אחרת למנהל. השותף נרשם לצורך עמלה.
create or replace function public.submit_lead(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare v_b billboards; v_id uuid; v_phone text := regexp_replace(coalesce(p->>'phone',''), '[^0-9+]', '', 'g');
  v_partner uuid; v_to uuid; v_route text;
begin
  select * into v_b from billboards where id = (p->>'billboard_id')::uuid and not hidden;
  if v_b.id is null then raise exception 'השלט לא נמצא'; end if;
  if char_length(v_phone) < 9 then raise exception 'צריך מספר טלפון תקין'; end if;
  if char_length(trim(coalesce(p->>'name',''))) < 2 then raise exception 'צריך שם'; end if;
  if (select count(*) from billboard_leads where phone = v_phone and created_at > now() - interval '1 day') >= 8 then
    raise exception 'נשלחו יותר מדי פניות מהמספר הזה היום. נסו שוב מחר';
  end if;
  if exists (select 1 from billboard_leads where phone = v_phone and billboard_id = v_b.id and created_at > now() - interval '10 minutes') then
    raise exception 'כבר שלחת פנייה לשלט הזה עכשיו. יחזרו אליך';
  end if;
  v_partner := case when v_b.partner_expires_at > now() then v_b.partner_user_id end;
  if v_b.franchisee_verified_at is not null and v_b.franchisee_user_id is not null then v_to := v_b.franchisee_user_id; v_route := 'franchisee';
  elsif v_partner is not null then v_to := v_partner; v_route := 'partner';
  else v_to := null; v_route := 'admin'; end if;
  insert into billboard_leads (billboard_id, recipient_user_id, partner_user_id, routed_to, sender_user_id, kind, name, phone, email, company, message, wanted_from, wanted_to)
  values (v_b.id, v_to, v_partner, v_route, auth.uid(), coalesce(p->>'kind','contact'), trim(p->>'name'), v_phone, nullif(trim(p->>'email'),''), nullif(trim(p->>'company'),''),
    nullif(trim(p->>'message'),''), nullif(p->>'wanted_from','')::date, nullif(p->>'wanted_to','')::date)
  returning id into v_id;
  update billboards set leads = leads + 1 where id = v_b.id;
  return v_id;
end $$;

create or replace function public.claim_billboard(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid(); v_plan text; v_id uuid; v_exp timestamptz; v_dist real;
  v_type text := p->>'icon_type'; v_lat double precision := (p->>'lat')::double precision; v_lng double precision := (p->>'lng')::double precision;
  v_glat double precision := nullif(p->>'gps_lat','')::double precision; v_glng double precision := nullif(p->>'gps_lng','')::double precision;
begin
  if v_uid is null then raise exception 'צריך להתחבר כדי ליצור כרטיס'; end if;
  if v_type is null or v_lat is null or v_lng is null then raise exception 'חסר סוג שלט או מיקום'; end if;
  if coalesce((p->>'ack')::boolean, false) is not true then raise exception 'צריך לאשר את ההצהרה לפני השמירה'; end if;
  if coalesce(trim(p->>'photo_path'), '') = '' then raise exception 'צריך צילום חי של השלט מהשטח'; end if;
  if (p->>'photo_path') not like v_uid::text || '/%' then raise exception 'התמונה לא שייכת לחשבון שלך'; end if;
  if (select count(*) from billboards where hunter_user_id = v_uid and created_at > now() - interval '1 day') >= 10 then
    raise exception 'אפשר ליצור עד 10 כרטיסים ביום. נסו שוב מחר';
  end if;
  v_plan := bb_ensure_hunter(p->>'display_name');
  perform pg_advisory_xact_lock(hashtext('bb:' || v_type || ':' || round(v_lat::numeric, 3) || ':' || round(v_lng::numeric, 3)));
  if exists (select 1 from billboard_nearby(v_type, v_lat, v_lng, 20)) then
    raise exception 'כבר קיים שלט מהסוג הזה ברדיוס 20 מטר מהנקודה';
  end if;
  perform bb_check_quota(v_plan);
  if v_glat is not null and v_glng is not null then v_dist := bb_distance_m(v_lat, v_lng, v_glat, v_glng); end if;
  v_exp := now() + interval '365 days';
  insert into billboards (icon_type, sign_kind, title, city, address, lat, lng, photo_path, width_m, height_m, operator_name, operator_phone,
    hours_mode, hours_from, hours_to, slot_type, slot_seconds, loop_seconds, availability, available_from, partner_user_id, partner_expires_at, hunter_user_id,
    gps_lat, gps_lng, gps_accuracy, pin_gps_distance_m, photo_taken_at)
  values (v_type, nullif(p->>'sign_kind',''), nullif(trim(p->>'title'),''), nullif(trim(p->>'city'),''), nullif(trim(p->>'address'),''), v_lat, v_lng, p->>'photo_path',
    nullif(p->>'width_m','')::numeric, nullif(p->>'height_m','')::numeric, nullif(trim(p->>'operator_name'),''), nullif(trim(p->>'operator_phone'),''),
    coalesce(p->>'hours_mode','24_7'), nullif(p->>'hours_from','')::time, nullif(p->>'hours_to','')::time,
    coalesce(p->>'slot_type','static_monthly'), nullif(p->>'slot_seconds','')::int, nullif(p->>'loop_seconds','')::int,
    coalesce(p->>'availability','now'), nullif(p->>'available_from','')::date, v_uid, v_exp, v_uid,
    v_glat, v_glng, nullif(p->>'gps_accuracy','')::real, v_dist, nullif(p->>'photo_taken_at','')::timestamptz)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'partner_expires_at', v_exp);
end $$;

create or replace function public.claim_existing(p_id uuid, p_name text default null) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_plan text; v_exp timestamptz;
begin
  if auth.uid() is null then raise exception 'צריך להתחבר'; end if;
  perform 1 from billboards where id = p_id and not hidden for update;
  if not found then raise exception 'השלט לא נמצא'; end if;
  if exists (select 1 from billboards where id = p_id and partner_expires_at > now()) then raise exception 'לכרטיס הזה כבר יש שותף פעיל'; end if;
  v_plan := bb_ensure_hunter(p_name);
  perform bb_check_quota(v_plan);
  v_exp := now() + interval '365 days';
  update billboards set partner_user_id = auth.uid(), partner_expires_at = v_exp, updated_at = now() where id = p_id;
  return jsonb_build_object('id', p_id, 'partner_expires_at', v_exp);
end $$;

create or replace function public.update_my_billboard(p_id uuid, p jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from billboards where id = p_id and ((partner_user_id = auth.uid() and partner_expires_at > now()) or (franchisee_user_id = auth.uid() and franchisee_verified_at is not null))) then
    raise exception 'אפשר לעדכן רק כרטיס שמשויך אליך';
  end if;
  update billboards set
    title = coalesce(nullif(trim(p->>'title'),''), title),
    availability = coalesce(p->>'availability', availability),
    available_from = case when p ? 'availability' then nullif(p->>'available_from','')::date else available_from end,
    hours_mode = coalesce(p->>'hours_mode', hours_mode),
    hours_from = case when p ? 'hours_mode' then nullif(p->>'hours_from','')::time else hours_from end,
    hours_to = case when p ? 'hours_mode' then nullif(p->>'hours_to','')::time else hours_to end,
    slot_type = coalesce(p->>'slot_type', slot_type),
    slot_seconds = case when p ? 'slot_type' then nullif(p->>'slot_seconds','')::int else slot_seconds end,
    loop_seconds = case when p ? 'slot_type' then nullif(p->>'loop_seconds','')::int else loop_seconds end,
    updated_at = now()
  where id = p_id;
end $$;

create or replace function public.update_lead_status(p_id uuid, p_status text) returns void language plpgsql security definer set search_path = public as $$
begin
  update billboard_leads set status = p_status where id = p_id and recipient_user_id = auth.uid();
  if not found then raise exception 'הפנייה לא נמצאה'; end if;
end $$;

-- דיווח: "זה השלט שלי" / טעות / הסרה / פרטיות
create or replace function public.submit_report(p jsonb) returns uuid language plpgsql security definer set search_path = public as $$
declare v_b billboards; v_id uuid; v_kind text := p->>'kind';
begin
  select * into v_b from billboards where id = (p->>'billboard_id')::uuid;
  if v_b.id is null then raise exception 'השלט לא נמצא'; end if;
  if v_kind not in ('franchisee_claim','error','removal','privacy') then raise exception 'סוג דיווח לא מוכר'; end if;
  if v_kind = 'franchisee_claim' and auth.uid() is null then raise exception 'כדי לבקש אימות זכיין צריך להתחבר'; end if;
  if char_length(trim(coalesce(p->>'name',''))) < 2 then raise exception 'צריך שם'; end if;
  if v_kind = 'franchisee_claim' and coalesce(trim(p->>'company'),'') = '' then raise exception 'צריך שם חברה'; end if;
  if nullif(p->>'doc_path','') is not null and (p->>'doc_path') not like auth.uid()::text || '/%' then raise exception 'המסמך לא שייך לחשבון שלך'; end if;
  if (select count(*) from billboard_reports where coalesce(phone,'') = coalesce(p->>'phone','-') and created_at > now() - interval '1 day') >= 10 then
    raise exception 'נשלחו יותר מדי דיווחים היום. נסו שוב מחר';
  end if;
  insert into billboard_reports (billboard_id, reporter_user_id, kind, name, phone, email, company, message, doc_path)
  values (v_b.id, auth.uid(), v_kind, trim(p->>'name'), nullif(trim(p->>'phone'),''), nullif(trim(p->>'email'),''), nullif(trim(p->>'company'),''), nullif(trim(p->>'message'),''), nullif(p->>'doc_path',''))
  returning id into v_id;
  if v_kind = 'privacy' then update billboards set photo_hidden = true where id = v_b.id; end if;
  if v_kind = 'removal' then update billboards set review_status = 'under_review' where id = v_b.id; end if;
  return v_id;
end $$;

create or replace function public.admin_reports() returns setof billboard_reports language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return query select * from billboard_reports order by (status = 'open') desc, created_at desc limit 300;
end $$;

create or replace function public.admin_resolve_report(p_id uuid, p_approve boolean, p_note text default null) returns void language plpgsql security definer set search_path = public as $$
declare r billboard_reports;
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  select * into r from billboard_reports where id = p_id; if r.id is null then raise exception 'הדיווח לא נמצא'; end if;
  update billboard_reports set status = case when p_approve then 'approved' else 'rejected' end, admin_note = p_note, handled_at = now() where id = p_id;
  if r.kind = 'franchisee_claim' and p_approve then
    update billboards set franchisee_user_id = r.reporter_user_id, franchisee_name = coalesce(r.company, r.name), franchisee_verified_at = now(), updated_at = now() where id = r.billboard_id;
  elsif r.kind = 'removal' then
    update billboards set hidden = p_approve, review_status = 'ok', updated_at = now() where id = r.billboard_id;
  elsif r.kind = 'privacy' and not p_approve then
    update billboards set photo_hidden = false where id = r.billboard_id;
  end if;
end $$;

create or replace function public.admin_overview() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return jsonb_build_object(
    'signs', (select count(*) from billboards), 'owned', (select count(*) from billboards where partner_expires_at > now()),
    'verified', (select count(*) from billboards where franchisee_verified_at is not null),
    'hidden', (select count(*) from billboards where hidden), 'hunters', (select count(*) from billboard_hunters),
    'pro', (select count(*) from billboard_hunters where plan = 'pro'), 'leads', (select count(*) from billboard_leads),
    'reports_open', (select count(*) from billboard_reports where status = 'open'),
    'far_pins', (select count(*) from billboards where pin_gps_distance_m > 150),
    'views', (select coalesce(sum(views),0) from billboards),
    'users', (select coalesce(jsonb_agg(x order by x->>'created_at' desc), '[]') from (
      select jsonb_build_object('user_id', h.user_id, 'display_name', h.display_name, 'plan', h.plan, 'is_admin', h.is_admin, 'created_at', h.created_at,
        'signs', (select count(*) from billboards b where b.partner_user_id = h.user_id and b.partner_expires_at > now())) x
      from billboard_hunters h order by h.created_at desc limit 200) t));
end $$;

create or replace function public.admin_release_billboard(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  update billboards set partner_user_id = null, partner_expires_at = null, updated_at = now() where id = p_id;
end $$;

create or replace function public.admin_leads() returns setof billboard_leads language plpgsql stable security definer set search_path = public as $$
begin
  if not bb_is_admin() then raise exception 'אין הרשאה'; end if;
  return query select * from billboard_leads where recipient_user_id is null order by created_at desc limit 200;
end $$;

revoke execute on function public.submit_report(jsonb), public.admin_reports(), public.admin_resolve_report(uuid, boolean, text) from public, anon, authenticated;
grant execute on function public.submit_report(jsonb) to anon, authenticated;
grant execute on function public.admin_reports(), public.admin_resolve_report(uuid, boolean, text) to authenticated;
revoke execute on function public.claim_billboard(jsonb) from public, anon;
grant execute on function public.claim_billboard(jsonb) to authenticated;
grant execute on function public.bb_is_admin() to authenticated;
