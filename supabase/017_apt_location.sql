-- 017: exact pin location for a property (set from the order map)
alter table public.apartments add column if not exists lat double precision, add column if not exists lng double precision;
alter table public.apartments add constraint apartments_latlng_eilat check (
  (lat is null and lng is null) or (lat between 29.45 and 29.65 and lng between 34.85 and 35.05));

create or replace function public.set_apt_location(p_apt uuid, p_lat double precision, p_lng double precision)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_lat is null or p_lng is null or p_lat not between 29.45 and 29.65 or p_lng not between 34.85 and 35.05 then
    raise exception 'המיקום חייב להיות באילת';
  end if;
  update apartments set lat = p_lat, lng = p_lng
   where id = p_apt and host_id = auth.uid() and deleted_at is null;
  if not found then raise exception 'הנכס לא שייך לך'; end if;
end $$;
revoke all on function public.set_apt_location(uuid, double precision, double precision) from public, anon;
grant execute on function public.set_apt_location(uuid, double precision, double precision) to authenticated;
