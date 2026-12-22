-- TiradA anon 2.0.51 (audit of APK 2.0.50, 2026-12-20)
-- Run AFTER report_2.0.50.sql and after client 2.0.51 is out
-- (2.0.51 no longer selects last_seen from public_profiles).
-- Idempotent, one transaction.
--   * public_profiles: last_seen column REMOVED from mass
--     issuance entirely (audit: is_admin/last_seen must not be
--     in the mass projection; is_admin kept only as the
--     badge/pin boolean, ghost/offline still masked);
--   * app_settings: RLS on, read for authenticated, writes
--     admin-only; telegram_link may only be a PUBLIC channel
--     link (https://t.me/<name>), private invites rejected
--     server-side too, not only by client validation.
begin;

drop view if exists public.public_profiles;
create view public.public_profiles as
  select
    p.id,
    case when masked then null else p.name end as name,
    case when masked then null else p.avatar end as avatar,
    case when masked then null else p.avatar_url end as avatar_url,
    p.mode,
    p.city,
    case when masked then false else p.online end as online,
    p.is_admin
  from public.profiles p
  cross join lateral (
    select (
      coalesce(p.mode, 'visible') in ('ghost', 'offline')
      and not coalesce(p.is_admin, false)
      and p.id is distinct from auth.uid()
      and not public._is_admin()
    ) as masked
  ) m;
revoke all on public.public_profiles from public, anon;
grant select on public.public_profiles to authenticated;

alter table public.app_settings enable row level security;
drop policy if exists app_settings_read on public.app_settings;
create policy app_settings_read on public.app_settings
  for select to authenticated using (true);
drop policy if exists app_settings_admin_write on public.app_settings;
create policy app_settings_admin_write on public.app_settings
  for all to authenticated
  using (public._is_admin()) with check (public._is_admin());

create or replace function public._telegram_link_public_only()
returns trigger language plpgsql as $$
begin
  if new.key = 'telegram_link' then
    if coalesce(new.value #>> '{}', '') !~ '^https://t\.me/[A-Za-z0-9_]{5,32}$' then
      raise exception 'telegram_link must be a public channel link';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists app_settings_telegram_public on public.app_settings;
create trigger app_settings_telegram_public
  before insert or update on public.app_settings
  for each row execute function public._telegram_link_public_only();

commit;

-- verification (read-only)
select count(*) as public_profiles_rows from public.public_profiles;
select key, value from public.app_settings where key = 'telegram_link';
select count(*) as admins from public.profiles where is_admin;
