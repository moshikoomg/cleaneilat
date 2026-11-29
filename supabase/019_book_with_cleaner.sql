-- 019: booking with a chosen cleaner, voice note supported (supersedes book_cleaning_pick, which now forwards here)
create or replace function public.book_with_cleaner(p_apt uuid, p_date date, p_time time, p_urgency text, p_hours numeric, p_note text, p_voice text, p_cleaner uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare a apartments; s settings; c cleaners; v_total numeric; v_fee numeric; v_id uuid; v_start time; v_rate numeric; v_ok boolean;
begin
  if p_cleaner is null then return book_cleaning(p_apt, p_date, p_time, p_urgency, p_hours, p_note, p_voice); end if;
  if not fn_owns_apartment(p_apt) then raise exception 'הנכס לא שייך לך'; end if;
  if p_urgency not in ('scheduled','urgent') then raise exception 'סוג הזמנה לא תקין'; end if;
  if p_hours is null or p_hours < 1 or p_hours > 12 then raise exception 'משך הניקיון: בין שעה ל-12 שעות'; end if;
  if p_date < fn_today() or p_date > fn_today() + 60 then raise exception 'בחרו תאריך מהיום ועד חודשיים קדימה'; end if;
  if p_voice is not null and p_voice !~ ('^' || p_apt::text || '/') then raise exception 'קובץ הקלטה לא תקין'; end if;
  if (select count(*) from tasks where requested_by = auth.uid() and created_at > now() - interval '1 hour') >= 10 then raise exception 'יותר מדי הזמנות בשעה האחרונה'; end if;
  select * into a from apartments where id = p_apt; select * into s from settings where id = 1;
  select * into c from cleaners where id = p_cleaner and status = 'approved';
  if c.id is null then return book_cleaning(p_apt, p_date, p_time, p_urgency, p_hours, p_note, p_voice); end if;
  v_total := fn_cleaner_price(c, coalesce(a.property_type, 'vacation_apt'), p_hours, p_urgency);
  v_fee := round(v_total * s.platform_fee_pct / 100);
  v_rate := c.hourly_rate;
  v_start := coalesce(p_time, case when p_date = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end);
  insert into tasks (apartment_id, task_date, window_start, window_end, status, source, requested_by, request_note, is_urgent,
                     urgency, est_hours, hourly_rate, total_client_price, cleaner_payout, platform_fee, price, voice_note_path,
                     broadcast_status, broadcast_tier, broadcast_at, offer_status, preferred_cleaner)
  values (p_apt, p_date, v_start,
          case when extract(epoch from v_start) / 60 + p_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (p_hours * 60)::int) end,
          'pending', 'host', auth.uid(), nullif(trim(p_note), ''), p_urgency = 'urgent', p_urgency, p_hours, v_rate,
          v_total, v_total - v_fee, v_fee, v_total - v_fee, p_voice, 'broadcasting', 1, now(), 'none', p_cleaner)
  returning id into v_id;
  select exists (select 1 from fn_broadcast_targets(v_id, 1) t where t = p_cleaner) into v_ok;
  if v_ok then perform fn_broadcast_push(v_id, 1);
  else update tasks set preferred_cleaner = null, broadcast_tier = 2 where id = v_id; perform fn_broadcast_push(v_id, 2); end if;
  return v_id;
end $$;
revoke all on function public.book_with_cleaner(uuid, date, time, text, numeric, text, text, uuid) from public, anon;
grant execute on function public.book_with_cleaner(uuid, date, time, text, numeric, text, text, uuid) to authenticated;
create or replace function public.book_cleaning_pick(p_apt uuid, p_date date, p_time time, p_urgency text, p_hours numeric, p_note text, p_cleaner uuid)
returns uuid language sql security definer set search_path = public as $$ select book_with_cleaner(p_apt, p_date, p_time, p_urgency, p_hours, p_note, null, p_cleaner) $$;
