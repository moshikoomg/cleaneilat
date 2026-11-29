-- 023: trust layer - terms acceptance, contact-sharing block in chat + admin log, per-order checklist, cleaner business document.

-- ---------- terms ----------
create table if not exists public.terms_acceptances (
  user_id uuid not null references public.profiles(id), role text not null check (role in ('host','cleaner')),
  version text not null, accepted_at timestamptz not null default now(), user_agent text,
  primary key (user_id, role, version));
alter table public.terms_acceptances enable row level security;
create policy terms_own on public.terms_acceptances for select using (user_id = auth.uid() or fn_is_admin());

create or replace function public.fn_terms_version() returns text language sql immutable as $$ select 'v1' $$;
create or replace function public.fn_terms_ok(p_uid uuid, p_role text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from terms_acceptances where user_id = p_uid and role = p_role and version = fn_terms_version()) $$;
create or replace function public.accept_terms(p_role text, p_ua text default null) returns text language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if p_role not in ('host','cleaner') then raise exception 'תפקיד לא תקין'; end if;
  insert into terms_acceptances (user_id, role, version, user_agent) values (auth.uid(), p_role, fn_terms_version(), left(p_ua, 300))
  on conflict do nothing;
  return fn_terms_version();
end $$;
create or replace function public.my_terms() returns table (role text, version text, accepted_at timestamptz) language sql stable security definer set search_path = public as $$
  select role, version, accepted_at from terms_acceptances where user_id = auth.uid() and version = fn_terms_version() $$;
grant execute on function public.accept_terms(text, text), public.my_terms() to authenticated;

-- owners must accept before ordering; cleaners before taking a job (admin actions are exempt)
create or replace function public.tg_tasks_terms() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or fn_is_admin() then return new; end if;
  if tg_op = 'INSERT' and new.source = 'host' and new.requested_by = auth.uid() and not fn_terms_ok(auth.uid(), 'host') then
    raise exception 'יש לאשר את תנאי השימוש לפני הזמנה ראשונה'; end if;
  if tg_op = 'UPDATE' and new.primary_cleaner = auth.uid() and old.primary_cleaner is distinct from new.primary_cleaner and not fn_terms_ok(auth.uid(), 'cleaner') then
    raise exception 'יש לאשר את תנאי ההתקשרות לפני קבלת עבודה'; end if;
  return new;
end $$;
create trigger tasks_terms before insert or update of primary_cleaner on public.tasks for each row execute function public.tg_tasks_terms();

-- ---------- contact sharing in chat ----------
create table if not exists public.admin_alerts (
  id uuid primary key default gen_random_uuid(), kind text not null, actor_id uuid references public.profiles(id),
  other_id uuid references public.profiles(id), excerpt text, created_at timestamptz not null default now(), seen_at timestamptz);
alter table public.admin_alerts enable row level security;
create policy admin_alerts_admin on public.admin_alerts for all using (fn_is_admin()) with check (fn_is_admin());
create index if not exists admin_alerts_created on public.admin_alerts (created_at desc);

-- true when a message tries to move the conversation off the platform:
-- an Israeli phone number (digits with any separators, or spelled in Hebrew/English words), an e-mail,
-- WhatsApp/Telegram/Instagram links or mentions, or an explicit "call me / my number" invitation.
create or replace function public.fn_contact_attempt(p_text text) returns boolean language plpgsql immutable set search_path = public as $$
declare s text := lower(coalesce(p_text, '')); w text[]; d text[];
begin
  w := array['אפס','אחת','אחד','שתיים','שניים','שתים','שלוש','שלש','ארבע','חמש','שש','שבע','שמונה','תשע',
             'zero','one','two','three','four','five','six','seven','eight','nine'];
  d := array['0','1','1','2','2','2','3','3','4','5','6','7','8','9','0','1','2','3','4','5','6','7','8','9'];
  for i in 1..array_length(w, 1) loop s := regexp_replace(s, '(^|[^א-תa-z])ו?' || w[i] || '(?=$|[^א-תa-z])', '\1' || d[i], 'g'); end loop;
  s := regexp_replace(s, '(?<=\d)[\s\-\.\(\)/_,]+(?=\d)', '', 'g');
  if s ~ '(^|\D)(\+?972|0)5\d{8}($|\D)' or s ~ '(^|\D)(\+?972|0)[23489]\d{7}($|\D)' or s ~ '(^|\D)\+?972\d{8,9}($|\D)' then return true; end if;
  if s ~ '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}' then return true; end if;
  if s ~ '(wa\.me|whatsapp|t\.me/|telegram|instagram|fb\.me|m\.me/)' then return true; end if;
  if s ~ '(וו?אט?ס[אה]?פ|וו?אצאפ|וו?צאפ|טלגרם|אינסטגרם|אינסטה)' then return true; end if;
  if s ~ '(תתקשר|תתקשרי|תתקשרו|תחייג|תחייגי|תצלצל|תצלצלי|המספר שלי|מספר הטלפון שלי|הטלפון שלי|תן לי מספר|תני לי מספר|תשלח לי מספר|תשלחי לי מספר|שלח לי מספר|שלחי לי מספר|נדבר בפרטי|נדבר בטלפון|נדבר מחוץ|מחוץ לאפליקציה)' then return true; end if;
  return false;
