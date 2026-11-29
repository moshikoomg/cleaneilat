-- 024: GovMap API token (public, domain-locked by GovMap) for Israeli address search; empty = use the existing search
alter table public.settings add column if not exists govmap_token text;
