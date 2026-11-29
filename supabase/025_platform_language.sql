-- 025: approved business-model adjustments
-- terms v2: no liquidated-damages amount / no immediate block (pending legal review); checklist = provider's report;
-- everyone re-accepts once.
create or replace function public.fn_terms_version() returns text language sql immutable as $$ select 'v2' $$;

-- contact exception: on the cleaning day, for an assigned order that is not finished, each side can reveal the
-- other side's phone (access to the property / emergency). Every reveal is logged.
create table if not exists public.contact_reveals (
  id uuid primary key default gen_random_uuid(), task_id uuid not null references public.tasks(id),
  user_id uuid not null references public.profiles(id), other_id uuid not null references public.profiles(id),
  created_at timestamptz not null default now());
alter table public.contact_reveals enable row level security;
create policy contact_reveals_admin on public.contact_reveals for select using (fn_is_admin());

create or replace function public.task_contact(p_task uuid) returns json language plpgsql security definer set search_path = public as $$
declare t tasks; a apartments; v_other uuid; p profiles;
begin
  select * into t from tasks where id = p_task;
  if t.id is null then raise exception 'ההזמנה לא נמצאה'; end if;
  select * into a from apartments where id = t.apartment_id;
  if a.host_id = auth.uid() and t.primary_cleaner is not null then v_other := t.primary_cleaner;
  elsif t.primary_cleaner = auth.uid() then v_other := a.host_id;
  else raise exception 'פרטי קשר זמינים רק לבעל הנכס ולספק המשובץ'; end if;
  if t.task_date <> fn_today() or t.status in ('cancelled','approved','submitted') then
    raise exception 'פרטי הקשר נפתחים רק ביום הניקיון, עד סיום העבודה'; end if;
  select * into p from profiles where id = v_other;
  if coalesce(trim(p.phone), '') = '' then raise exception 'לצד השני אין מספר טלפון שמור. אפשר לכתוב בצ׳אט.'; end if;
  insert into contact_reveals (task_id, user_id, other_id) values (t.id, auth.uid(), v_other);
  return json_build_object('name', split_part(coalesce(p.full_name, ''), ' ', 1), 'phone', p.phone);
end $$;
revoke all on function public.task_contact(uuid) from public, anon;
grant execute on function public.task_contact(uuid) to authenticated;

-- notification wording: the platform reports what the provider did, it does not promise arrival
do $$
declare d text;
begin
  d := pg_get_functiondef('public.take_job'::regproc);
  d := replace(d, '''המנקה '' || coalesce(split_part(me.full_name, '' '', 1), '''') || '' אישר/ה את הניקיון''', '''הספק '' || coalesce(split_part(me.full_name, '' '', 1), '''') || '' אישר/ה את ההזמנה''');
  d := replace(d, '''המנקה '' || coalesce(split_part(me.full_name, '' '', 1), '''') || '' אישר/ה ובדרך''', '''הספק '' || coalesce(split_part(me.full_name, '' '', 1), '''') || '' אישר/ה את ההזמנה''');
  if position('ובדרך' in d) > 0 then raise exception 'take_job wording patch failed'; end if;
  execute d;
  d := pg_get_functiondef('public.broadcast_tick'::regproc);
  d := replace(d, '''לא נמצא מנקה בזמן''', '''לא נמצא ספק זמין בזמן הזה''');
  d := replace(d, ''' בוטלה ולא חויבתם. אפשר להזמין שוב.''', ''' בוטלה ולא חויבתם. אפשר להזמין שוב או לבחור מועד אחר.''');
  execute d;
end $$;