end $$;

create or replace function public.chat_send(p_other uuid, p_body text) returns json language plpgsql security definer set search_path = public as $$
declare me profiles; v_host uuid; v_cleaner uuid; v_body text := trim(coalesce(p_body, ''));
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null then raise exception 'not signed in'; end if;
  if v_body = '' or length(v_body) > 2000 then raise exception 'הודעה ריקה או ארוכה מדי'; end if;
  if me.role = 'cleaner' then v_host := p_other; v_cleaner := me.id; else v_host := me.id; v_cleaner := p_other; end if;
  if not (fn_chat_allowed(v_host, v_cleaner) or fn_is_admin()) then raise exception 'אין שיחה פתוחה עם המשתמש הזה'; end if;
  if fn_contact_attempt(v_body) then
    insert into admin_alerts (kind, actor_id, other_id, excerpt) values ('bypass_attempt', me.id, p_other, left(fn_mask_contacts(v_body), 200));
    insert into notices (audience, user_id, kind, title, body, expires_at) values
      ('user', me.id, 'alert', 'ההודעה לא נשלחה', 'אסור להעביר מספרי טלפון או פרטי קשר בצ׳אט. כל הסיכומים נשארים כאן, לטובת שני הצדדים. הניסיון תועד, וניסיונות חוזרים עלולים להוביל לחסימה.', now() + interval '2 days'),
      ('user', p_other, 'alert', 'ניסיון להעביר פרטי קשר נחסם', 'הצד השני ניסה לשלוח פרטי קשר בצ׳אט. מומלץ להמשיך רק דרך GetSponga, כך ההזמנה, התשלום והאחריות מתועדים.', now() + interval '2 days');
    return json_build_object('ok', false, 'blocked', true);
  end if;
  insert into messages (host_id, cleaner_id, sender_id, body) values (v_host, v_cleaner, me.id, v_body);
  return json_build_object('ok', true, 'blocked', false);
end $$;
grant execute on function public.chat_send(uuid, text) to authenticated;

-- safety net for direct inserts: never store an off-platform contact attempt
create or replace function public.tg_messages_mask() returns trigger language plpgsql set search_path = public as $$
begin
  if fn_contact_attempt(new.body) then raise exception 'אסור להעביר מספרי טלפון או פרטי קשר בצ׳אט'; end if;
  new.body := fn_mask_contacts(new.body);
  new.read_at := null;
  return new;
end $$;

create or replace function public.admin_alerts_seen() returns void language plpgsql security definer set search_path = public as $$
begin if not fn_is_admin() then raise exception 'admin only'; end if; update admin_alerts set seen_at = now() where seen_at is null; end $$;
grant execute on function public.admin_alerts_seen() to authenticated;

-- ---------- checklist ----------
create table if not exists public.checklist_templates (key text primary key, name text not null, items jsonb not null, sort int not null default 0);
alter table public.checklist_templates enable row level security;
create policy checklist_templates_read on public.checklist_templates for select using (true);
insert into public.checklist_templates (key, name, items, sort) values
 ('vacation', 'דירת נופש', '["החלפת מצעים ומגבות","ניקוי שירותים ומקלחת","מטבח: כיור, משטחים וכיריים","שטיפת רצפות","ניקוי אבק ממשטחים ורהיטים","פינוי פחים והחלפת שקיות","מילוי מתכלים (נייר, סבון)","בדיקת נזקים וחפצים שנשכחו"]', 1),
 ('building', 'חדר מדרגות / בניין', '["שטיפת לובי וכניסה","שטיפת חדר המדרגות בכל הקומות","ניקוי מעלית","ניקוי מעקות וידיות","ניקוי תיבות דואר","פינוי פחים בחדר האשפה","ניקוי דלתות זכוכית"]', 2),
 ('deep', 'ניקיון יסודי', '["כל סעיפי הניקיון הרגיל","ניקוי פנים ארונות מטבח","ניקוי תנור ומקרר מבפנים","ניקוי חלונות ומסילות","הסרת אבנית במקלחת ובברזים","ניקוי מאחורי ומתחת לרהיטים","ניקוי תריסים ומאווררים"]', 3)
on conflict (key) do update set name = excluded.name, items = excluded.items, sort = excluded.sort;
grant select on public.checklist_templates to anon, authenticated;

