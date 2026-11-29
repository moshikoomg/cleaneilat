-- 020: "Top 4 match" around an area-level pin.
-- tier 1: free on the chosen day/window and within tier1_km of the pin
-- tier 2: free on that day elsewhere in Eilat (fills up to 4)
-- tier 3: nobody free that day -> the 4 cleaners free on the nearest following day (same window), tagged with that day
create or replace function public.cleaners_top4_public(p_lat double precision, p_lng double precision, p_date date, p_time time,
  p_hours numeric, p_ptype text, p_urgency text default 'urgent')
returns table (cid uuid, first_name text, rating numeric, rating_count int, km numeric, price int, lat double precision, lng double precision,
               on_call boolean, tier int, free_day date)
language plpgsql stable security definer set search_path = public as $$
declare v_hours numeric := least(greatest(coalesce(p_hours, 3), 1), 12); v_near numeric; d date; v_start time; v_end time; n int;
begin
  if p_lat is null or p_lng is null or p_lat not between 29.45 and 29.65 or p_lng not between 34.85 and 35.05 then return; end if;
  if p_date is null or p_date < fn_today() or p_date > fn_today() + 60 then return; end if;
  select coalesce(tier1_km, 3) into v_near from settings where id = 1;
  for i in 0..14 loop
    d := p_date + i;
    v_start := case when i = 0 then coalesce(p_time, case when d = fn_today() then (now() at time zone 'Asia/Jerusalem')::time else '09:00' end)
                    else coalesce(p_time, '09:00') end;
    v_end := case when extract(epoch from v_start) / 60 + v_hours * 60 >= 1439 then '23:59'::time else v_start + make_interval(mins => (v_hours * 60)::int) end;
    return query
    select x.id, x.fname, x.rating, x.rating_count, round(x.dist::numeric, 1), x.price,
           x.zlat + ((('x' || substr(md5(x.id::text), 1, 4))::bit(16)::int % 100) - 50) / 40000.0,
           x.zlng + ((('x' || substr(md5(x.id::text), 5, 4))::bit(16)::int % 100) - 50) / 35000.0,
           x.on_call, case when i > 0 then 3 when x.dist <= v_near then 1 else 2 end, d
    from (
      select distinct on (p.id) p.id, split_part(coalesce(c.full_name, p.full_name, ''), ' ', 1) fname,
             round(coalesce(p.rating, 0)::numeric, 1) rating, coalesce(p.rating_count, 0)::int rating_count,
             fn_cleaner_price(c, coalesce(p_ptype, 'vacation_apt'), v_hours, p_urgency) price, z.lat zlat, z.lng zlng, p.on_call,
             12742 * asin(sqrt(power(sin(radians(z.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(z.lat)) * power(sin(radians(z.lng - p_lng) / 2), 2))) dist
      from cleaners c join profiles p on p.id = c.id join eilat_zones z on z.key = any (c.zones)
      where c.status = 'approved' and p.role = 'cleaner' and p.status = 'approved' and p.blocked_at is null
        and coalesce(p_ptype, 'vacation_apt') = any (c.work_types)
        and (c.available_days is null or c.available_days = '{}' or extract(dow from d)::int = any (c.available_days))
        and not exists (select 1 from tasks o where o.primary_cleaner = p.id and o.task_date = d and o.status not in ('cancelled','approved','submitted')
                        and o.window_start < v_end and coalesce(o.window_end, '23:59') > v_start)
      order by p.id, dist
    ) x
    order by x.dist, x.on_call desc, x.price
    limit 4;
    get diagnostics n = row_count;
    exit when n > 0;
  end loop;
end $$;
grant execute on function public.cleaners_top4_public(double precision, double precision, date, time, numeric, text, text) to anon, authenticated;

-- zone centres verified against OpenStreetMap (Photon)
update eilat_zones z set lat = v.lat, lng = v.lng from (values ('shahamon',29.5476,34.9358),('mitzpe_yam',29.5560,34.9341),('ofir',29.5570,34.9440),('yaelim',29.5640,34.9530),('dekalim',29.5596,34.9495)) v(k,lat,lng) where z.key = v.k;