alter table public.apartments add column if not exists checklist jsonb;
alter table public.tasks add column if not exists checklist_items jsonb;

create or replace function public.fn_valid_checklist(p jsonb) returns boolean language sql immutable as $$
  select jsonb_typeof(p) = 'array' and jsonb_array_length(p) between 1 and 40
     and not exists (select 1 from jsonb_array_elements(p) e where jsonb_typeof(e) <> 'string' or length(trim(e #>> '{}')) not between 2 and 80) $$;
create or replace function public.fn_apt_checklist(p_apt uuid) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(a.checklist, (select items from checklist_templates where key = case when a.property_type = 'building_lobby' or a.kind = 'building' then 'building' else 'vacation' end))
  from apartments a where a.id = p_apt $$;
-- every new task freezes the property's current checklist
create or replace function public.tg_tasks_checklist() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.checklist_items is null then new.checklist_items := fn_apt_checklist(new.apartment_id); end if;
  return new;
end $$;
create trigger tasks_checklist before insert on public.tasks for each row execute function public.tg_tasks_checklist();

create or replace function public.apt_set_checklist(p_apt uuid, p_items jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  if not fn_owns_apartment(p_apt) then raise exception 'הנכס לא שייך לך'; end if;
  if not fn_valid_checklist(p_items) then raise exception 'צ׳קליסט: בין סעיף אחד ל-40, כל סעיף בין 2 ל-80 תווים'; end if;
  update apartments set checklist = (select jsonb_agg(trim(e #>> '{}')) from jsonb_array_elements(p_items) e) where id = p_apt;
  -- orders that nobody started yet follow the new list
  update tasks set checklist_items = (select checklist from apartments where id = p_apt)
   where apartment_id = p_apt and started_at is null and status in ('pending','scheduled') ;
end $$;
grant execute on function public.apt_set_checklist(uuid, jsonb) to authenticated;

-- completion requires a V on every item frozen on this order (keys c0..cN), plus the finish photos
create or replace function public.finish_cleaning(p_task uuid, p_photos jsonb, p_checklist jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare t tasks; k text; v_kind text; n int;
begin
  select * into t from tasks where id = p_task for update;
  if t.id is null or t.primary_cleaner is distinct from auth.uid() then raise exception 'המשימה לא משובצת אליך'; end if;
  if t.status not in ('in_progress','needs_fix') then raise exception 'הניקיון לא התחיל'; end if;
  select kind into v_kind from apartments where id = t.apartment_id;
  foreach k in array case when v_kind = 'building' then array['entrance','stairs'] else array['living','bath'] end loop
    if coalesce(p_photos->>k, '') = '' then raise exception 'חסרות תמונות סיום'; end if;
  end loop;
  if t.checklist_items is not null and jsonb_array_length(t.checklist_items) > 0 then
    n := jsonb_array_length(t.checklist_items);
    for i in 0..n - 1 loop
      if coalesce(p_checklist->>('c' || i), 'false') <> 'true' then raise exception 'יש לסמן V על כל סעיפי הצ׳קליסט'; end if;
    end loop;
  elsif exists (select 1 from jsonb_each(p_checklist) where value <> 'true'::jsonb) or p_checklist = '{}'::jsonb then
    raise exception 'יש לסמן את כל סעיפי הצ׳ק-ליסט';
  end if;
  update tasks set status = 'submitted', finished_at = now(), photos = p_photos, checklist = p_checklist where id = p_task;
end $$;

-- ---------- cleaner business document ----------
alter table public.cleaners add column if not exists doc_path text;
create or replace function public.cleaner_set_doc(p_path text) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_path is null or p_path !~ ('^' || auth.uid()::text || '/') then raise exception 'קובץ לא תקין'; end if;
  update cleaners set doc_path = p_path, updated_at = now() where id = auth.uid();
  if not found then raise exception 'קודם ממלאים את טופס ההצטרפות'; end if;
  update profiles set business_doc_path = p_path where id = auth.uid();
end $$;
grant execute on function public.cleaner_set_doc(text) to authenticated;

-- a cleaner cannot be approved without the business document
create or replace function public.tg_profiles_cleaner_doc() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'approved' and old.status is distinct from 'approved' and coalesce(new.role, '') in ('cleaner','pending')
     and coalesce(new.desired_role, new.role) = 'cleaner'
     and exists (select 1 from cleaners c where c.id = new.id and c.doc_path is null) then
    raise exception 'אי אפשר לאשר מנקה בלי אישור עוסק / צילום פנקס קבלות';
  end if;
  return new;
end $$;
create trigger profiles_cleaner_doc before update of status on public.profiles for each row execute function public.tg_profiles_cleaner_doc();

-- "ספק מאומת" badge only when the business document was uploaded (applied as migration verified_needs_doc):
-- cleaners_offer_public now returns (c.doc_path is not null) as verified.
