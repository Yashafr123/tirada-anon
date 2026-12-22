-- ============================================================
-- TiradA anon 2.0.52 — OWNER SQL (Supabase SQL editor).
-- Audit: TiradA-2.0.51-source-audit-ru (2026-12-20), P0/P1 SQL.
--
-- RUN ORDER (strict): report_2.0.49.sql -> report_2.0.50.sql
--   -> report_2.0.51.sql -> THIS FILE. One transaction,
--   idempotent: re-running THIS file is safe; re-running any
--   OLDER file after it is NOT (see README.md, do-not-rerun).
--   The guard below aborts if 2.0.49 is not recorded in
--   schema_migrations. 2.0.50/2.0.51 never recorded themselves;
--   this file re-asserts their objects (masked public_profiles
--   without last_seen, my_profile, leaderboard, app_settings
--   authenticated-read + public-Telegram trigger) and then
--   records 2.0.50, 2.0.51 and 2.0.52.
--
-- CLIENT ORDER: run only AFTER client 2.0.52 is out, i.e. the
-- client no longer reads profiles directly (own row =
-- my_profile(), others = public_profiles), no longer lists
-- photo_reactions / place_reviews rows directly (counts =
-- photo_reaction_counts(), reviews = place_reviews_public),
-- and passes a terms version to set_consent(p_version)
-- (no-arg calls still work and stamp the server version).
-- Older clients keep working for chat/DM/presence writes, but
-- their direct profiles/reactions/reviews reads will fail
-- closed instead of leaking — that is the point of P0-1.
--
-- ADMIN: only prydmn7@gmail.com. is_admin is reset from the
-- auth email (case-insensitive) and _is_admin() now requires
-- BOTH the flag AND that email, so a stray flag flip (or an
-- old SQL re-run) cannot mint another admin. Nickname never
-- grants admin. Take a backup first.
--
-- What this file does:
--   P0-1 profiles: direct SELECT revoked for anon and
--        authenticated (table + every column). Sole exception:
--        SELECT(id) on the OWN row only, because Postgres
--        requires SELECT on the WHERE column for the client's
--        own-row UPDATEs (presence/mode/avatar ... eq id).
--        Own data = my_profile() (explicit columns, no
--        to_jsonb), others = public_profiles (ghost/offline
--        name/avatar/city/online masked, no last_seen).
--   P0-2 app_settings: drop app_settings_select AND
--        app_settings_read, revoke anon, read = authenticated,
--        write = admin; telegram_link public-only re-asserted
--        in trigger and admin_set_setting.
--   P0-4 schema_migrations 50/51/52 + order guard.
--   P1   leaderboard excludes ghost/offline others entirely
--        (no masked row, no xp/order leak); self and the
--        admin still see their rows.
--   P1   feedback: anon rate-limit (global + same-text caps,
--        advisory lock; DB has no client IP), auth cap kept.
--   P1   ban-guard: blocks table, DELETE guards (account
--        deletion exempt via a transaction-local flag),
--        Storage insert/update policies reject banned users,
--        invite RPCs reject banned callers, resolve honours
--        blocks.
--   P1   save_stats_capped: streak +1 per UTC day max (was
--        +7 per call), bestStreak can only follow a real
--        streak increase, +1/day max, both charged to gain.
--   P1   admin_queue_push limits (5/hour, 20/day, broadcast
--        2/day, identical-push dedupe 1h); emergency location
--        30/day cap; admin_user_card explicit columns;
--        admin_badge oracle revoked from the API.
--   P1   set_consent(p_version): consent_version column,
--        version must match app_settings.terms_version.
--   P1   word-filter: img:/voc:/stk: pass only as validated
--        own-storage references; k:system / kind=system only
--        admin/service; report: only as a self-ping.
--   P1   chat_messages block check (when a to_id column
--        exists) + kind allowlist; chat-kind pings count
--        against the 20/minute chat limit, not 60.
--   P1   place_photos url must be own place-photos object
--        (public) or pp:<own path> (friends); friends rows
--        readable only by owner/admin/mutual followers.
--        photo_reactions: no row listing (own rows only),
--        counts via photo_reaction_counts(). place_reviews:
--        ghost user_id masked in place_reviews_public, direct
--        select own/admin only, anon via the view.
--   P1   retention deadlines in cleanup_old_data() for chat,
--        pings, reports, feedback, admin_log, announcements,
--        invites, drops (+ existing ones); pg_cron daily job
--        scheduled if the extension is already enabled.
--   P1   rate-limit triggers take advisory locks (no race at
--        the boundary). chat-media upload must name a real,
--        non-blocked recipient folder.
-- NOT in SQL (owner/client, see README): prod evidence dump,
-- send-fcm code, old DM-media cleanup, Telegram link rotation,
-- Auth settings, client fallback removal.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Order guard + prerequisites
-- ------------------------------------------------------------
create table if not exists public.schema_migrations (
  version    text primary key,
  applied_at timestamptz not null default now()
);
alter table public.schema_migrations enable row level security;
revoke all on public.schema_migrations
  from public, anon, authenticated;

do $$
declare t text;
begin
  if not exists (select 1 from public.schema_migrations
                  where version = '2.0.49') then
    raise exception
      'order guard: 2.0.49 not recorded in schema_migrations. '
      'Run report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql first.';
  end if;
  foreach t in array array[
    'profiles','app_settings','chat_messages','pings','blocks',
    'feedback','place_photos','place_reviews','photo_reactions',
    'invite_codes','admin_push_queue','reports','follows']
  loop
    if to_regclass('public.' || t) is null then
      raise exception 'order guard: table public.% missing; '
        'base schema (2.0.49) not applied', t;
    end if;
  end loop;
end $$;

-- New columns used below (idempotent).
alter table public.profiles
  add column if not exists consent_version text,
  add column if not exists stats_streak_day date;

-- ------------------------------------------------------------
-- 1. Admin = prydmn7@gmail.com only (flag + email)
-- ------------------------------------------------------------
update public.profiles
   set is_admin = id in (select id from auth.users
                          where lower(email) = 'prydmn7@gmail.com');

create or replace function public._is_admin()
returns boolean language sql security definer stable
set search_path = public as $$
  select exists (
    select 1
      from public.profiles p
      join auth.users u on u.id = p.id
     where p.id = auth.uid()
       and coalesce(p.is_admin, false)
       and lower(u.email) = 'prydmn7@gmail.com');
$$;
revoke all on function public._is_admin() from public;
grant execute on function public._is_admin()
  to anon, authenticated;

-- assert_admin unchanged in contract (service_role / SQL
-- editor owner pass; app callers must be the admin above).
create or replace function public.assert_admin()
returns void language plpgsql security definer
set search_path = public as $$
begin
  if auth.uid() is null then
    if current_user in ('postgres', 'service_role',
                        'supabase_admin') then
      return;
    end if;
    raise exception 'admin only';
  end if;
  if not public._is_admin() then
    raise exception 'admin only';
  end if;
end $$;
revoke all on function public.assert_admin() from public, anon;
grant execute on function public.assert_admin()
  to authenticated;

-- Helpers for policies/triggers below.
create or replace function public._is_banned_me()
returns boolean language sql security definer stable
set search_path = public as $$
  select auth.uid() is not null and exists (
    select 1 from public.profiles
     where id = auth.uid()
       and banned_until is not null
       and banned_until > now());
$$;
revoke all on function public._is_banned_me() from public, anon;
grant execute on function public._is_banned_me()
  to authenticated;

create or replace function public._uuid_or_null(p_text text)
returns uuid language sql immutable as $$
  select case
    when p_text ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    then p_text::uuid end;
$$;
revoke all on function public._uuid_or_null(text) from public, anon;
grant execute on function public._uuid_or_null(text)
  to authenticated;

create or replace function public._block_between_me(p_other uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select p_other is not null
     and auth.uid() is not null
     and p_other <> auth.uid()
     and exists (
       select 1 from public.blocks b
        where (b.blocker_id = auth.uid() and b.blocked_id = p_other)
           or (b.blocker_id = p_other and b.blocked_id = auth.uid()));
$$;
revoke all on function public._block_between_me(uuid)
  from public, anon;
grant execute on function public._block_between_me(uuid)
  to authenticated;

do $$
declare n int;
begin
  select count(*) into n from public.profiles where is_admin;
  if n <> 1 then
    raise notice 'WARNING: admins = % (expected exactly 1, '
      'prydmn7@gmail.com). If 0, that account has no profile '
      'row yet; admin RPCs stay closed until it does.', n;
  end if;
end $$;

-- ------------------------------------------------------------
-- 2. P0-1 profiles: no direct SELECT (own id column only)
-- ------------------------------------------------------------
alter table public.profiles enable row level security;
drop policy if exists profiles_select_authenticated
  on public.profiles;
drop policy if exists profiles_select_own_id on public.profiles;
drop policy if exists profiles_insert_own on public.profiles;
drop policy if exists profiles_update_own on public.profiles;

revoke select on public.profiles
  from public, anon, authenticated;
-- Column-level grants survive a table-level revoke: drop
-- SELECT on every column explicitly.
do $$
declare c record;
begin
  for c in
    select column_name from information_schema.columns
     where table_schema = 'public' and table_name = 'profiles'
  loop
    execute format(
      'revoke select (%I) on public.profiles '
      'from public, anon, authenticated', c.column_name);
  end loop;
end $$;
-- Sole exception, own row only (see header): UPDATE ... WHERE
-- id = uid needs SELECT(id); RLS below limits it to own row,
-- so no other user's id/name/avatar/online is readable here.
grant select (id) on public.profiles to authenticated;
create policy profiles_select_own_id on public.profiles
  for select to authenticated using (id = auth.uid());

-- Write side as in 2.0.49 (never is_admin/stats/ban/consent).
revoke insert, update, delete on public.profiles
  from public, anon, authenticated;
grant insert (id, name, avatar, avatar_url, mode, city, online,
              last_seen, favorites)
  on public.profiles to authenticated;
grant update (name, avatar, avatar_url, mode, city, online,
              last_seen, favorites, app_version)
  on public.profiles to authenticated;
create policy profiles_insert_own on public.profiles
  for insert to authenticated with check (id = auth.uid());
create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- No delete policy: delete_account() RPC only.

-- Others: masked projection, no last_seen (2.0.51 shape).
drop view if exists public.public_profiles;
create view public.public_profiles as
  select
    p.id,
    case when masked then null else p.name end as name,
    case when masked then null else p.avatar end as avatar,
    case when masked then null else p.avatar_url end as avatar_url,
    p.mode,
    case when masked then null else p.city end as city,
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

-- Own row: explicit column list, never to_jsonb(p), so a
-- future sensitive column cannot leak by default.
create or replace function public.my_profile()
returns jsonb language sql security definer stable
set search_path = public as $$
  select jsonb_build_object(
    'id', p.id,
    'name', p.name,
    'avatar', p.avatar,
    'avatar_url', p.avatar_url,
    'mode', p.mode,
    'city', p.city,
    'online', p.online,
    'last_seen', p.last_seen,
    'favorites', p.favorites,
    'stats', p.stats,
    'is_admin', p.is_admin,
    'accepted_terms_at', p.accepted_terms_at,
    'age16_confirmed', p.age16_confirmed,
    'consent_version', p.consent_version,
    'banned_until', p.banned_until,
    'ban_reason', p.ban_reason,
    'app_version', p.app_version,
    'created_at', p.created_at)
  from public.profiles p
  where p.id = auth.uid();
$$;
revoke all on function public.my_profile() from public, anon;
grant execute on function public.my_profile() to authenticated;

-- Leaderboard: ghost/offline others are EXCLUDED, not masked
-- (a masked row still leaked xp and rank). Banned others too.
create or replace function public.leaderboard(p_limit int default 80)
returns table (id uuid, name text, avatar text, avatar_url text,
               mode text, xp int)
language sql security definer stable
set search_path = public as $$
  select p.id, p.name, p.avatar, p.avatar_url, p.mode,
         (coalesce((p.stats->>'tasks')::int,0) * 20
        + coalesce((p.stats->>'questSteps')::int,0) * 15
        + coalesce((p.stats->>'quests')::int,0) * 100
        + coalesce((p.stats->>'routes')::int,0) * 40
        + coalesce((p.stats->>'nights')::int,0) * 30
        + coalesce((p.stats->>'photos')::int,0) * 25
        + coalesce((p.stats->>'votes')::int,0) * 5
        + coalesce((p.stats->>'aiXp')::int,0)
        + least(30, greatest(0, greatest(
            coalesce((p.stats->>'bestStreak')::int,0),
            coalesce((p.stats->>'streak')::int,0))))
          * least(30, greatest(0, greatest(
            coalesce((p.stats->>'bestStreak')::int,0),
            coalesce((p.stats->>'streak')::int,0)))) * 2) as xp
    from public.profiles p
   where p.id = auth.uid()
      or public._is_admin()
      or (coalesce(p.mode, 'visible') not in ('ghost', 'offline')
          and (p.banned_until is null or p.banned_until <= now()))
   order by xp desc
   limit least(greatest(coalesce(p_limit, 80), 1), 200);
$$;
revoke all on function public.leaderboard(int) from public, anon;
grant execute on function public.leaderboard(int)
  to authenticated;

-- admin_badge() was an is_admin oracle for any uuid and the
-- client does not call it: close it to the API entirely.
do $$
begin
  if to_regprocedure('public.admin_badge(uuid)') is not null then
    execute 'revoke all on function public.admin_badge(uuid) '
            'from public, anon, authenticated';
  end if;
end $$;

-- ------------------------------------------------------------
-- 3. P0-2 app_settings: no anon read, admin write, public
--    Telegram link only; terms_version seed for set_consent.
-- ------------------------------------------------------------
alter table public.app_settings enable row level security;
drop policy if exists app_settings_select on public.app_settings;
drop policy if exists app_settings_read on public.app_settings;
drop policy if exists app_settings_admin_write
  on public.app_settings;
revoke all on public.app_settings from public, anon, authenticated;
grant select on public.app_settings to authenticated;
create policy app_settings_read on public.app_settings
  for select to authenticated using (true);
create policy app_settings_admin_write on public.app_settings
  for all to authenticated
  using (public._is_admin()) with check (public._is_admin());

insert into public.app_settings (key, value) values
  ('telegram_link', '"https://t.me/anoncarmiel"'::jsonb),
  ('terms_version', '"2026-12-20"'::jsonb)
on conflict (key) do nothing;

create or replace function public._telegram_link_public_only()
returns trigger language plpgsql as $$
begin
  if new.key = 'telegram_link'
     and coalesce(new.value #>> '{}', '')
         !~ '^https://t\.me/[A-Za-z0-9_]{5,32}$' then
    raise exception 'telegram_link must be a public channel link';
  end if;
  if new.key = 'terms_version'
     and coalesce(new.value #>> '{}', '')
         !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}([.-][A-Za-z0-9.-]{1,20})?$' then
    raise exception 'terms_version must look like 2026-12-20';
  end if;
  return new;
end $$;
revoke all on function public._telegram_link_public_only()
  from public, anon, authenticated;
drop trigger if exists app_settings_telegram_public
  on public.app_settings;
create trigger app_settings_telegram_public
  before insert or update on public.app_settings
  for each row execute function public._telegram_link_public_only();

create or replace function public.admin_set_setting(
  p_key text, p_value jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
begin
  perform public.assert_admin();
  if p_key = 'maintenance' or p_key ~ '^feature_[a-z0-9_]{1,40}$' then
    if jsonb_typeof(p_value) <> 'boolean' then
      raise exception 'setting % must be boolean', p_key;
    end if;
  elsif p_key = 'min_version' then
    if jsonb_typeof(p_value) <> 'string'
       or (p_value #>> '{}') !~ '^[0-9]+\.[0-9]+\.[0-9]+$' then
      raise exception 'min_version must be a "x.y.z" string';
    end if;
  elsif p_key = 'telegram_link' then
    if jsonb_typeof(p_value) <> 'string'
       or (p_value #>> '{}') !~ '^https://t\.me/[A-Za-z0-9_]{5,32}$' then
      raise exception
        'telegram_link must be a public https://t.me/<name> link';
    end if;
  elsif p_key = 'terms_version' then
    if jsonb_typeof(p_value) <> 'string'
       or (p_value #>> '{}')
          !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}([.-][A-Za-z0-9.-]{1,20})?$' then
      raise exception 'terms_version must look like "2026-12-20"';
    end if;
  else
    raise exception 'setting not allowed';
  end if;
  insert into public.app_settings (key, value, updated_by)
  values (p_key, p_value, auth.uid())
  on conflict (key) do update
    set value = excluded.value, updated_at = now(),
        updated_by = auth.uid();
  perform public._admin_log('set_setting', p_key, 'setting', null,
    jsonb_build_object('value', p_value));
  return jsonb_build_object('ok', true, 'key', p_key);
end $$;
revoke all on function public.admin_set_setting(text, jsonb)
  from public, anon;
grant execute on function public.admin_set_setting(text, jsonb)
  to authenticated;

-- ------------------------------------------------------------
-- 4. set_consent with terms version
-- ------------------------------------------------------------
drop function if exists public.set_consent();
drop function if exists public.set_consent(text);
create function public.set_consent(p_version text default null)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  v_current text;
  v_old_version text;
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  select value #>> '{}' into v_current
    from public.app_settings where key = 'terms_version';
  v_current := coalesce(nullif(btrim(v_current), ''), '2026-12-20');
  if p_version is not null
     and btrim(p_version) <> v_current then
    raise exception 'terms version outdated: server %, client %',
      v_current, p_version;
  end if;
  select consent_version into v_old_version
    from public.profiles where id = auth.uid();
  if not found then raise exception 'profile not found'; end if;
  update public.profiles
     set accepted_terms_at = case
           when v_old_version is distinct from v_current
             then now()
           else coalesce(accepted_terms_at, now()) end,
         age16_confirmed = true,
         consent_version = v_current
   where id = auth.uid();
  return jsonb_build_object('ok', true,
                            'consent_version', v_current);
end $$;
revoke all on function public.set_consent(text) from public, anon;
grant execute on function public.set_consent(text)
  to authenticated;

-- ------------------------------------------------------------
-- 5. Ban-guard: blocks, DELETE, Storage, invite RPCs
-- ------------------------------------------------------------
-- INSERT/UPDATE guard as in 2.0.49, now also on blocks.
create or replace function public.ban_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  j jsonb := to_jsonb(new);
  actor uuid;
begin
  if auth.uid() is null
     and current_user in ('postgres', 'service_role',
                          'supabase_admin') then
    return new;
  end if;
  actor := coalesce(
    auth.uid(),
    (j->>'from_id')::uuid,
    (j->>'user_id')::uuid,
    (j->>'owner_id')::uuid,
    (j->>'reporter_id')::uuid,
    (j->>'blocker_id')::uuid,
    case when tg_table_name = 'profiles'
         then (j->>'id')::uuid end);
  if actor is not null and exists (
    select 1 from public.profiles
     where id = actor
       and banned_until is not null
       and banned_until > now()) then
    raise exception 'account banned';
  end if;
  return new;
end $$;
revoke all on function public.ban_guard()
  from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array[
    'profiles','pings','chat_messages','place_photos',
    'place_reviews','profile_locations','follows','reports',
    'feedback','device_tokens','photo_reactions',
    'user_stickers','saved_routes','ready_routes','blocks']
  loop
    if to_regclass('public.' || t) is not null then
      execute format(
        'drop trigger if exists aaa_ban_guard on public.%I', t);
      execute format(
        'create trigger aaa_ban_guard before insert or update '
        'on public.%I for each row '
        'execute function public.ban_guard()', t);
    end if;
  end loop;
end $$;

-- DELETE guard: a banned caller cannot delete content/rows.
-- Exempt: owner/service (auth.uid() null) and account
-- deletion, which sets tirada.allow_delete=1 transaction-
-- locally in _delete_user_data() below. Deleting someone
-- else's row as recipient/admin keys on the CALLER, so
-- inbox cleanup by an unbanned recipient still works.
create or replace function public.ban_guard_delete()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  if coalesce(current_setting('tirada.allow_delete', true), '')
       = '1' then
    return old;
  end if;
  if auth.uid() is null
     and current_user in ('postgres', 'service_role',
                          'supabase_admin') then
    return old;
  end if;
  if auth.uid() is not null and exists (
    select 1 from public.profiles
     where id = auth.uid()
       and banned_until is not null
       and banned_until > now()) then
    raise exception 'account banned';
  end if;
  return old;
end $$;
revoke all on function public.ban_guard_delete()
  from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array[
    'profiles','pings','chat_messages','place_photos',
    'place_reviews','profile_locations','follows','blocks',
    'device_tokens','photo_reactions','user_stickers',
    'saved_routes','ready_routes']
  loop
    if to_regclass('public.' || t) is not null then
      execute format(
        'drop trigger if exists aaa_ban_guard_delete '
        'on public.%I', t);
      execute format(
        'create trigger aaa_ban_guard_delete before delete '
        'on public.%I for each row '
        'execute function public.ban_guard_delete()', t);
    end if;
  end loop;
end $$;

-- Account deletion: same reach as 2.0.49 plus push_log and
-- nulling creator links; sets the delete-guard exemption.
create or replace function public._delete_user_data(p_uid uuid)
returns void language plpgsql security definer
set search_path = public as $$
begin
  perform set_config('tirada.allow_delete', '1', true);
  begin delete from public.photo_reactions where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.user_stickers where owner_id = p_uid;
  exception when undefined_table then null;
            when undefined_column then
    begin delete from public.user_stickers where user_id = p_uid;
    exception when undefined_table or undefined_column then null;
    end;
  end;
  begin delete from public.place_photos where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.place_reviews where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.saved_routes where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.ready_routes where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.feedback where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.invite_codes where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.invite_resolve_attempts
         where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.push_log where user_id = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin
    update public.announcements set created_by = null
     where created_by = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin
    update public.admin_push_queue set created_by = null
     where created_by = p_uid;
  exception when undefined_table or undefined_column then null; end;
  begin delete from public.follows
         where from_id = p_uid or to_id = p_uid;
  exception when undefined_table then null; end;
  delete from public.blocks
   where blocker_id = p_uid or blocked_id = p_uid;
  delete from public.reports where reporter_id = p_uid;
  delete from public.chat_messages where from_id = p_uid;
  delete from public.pings where from_id = p_uid or to_id = p_uid;
  delete from public.profile_locations where user_id = p_uid;
  delete from public.device_tokens where user_id = p_uid;
  delete from public.profiles where id = p_uid;
  delete from auth.users where id = p_uid;
end $$;
revoke all on function public._delete_user_data(uuid)
  from public, anon, authenticated;

create or replace function public.delete_account()
returns void language plpgsql security definer
set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  perform public._delete_user_data(auth.uid());
end $$;
revoke all on function public.delete_account() from public, anon;
grant execute on function public.delete_account()
  to authenticated;

-- Storage: no trigger on storage.objects (Supabase-owned);
-- the ban check lives in the insert/update policies instead.
-- Delete stays allowed so a banned user can still remove
-- own files (and account deletion can sweep them).
drop policy if exists tirada_public_buckets_insert
  on storage.objects;
create policy tirada_public_buckets_insert on storage.objects
  for insert to authenticated with check (
    bucket_id in ('avatars', 'stickers', 'place-photos')
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public._is_banned_me());
drop policy if exists tirada_public_buckets_update
  on storage.objects;
create policy tirada_public_buckets_update on storage.objects
  for update to authenticated
  using (bucket_id in ('avatars', 'stickers', 'place-photos')
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me())
  with check (bucket_id in ('avatars', 'stickers', 'place-photos')
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me());

-- chat-media: sender folder = me, recipient folder = a real
-- profile I am not blocked with, and I am not banned.
drop policy if exists tirada_chat_media_insert
  on storage.objects;
create policy tirada_chat_media_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
    and public._uuid_or_null((storage.foldername(name))[2])
        is not null
    and exists (
      select 1 from public.profiles p
       where p.id = public._uuid_or_null(
               (storage.foldername(name))[2]))
    and not public._block_between_me(
          public._uuid_or_null((storage.foldername(name))[2]))
    and not public._is_banned_me());
drop policy if exists tirada_chat_media_update
  on storage.objects;
create policy tirada_chat_media_update on storage.objects
  for update to authenticated
  using (bucket_id = 'chat-media'
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me())
  with check (bucket_id = 'chat-media'
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me());

drop policy if exists tirada_place_private_insert
  on storage.objects;
create policy tirada_place_private_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'place-photos-private'
    and (storage.foldername(name))[1] = auth.uid()::text
    and not public._is_banned_me());
drop policy if exists tirada_place_private_update
  on storage.objects;
create policy tirada_place_private_update on storage.objects
  for update to authenticated
  using (bucket_id = 'place-photos-private'
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me())
  with check (bucket_id = 'place-photos-private'
         and (storage.foldername(name))[1] = auth.uid()::text
         and not public._is_banned_me());

-- Invite RPCs: banned callers get nothing; resolve honours
-- blocks in both directions (returns null, like a bad code).
create or replace function public.my_invite_code()
returns text language plpgsql security definer
set search_path = public, extensions as $$
declare
  v_uid  uuid := auth.uid();
  v_code text;
  v_exp  timestamptz;
  v_rev  timestamptz;
begin
  if v_uid is null then return null; end if;
  if public._is_banned_me() then
    raise exception 'account banned';
  end if;
  perform pg_advisory_xact_lock(
    hashtext('tirada_invite'), hashtext(v_uid::text));
  select code, expires_at, revoked_at
    into v_code, v_exp, v_rev
    from public.invite_codes where user_id = v_uid;
  if v_code is not null
     and length(v_code) >= 16
     and v_rev is null
     and (v_exp is null or v_exp > now()) then
    return v_code;
  end if;
  loop
    v_code := upper(encode(gen_random_bytes(10), 'hex'));
    begin
      insert into public.invite_codes
        (code, user_id, expires_at, revoked_at, used_count)
      values (v_code, v_uid, now() + interval '90 days',
              null, 0)
      on conflict (user_id) do update
        set code = excluded.code,
            created_at = now(),
            expires_at = excluded.expires_at,
            revoked_at = null,
            used_count = 0,
            last_used_at = null;
      return v_code;
    exception when unique_violation then
      null;
    end;
  end loop;
end $$;
revoke all on function public.my_invite_code() from public, anon;
grant execute on function public.my_invite_code()
  to authenticated;

create or replace function public.revoke_my_invite_code()
returns void language plpgsql security definer
set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  if public._is_banned_me() then
    raise exception 'account banned';
  end if;
  update public.invite_codes set revoked_at = now()
   where user_id = auth.uid() and revoked_at is null;
end $$;
revoke all on function public.revoke_my_invite_code()
  from public, anon;
grant execute on function public.revoke_my_invite_code()
  to authenticated;

create or replace function public.resolve_invite_code(p_code text)
returns uuid language plpgsql security definer
set search_path = public as $$
declare
  v_uid   uuid := auth.uid();
  v_owner uuid;
  v_tries int;
begin
  if v_uid is null then return null; end if;
  if public._is_banned_me() then
    raise exception 'account banned';
  end if;
  perform pg_advisory_xact_lock(
    hashtext('tirada_invite_resolve'), hashtext(v_uid::text));
  insert into public.invite_resolve_attempts (user_id)
  values (v_uid);
  select count(*) into v_tries
    from public.invite_resolve_attempts
   where user_id = v_uid
     and attempted_at > now() - interval '1 hour';
  if v_tries > 20 then
    raise exception 'rate limit: too many invite resolves';
  end if;
  select user_id into v_owner
    from public.invite_codes
   where code = upper(btrim(coalesce(p_code, '')))
     and revoked_at is null
     and (expires_at is null or expires_at > now());
  if v_owner is null or v_owner = v_uid
     or public._block_between_me(v_owner) then
    return null;
  end if;
  update public.invite_codes
     set used_count = used_count + 1, last_used_at = now()
   where user_id = v_owner;
  update public.invite_resolve_attempts set success = true
   where id = (select max(id) from public.invite_resolve_attempts
                where user_id = v_uid);
  return v_owner;
end $$;
revoke all on function public.resolve_invite_code(text)
  from public, anon;
grant execute on function public.resolve_invite_code(text)
  to authenticated;

-- ------------------------------------------------------------
-- 6. Word-filter: media prefixes must be validated own-storage
--    references; system markers are admin/service only.
-- ------------------------------------------------------------
create or replace function public._admin_log(
  p_action text, p_target_id text, p_target_kind text,
  p_reason text, p_details jsonb default '{}'::jsonb)
returns void language sql security definer
set search_path = public as $$
  insert into public.admin_log
    (admin_id, action, target_id, target_kind, reason, details)
  values (auth.uid(), p_action, p_target_id, p_target_kind,
          p_reason, coalesce(p_details, '{}'::jsonb));
$$;
revoke all on function public._admin_log(text,text,text,text,jsonb)
  from public, anon, authenticated;

-- True only for a media reference the client legitimately
-- sends: img:/voc: to THIS project's public buckets under the
-- sender's own folder, img:cm:/voc:..:cm: private chat-media
-- path under the sender, stk:pack:<n> or own stickers object.
-- Anything else with a media prefix is rejected by the guard
-- (no arbitrary-URL / tracking-pixel smuggling past the
-- word filter).
create or replace function public._media_ref_ok(
  p_text text, p_sender uuid)
returns boolean language sql immutable as $$
  select case
    when p_sender is null then false
    when p_text ~ ('^img:https://qrlyuvnfkrufnnladclf\.supabase\.co'
      || '/storage/v1/object/public/(stickers|avatars|place-photos)/'
      || p_sender::text || '/[A-Za-z0-9._/-]+(\?[A-Za-z0-9=&._-]+)?$')
      then true
    when p_text ~ ('^img:cm:' || p_sender::text
      || '/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$') then true
    when p_text ~ ('^voc:[0-9]{1,4}:https://qrlyuvnfkrufnnladclf'
      || '\.supabase\.co/storage/v1/object/public/stickers/'
      || p_sender::text || '/[A-Za-z0-9._/-]+(\?[A-Za-z0-9=&._-]+)?$')
      then true
    when p_text ~ ('^voc:[0-9]{1,4}:cm:' || p_sender::text
      || '/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$') then true
    when p_text ~ '^stk:pack:[0-9]{1,6}$' then true
    when p_text ~ ('^stk:https://qrlyuvnfkrufnnladclf\.supabase\.co'
      || '/storage/v1/object/public/stickers/'
      || p_sender::text || '/[A-Za-z0-9._/-]+(\?[A-Za-z0-9=&._-]+)?$')
      then true
    else false end;
$$;
revoke all on function public._media_ref_ok(text, uuid)
  from public, anon, authenticated;

create or replace function public._is_service_or_admin()
returns boolean language sql security definer stable
set search_path = public as $$
  select public._is_admin()
      or (auth.uid() is null
          and current_user in ('postgres', 'service_role',
                               'supabase_admin'));
$$;
revoke all on function public._is_service_or_admin()
  from public, anon, authenticated;

-- chat_messages + place_reviews guard (both have .text;
-- sender column differs, read it via to_jsonb).
create or replace function public.word_filter_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  j jsonb := to_jsonb(new);
  sender uuid := coalesce((j->>'from_id')::uuid,
                          (j->>'user_id')::uuid);
begin
  if tg_op = 'UPDATE'
     and new.text is not distinct from old.text then
    return new;
  end if;
  -- System rows are admin/service only, never a user kind.
  if coalesce(j->>'kind', '') = 'system'
     and not public._is_service_or_admin() then
    raise exception 'system messages are admin only';
  end if;
  if coalesce(new.text, '') ~ '^(img|voc|stk):' then
    if public._media_ref_ok(new.text, sender)
       or public._is_service_or_admin() then
      return new;
    end if;
    raise exception 'invalid media reference';
  end if;
  if coalesce(new.text, '') like 'report:%'
     and not public._is_service_or_admin() then
    raise exception 'report marker is not a chat message';
  end if;
  if public._word_blocked(new.text) then
    raise exception 'word moderation';
  end if;
  return new;
end $$;
revoke all on function public.word_filter_guard()
  from public, anon, authenticated;

create or replace function public.word_filter_guard_pings()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  if tg_op = 'UPDATE'
     and new.place_name is not distinct from old.place_name
     and new.sticker is not distinct from old.sticker
     and new.kind is not distinct from old.kind then
    return new;
  end if;
  -- Fake system pings were open to anyone: admin/service only.
  if (coalesce(new.kind, '') = 'system'
      or coalesce(new.sticker, '') = 'k:system'
      or coalesce(new.sticker, '') like 'k:system|%')
     and not public._is_service_or_admin() then
    raise exception 'system pings are admin only';
  end if;
  if coalesce(new.place_name, '') ~ '^(img|voc|stk):' then
    if public._media_ref_ok(new.place_name, new.from_id)
       or public._is_service_or_admin() then
      return new;
    end if;
    raise exception 'invalid media reference';
  end if;
  -- report:<kind>:<ref>:<reason> is the client's self-ping
  -- fallback only; never deliverable to another user.
  if coalesce(new.place_name, '') like 'report:%' then
    if new.to_id = new.from_id
       or public._is_service_or_admin() then
      return new;
    end if;
    raise exception 'report marker is self only';
  end if;
  if public._word_blocked(new.place_name) then
    raise exception 'word moderation';
  end if;
  return new;
end $$;
revoke all on function public.word_filter_guard_pings()
  from public, anon, authenticated;

drop trigger if exists chat_messages_words on public.chat_messages;
create trigger chat_messages_words before insert or update
  on public.chat_messages
  for each row execute function public.word_filter_guard();
drop trigger if exists pings_words on public.pings;
create trigger pings_words before insert or update
  on public.pings
  for each row execute function public.word_filter_guard_pings();
drop trigger if exists place_reviews_words on public.place_reviews;
create trigger place_reviews_words before insert or update
  on public.place_reviews
  for each row execute function public.word_filter_guard();

-- ------------------------------------------------------------
-- 7. Chat block check + kind allowlist; pings insert policy
--    re-asserted (own sender, no block either way).
-- ------------------------------------------------------------
-- General chat has no recipient, so there is nobody to
-- block-check against; if a live to_id column exists (DM in
-- chat_messages), a block in either direction rejects.
create or replace function public.chat_block_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  j jsonb := to_jsonb(new);
  v_to uuid := public._uuid_or_null(j->>'to_id');
begin
  if coalesce(new.kind, 'chat') not in
       ('chat', 'react', 'system') then
    raise exception 'chat kind not allowed';
  end if;
  if v_to is not null and v_to <> new.from_id
     and exists (
       select 1 from public.blocks b
        where (b.blocker_id = new.from_id and b.blocked_id = v_to)
           or (b.blocker_id = v_to and b.blocked_id = new.from_id))
     and not public._is_service_or_admin() then
    raise exception 'blocked';
  end if;
  return new;
end $$;
revoke all on function public.chat_block_guard()
  from public, anon, authenticated;
drop trigger if exists chat_messages_block on public.chat_messages;
create trigger chat_messages_block before insert
  on public.chat_messages
  for each row execute function public.chat_block_guard();

alter table public.chat_messages enable row level security;
drop policy if exists chat_messages_insert_own
  on public.chat_messages;
create policy chat_messages_insert_own on public.chat_messages
  for insert to authenticated with check (
    from_id = auth.uid()
    and coalesce(kind, 'chat') in ('chat', 'react'));

alter table public.pings enable row level security;
drop policy if exists pings_insert_own on public.pings;
create policy pings_insert_own on public.pings
  for insert to authenticated with check (
    from_id = auth.uid()
    and not public._block_between_me(to_id));

-- ------------------------------------------------------------
-- 8. Rate limits with advisory locks; feedback anon caps;
--    chat-kind pings share the chat limit.
-- ------------------------------------------------------------
create or replace function public.chat_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  perform pg_advisory_xact_lock(
    hashtext('tirada_chat_rate'), hashtext(new.from_id::text));
  if (select count(*) from public.chat_messages
       where from_id = new.from_id
         and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'rate limit: max 20 messages/minute';
  end if;
  return new;
end $$;
revoke all on function public.chat_rate_limit()
  from public, anon, authenticated;
drop trigger if exists chat_messages_rate on public.chat_messages;
create trigger chat_messages_rate before insert
  on public.chat_messages
  for each row execute function public.chat_rate_limit();

create or replace function public.pings_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  v_chat boolean :=
    coalesce(new.kind, '') in ('chat', 'react')
    or coalesce(new.sticker, '') like 'k:chat%'
    or coalesce(new.sticker, '') like 'k:react%';
begin
  perform pg_advisory_xact_lock(
    hashtext('tirada_pings_rate'), hashtext(new.from_id::text));
  if v_chat then
    -- General-chat rows in pings no longer bypass the chat
    -- limit (dual-write counts once here, once in
    -- chat_messages; 20/minute each is the client norm).
    if (select count(*) from public.pings
         where from_id = new.from_id
           and (kind in ('chat', 'react')
                or sticker like 'k:chat%'
                or sticker like 'k:react%')
           and created_at > now() - interval '1 minute') >= 20 then
      raise exception 'rate limit: max 20 chat messages/minute';
    end if;
  end if;
  if (select count(*) from public.pings
       where from_id = new.from_id
         and created_at > now() - interval '1 minute') >= 60 then
    raise exception 'rate limit: max 60 pings/minute';
  end if;
  return new;
end $$;
revoke all on function public.pings_rate_limit()
  from public, anon, authenticated;
drop trigger if exists pings_rate on public.pings;
create trigger pings_rate before insert on public.pings
  for each row execute function public.pings_rate_limit();

create or replace function public.reports_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  perform pg_advisory_xact_lock(
    hashtext('tirada_reports_rate'),
    hashtext(new.reporter_id::text));
  if (select count(*) from public.reports
       where reporter_id = new.reporter_id
         and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'rate limit: max 20 reports/hour';
  end if;
  return new;
end $$;
revoke all on function public.reports_rate_limit()
  from public, anon, authenticated;
drop trigger if exists reports_rate on public.reports;
create trigger reports_rate before insert on public.reports
  for each row execute function public.reports_rate_limit();

-- Feedback: authenticated 10/hour as before. Anon has no
-- identity and the DB sees no client IP, so anon is capped
-- globally (30/hour) and per identical text (3/hour) under
-- one advisory lock — a flood cannot fill the inbox, and
-- legitimate guest feedback still lands.
create or replace function public.feedback_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  perform pg_advisory_xact_lock(
    hashtext('tirada_feedback_rate'),
    hashtext(coalesce(new.user_id::text, 'anon')));
  if new.user_id is not null then
    if (select count(*) from public.feedback
         where user_id = new.user_id
           and created_at > now() - interval '1 hour') >= 10 then
      raise exception 'rate limit: max 10 feedback/hour';
    end if;
  else
    if (select count(*) from public.feedback
         where user_id is null
           and created_at > now() - interval '1 hour') >= 30 then
      raise exception 'rate limit: anon feedback full, try later';
    end if;
    if (select count(*) from public.feedback
         where user_id is null
           and lower(btrim(text)) = lower(btrim(new.text))
           and created_at > now() - interval '1 hour') >= 3 then
      raise exception 'rate limit: duplicate anon feedback';
    end if;
  end if;
  return new;
end $$;
revoke all on function public.feedback_rate_limit()
  from public, anon, authenticated;
drop trigger if exists feedback_rate on public.feedback;
create trigger feedback_rate before insert on public.feedback
  for each row execute function public.feedback_rate_limit();

-- ------------------------------------------------------------
-- 9. save_stats_capped anti-farm (2.0.49 body, streak fixed)
--    streak: +1 per UTC day max, tracked in stats_streak_day;
--    a reset may still decrease any time. bestStreak: only
--    follows an actual streak increase, +1/day max, never
--    above the streak that earned it (legacy best is kept).
--    Both increases are charged to the daily gain budget.
-- ------------------------------------------------------------
create or replace function public._stats_int(p_stats jsonb,
                                             p_key text)
returns int language sql immutable as $$
  select case
    when p_stats->>p_key ~ '^-?[0-9]{1,9}$'
      then (p_stats->>p_key)::int
    when p_stats->>p_key ~ '^-?[0-9]{1,9}\.[0-9]+$'
      then trunc((p_stats->>p_key)::numeric)::int
    when p_stats->>p_key ~ '^[0-9]{10,}$' then 1000000000
    when p_stats->>p_key ~ '^-[0-9]{10,}$' then -1000000000
    else 0 end;
$$;
revoke all on function public._stats_int(jsonb, text)
  from public, anon, authenticated;

drop function if exists public.save_stats_capped(jsonb);
create function public.save_stats_capped(p_stats jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  old jsonb; result jsonb := '{}'::jsonb;
  old_result jsonb := '{}'::jsonb;
  k text; oldv int; newv int; v int; gain int := 0;
  day_gain int; today date := (now() at time zone 'utc')::date;
  daily_cap constant int := 2000;
  weights constant jsonb := '{"nights":30,"routes":40,"photos":25,
    "tasks":20,"questSteps":15,"quests":100,"votes":5,
    "aiXp":1}'::jsonb;
  streak_v int; streak_old int; streak_want int;
  streak_day date; streak_grew boolean := false;
  best_v int; best_old int;
  places_old jsonb; places_new jsonb;
  deal_old text; deal_new text;
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  if public._is_banned_me() then
    raise exception 'account banned';
  end if;
  if p_stats is null or jsonb_typeof(p_stats) <> 'object' then
    return jsonb_build_object('saved', false,
                              'limit_reached', false);
  end if;
  perform pg_advisory_xact_lock(
    hashtext('tirada_stats'), hashtext(auth.uid()::text));
  select stats, case when stats_day = today
                     then stats_day_gain else 0 end,
         stats_streak_day
    into old, day_gain, streak_day
    from public.profiles where id = auth.uid()
    for update;
  if not found then
    return jsonb_build_object('saved', false,
                              'limit_reached', false,
                              'error', 'profile_not_found');
  end if;
  old := coalesce(old, '{}'::jsonb);
  day_gain := coalesce(day_gain, 0);
  foreach k in array array['nights','routes','photos','tasks',
      'questSteps','quests','votes','aiXp']
  loop
    oldv := greatest(0, public._stats_int(old, k));
    newv := greatest(0, public._stats_int(p_stats, k));
    v := least(greatest(newv, oldv),
               oldv + case when k = 'aiXp' then 500 else 50 end,
               1000000000);
    result := jsonb_set(result, array[k], to_jsonb(v));
    old_result := jsonb_set(old_result, array[k], to_jsonb(oldv));
    gain := gain + (v - oldv) * coalesce((weights->>k)::int, 0);
  end loop;
  -- streak anti-farm: decrease/reset free; increase at most
  -- +1, and only once per UTC day (stats_streak_day). Looping
  -- this RPC can no longer mint streak/bestStreak.
  streak_old := least(greatest(public._stats_int(old,'streak'),0),
                      3650);
  streak_want := least(
    greatest(public._stats_int(p_stats,'streak'),0), 3650);
  if streak_want <= streak_old then
    streak_v := streak_want;
  elsif streak_day is distinct from today then
    streak_v := streak_old + 1;
    streak_grew := true;
  else
    streak_v := streak_old;
  end if;
  gain := gain + greatest(0, streak_v - streak_old) * 10;
  best_old := least(greatest(public._stats_int(old,'bestStreak'),0),
                    3650);
  if streak_grew and streak_v > best_old then
    best_v := least(best_old + 1, streak_v, 3650);
    gain := gain + 10;
  else
    best_v := best_old;
  end if;
  result := jsonb_set(result, array['streak'], to_jsonb(streak_v));
  result := jsonb_set(result, array['bestStreak'],
                      to_jsonb(best_v));
  old_result := jsonb_set(old_result, array['streak'],
                          to_jsonb(streak_old));
  old_result := jsonb_set(old_result, array['bestStreak'],
                          to_jsonb(best_old));
  select coalesce(jsonb_agg(to_jsonb(x) order by x), '[]'::jsonb)
    into places_old
    from (select distinct left(e.elem #>> '{}', 128) as x
          from jsonb_array_elements(
            case when jsonb_typeof(old->'places') = 'array'
                 then old->'places' else '[]'::jsonb end) e(elem)
          where jsonb_typeof(e.elem) = 'string'
            and btrim(e.elem #>> '{}') <> ''
          limit 5000) s;
  if jsonb_typeof(p_stats->'places') = 'array' then
    select coalesce(jsonb_agg(to_jsonb(x) order by x), '[]'::jsonb)
      into places_new
      from (select distinct left(e.elem #>> '{}', 128) as x
            from jsonb_array_elements(p_stats->'places') e(elem)
            where jsonb_typeof(e.elem) = 'string'
              and btrim(e.elem #>> '{}') <> ''
            limit 5000) s;
    if jsonb_array_length(places_new)
       > jsonb_array_length(places_old) + 50 then
      places_new := places_old;
    end if;
  else
    places_new := places_old;
  end if;
  result := jsonb_set(result, array['places'], places_new);
  old_result := jsonb_set(old_result, array['places'], places_old);
  deal_old := case when old->>'lastDealDay'
      ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
      then old->>'lastDealDay' else '' end;
  deal_new := case when p_stats->>'lastDealDay'
        ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
        and p_stats->>'lastDealDay' <= (today + 1)::text
      then p_stats->>'lastDealDay' else deal_old end;
  result := jsonb_set(result, array['lastDealDay'],
                      to_jsonb(deal_new));
  old_result := jsonb_set(old_result, array['lastDealDay'],
                          to_jsonb(deal_old));
  if day_gain + gain > daily_cap then
    -- Budget exhausted: counters keep old values; a streak
    -- RESET / deal day still lands, an increase does not
    -- (and does not consume today's +1 slot).
    update public.profiles
       set stats = old_result
             || jsonb_build_object(
                  'streak', least(streak_v, streak_old),
                  'lastDealDay', deal_new),
           stats_updated_at = now(), stats_day = today,
           stats_day_gain = day_gain
     where id = auth.uid();
    return jsonb_build_object('saved', false,
                              'limit_reached', true,
                              'gain', gain,
                              'day_gain', day_gain);
  end if;
  update public.profiles
     set stats = result, stats_updated_at = now(),
         stats_day = today, stats_day_gain = day_gain + gain,
         stats_streak_day = case when streak_grew then today
                                 else stats_streak_day end
   where id = auth.uid();
  return jsonb_build_object('saved', true,
                            'limit_reached', false,
                            'gain', gain,
                            'day_gain', day_gain + gain);
end $$;
revoke all on function public.save_stats_capped(jsonb)
  from public, anon;
grant execute on function public.save_stats_capped(jsonb)
  to authenticated;

-- ------------------------------------------------------------
-- 10. Admin limits: push queue, emergency location, user card
-- ------------------------------------------------------------
create or replace function public.admin_queue_push(
  p_title text, p_body text, p_city text default null)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  qid bigint;
  v_city text := nullif(btrim(coalesce(p_city, '')), '');
  v_hour int; v_day int; v_broadcast_day int; v_dup int;
begin
  perform public.assert_admin();
  if length(btrim(coalesce(p_title,''))) < 1
     or length(btrim(coalesce(p_body,''))) < 1 then
    raise exception 'title and body required';
  end if;
  if v_city is not null and length(v_city) > 64 then
    raise exception 'city too long';
  end if;
  perform pg_advisory_xact_lock(
    hashtext('tirada_admin_push'), hashtext(auth.uid()::text));
  select count(*) filter
           (where created_at > now() - interval '1 hour'),
         count(*) filter
           (where created_at > now() - interval '1 day'),
         count(*) filter
           (where city is null
              and created_at > now() - interval '1 day'),
         count(*) filter
           (where title = left(p_title,120)
              and body = left(p_body,500)
              and city is not distinct from v_city
              and created_at > now() - interval '1 hour')
    into v_hour, v_day, v_broadcast_day, v_dup
    from public.admin_push_queue
   where created_by = auth.uid();
  if v_dup > 0 then
    raise exception 'duplicate push within 1 hour';
  end if;
  if v_hour >= 5 then
    raise exception 'rate limit: max 5 pushes/hour';
  end if;
  if v_day >= 20 then
    raise exception 'rate limit: max 20 pushes/day';
  end if;
  if v_city is null and v_broadcast_day >= 2 then
    raise exception 'rate limit: max 2 broadcast pushes/day';
  end if;
  insert into public.admin_push_queue
    (title, body, city, created_by)
  values (left(p_title,120), left(p_body,500), v_city, auth.uid())
  returning id into qid;
  perform public._admin_log('queue_push', qid::text, 'push', null,
    jsonb_build_object('city', v_city, 'title', p_title));
  return jsonb_build_object('ok', true, 'id', qid,
                            'status', 'queued');
end $$;
revoke all on function public.admin_queue_push(text, text, text)
  from public, anon;
grant execute on function public.admin_queue_push(text, text, text)
  to authenticated;

-- Emergency location: reason + always logged (as before),
-- now capped at 30 lookups/day per admin.
create or replace function public.admin_emergency_location(
  p_user uuid, p_reason text)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare r jsonb; v_day int;
begin
  perform public.assert_admin();
  if length(btrim(coalesce(p_reason,''))) < 3 then
    raise exception 'reason required';
  end if;
  perform pg_advisory_xact_lock(
    hashtext('tirada_admin_emergency'),
    hashtext(auth.uid()::text));
  select count(*) into v_day from public.admin_log
   where admin_id = auth.uid()
     and action = 'emergency_location'
     and created_at > now() - interval '1 day';
  if v_day >= 30 then
    raise exception 'rate limit: max 30 emergency lookups/day';
  end if;
  perform public._admin_log('emergency_location', p_user::text,
                            'user', p_reason, '{}'::jsonb);
  select jsonb_build_object('found', true, 'user_id', pl.user_id,
           'lat', pl.lat, 'lng', pl.lng,
           'updated_at', pl.updated_at, 'city', p.city,
           'mode', p.mode, 'name', p.name)
    into r
    from public.profile_locations pl
    join public.profiles p on p.id = pl.user_id
   where pl.user_id = p_user;
  return coalesce(r, jsonb_build_object('found', false,
                                        'user_id', p_user));
end $$;
revoke all on function public.admin_emergency_location(uuid, text)
  from public, anon;
grant execute on function public.admin_emergency_location(uuid, text)
  to authenticated;

-- Admin user card: explicit columns (was to_jsonb(p) + email).
create or replace function public.admin_user_card(p_user uuid)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare r jsonb; s jsonb; xp int;
begin
  perform public.assert_admin();
  select jsonb_build_object(
           'id', p.id, 'name', p.name, 'avatar', p.avatar,
           'avatar_url', p.avatar_url, 'mode', p.mode,
           'city', p.city, 'online', p.online,
           'last_seen', p.last_seen, 'favorites', p.favorites,
           'stats', p.stats, 'is_admin', p.is_admin,
           'accepted_terms_at', p.accepted_terms_at,
           'age16_confirmed', p.age16_confirmed,
           'consent_version', p.consent_version,
           'banned_until', p.banned_until,
           'ban_reason', p.ban_reason,
           'app_version', p.app_version,
           'created_at', p.created_at,
           'email', u.email, 'registered_at', u.created_at)
    into r
    from public.profiles p join auth.users u on u.id = p.id
   where p.id = p_user;
  if r is null then raise exception 'user not found'; end if;
  s := coalesce(r->'stats', '{}'::jsonb);
  xp := public._stats_int(s,'tasks') * 20
      + public._stats_int(s,'questSteps') * 15
      + public._stats_int(s,'quests') * 100
      + public._stats_int(s,'routes') * 40
      + public._stats_int(s,'nights') * 30
      + public._stats_int(s,'photos') * 25
      + public._stats_int(s,'votes') * 5
      + public._stats_int(s,'aiXp')
      + least(greatest(public._stats_int(s,'bestStreak'),
                       public._stats_int(s,'streak'), 0), 30)
        * least(greatest(public._stats_int(s,'bestStreak'),
                         public._stats_int(s,'streak'), 0), 30)
        * 2;
  return r || jsonb_build_object(
    'xp', xp,
    'reports_on_me', (select count(*) from public.reports
                      where target_id = p_user),
    'reports_by_me', (select count(*) from public.reports
                      where reporter_id = p_user),
    'blocks_on_me', (select count(*) from public.blocks
                     where blocked_id = p_user),
    'blocks_by_me', (select count(*) from public.blocks
                     where blocker_id = p_user),
    'messages_count', (select count(*) from public.chat_messages
                       where from_id = p_user),
    'followers', (select count(*) from public.follows
                  where to_id = p_user and active),
    'following', (select count(*) from public.follows
                  where from_id = p_user and active));
end $$;
revoke all on function public.admin_user_card(uuid)
  from public, anon;
grant execute on function public.admin_user_card(uuid)
  to authenticated;

-- ------------------------------------------------------------
-- 11. Place content: photo url validation, friends visibility,
--     reactions counts-only, ghost reviews masked
-- ------------------------------------------------------------
create or replace function public.place_photo_url_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  if public._is_service_or_admin() then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and new.url is not distinct from old.url
     and new.visibility is not distinct from old.visibility then
    return new;
  end if;
  if new.visibility = 'friends' then
    if coalesce(new.url, '') !~
       ('^pp:' || new.user_id::text
        || '/[A-Za-z0-9._/-]+$') then
      raise exception
        'friends photo url must be pp:<own private path>';
    end if;
  elsif new.visibility = 'public' then
    if coalesce(new.url, '') !~
       ('^https://qrlyuvnfkrufnnladclf\.supabase\.co'
        || '/storage/v1/object/public/place-photos/'
        || new.user_id::text
        || '/[A-Za-z0-9._/-]+(\?[A-Za-z0-9=&._-]+)?$') then
      raise exception
        'public photo url must be own place-photos object';
    end if;
  else
    raise exception 'visibility not allowed';
  end if;
  return new;
end $$;
revoke all on function public.place_photo_url_guard()
  from public, anon, authenticated;
drop trigger if exists place_photos_url_guard
  on public.place_photos;
create trigger place_photos_url_guard
  before insert or update on public.place_photos
  for each row execute function public.place_photo_url_guard();

-- friends rows: owner/admin/mutual followers only (matches
-- the place-photos-private bucket policy; before, every
-- signed-in user saw the row and only the file was private).
alter table public.place_photos enable row level security;
drop policy if exists place_photos_select on public.place_photos;
create policy place_photos_select on public.place_photos
  for select to anon, authenticated using (
    user_id = auth.uid()
    or public._is_admin()
    or (not coalesce(hidden, false)
        and (visibility = 'public'
             or (visibility = 'friends'
                 and auth.uid() is not null
                 and exists (
                   select 1 from public.follows f
                    where f.from_id = auth.uid()
                      and f.to_id = place_photos.user_id
                      and f.active)
                 and exists (
                   select 1 from public.follows f
                    where f.from_id = place_photos.user_id
                      and f.to_id = auth.uid()
                      and f.active)))));

-- Reactions: nobody lists who reacted. Direct select is
-- own-rows only (needed for DELETE ... WHERE), anon gets
-- nothing, counts + "mine" come from the RPC.
alter table public.photo_reactions enable row level security;
drop policy if exists photo_reactions_select
  on public.photo_reactions;
drop policy if exists photo_reactions_insert_own
  on public.photo_reactions;
drop policy if exists photo_reactions_delete_own
  on public.photo_reactions;
revoke all on public.photo_reactions
  from public, anon, authenticated;
grant select (photo_id, user_id)
  on public.photo_reactions to authenticated;
grant insert (photo_id, user_id)
  on public.photo_reactions to authenticated;
grant delete on public.photo_reactions to authenticated;
create policy photo_reactions_select_own on public.photo_reactions
  for select to authenticated using (user_id = auth.uid());
create policy photo_reactions_insert_own on public.photo_reactions
  for insert to authenticated with check (user_id = auth.uid());
create policy photo_reactions_delete_own on public.photo_reactions
  for delete to authenticated using (user_id = auth.uid());

create or replace function public.photo_reaction_counts(
  p_photo_ids text[])
returns table (photo_id text, cnt bigint, mine boolean)
language sql security definer stable
set search_path = public as $$
  select r.photo_id, count(*)::bigint,
         bool_or(r.user_id = auth.uid())
    from public.photo_reactions r
   where r.photo_id = any (
           (select array_agg(x) from (
              select distinct unnest(
                coalesce(p_photo_ids, '{}'::text[])) as x
              limit 500) s))
   group by r.photo_id;
$$;
revoke all on function public.photo_reaction_counts(text[])
  from public, anon;
grant execute on function public.photo_reaction_counts(text[])
  to authenticated;

-- Reviews: ghost author id masked in the public view;
-- direct table select is own/admin only, anon uses the view.
alter table public.place_reviews enable row level security;
drop policy if exists place_reviews_select on public.place_reviews;
drop policy if exists place_reviews_insert_own
  on public.place_reviews;
drop policy if exists place_reviews_delete_own
  on public.place_reviews;
revoke all on public.place_reviews
  from public, anon, authenticated;
grant select on public.place_reviews to authenticated;
grant insert (place_id, user_id, ghost, rating, text)
  on public.place_reviews to authenticated;
grant delete on public.place_reviews to authenticated;
create policy place_reviews_select_own_or_admin
  on public.place_reviews
  for select to authenticated
  using (user_id = auth.uid() or public._is_admin());
create policy place_reviews_insert_own on public.place_reviews
  for insert to authenticated with check (
    user_id = auth.uid()
    and (rating is null or rating between 1 and 5)
    and char_length(coalesce(text, '')) <= 2000);
create policy place_reviews_delete_own on public.place_reviews
  for delete to authenticated
  using (user_id = auth.uid() or public._is_admin());

drop view if exists public.place_reviews_public;
create view public.place_reviews_public as
  select
    r.id,
    r.place_id,
    case when coalesce(r.ghost, false)
              and r.user_id is distinct from auth.uid()
              and not public._is_admin()
         then null else r.user_id end as user_id,
    r.ghost,
    r.rating,
    r.text,
    r.created_at
  from public.place_reviews r
  where not coalesce(r.hidden, false)
     or r.user_id = auth.uid()
     or public._is_admin();
revoke all on public.place_reviews_public from public;
grant select on public.place_reviews_public
  to anon, authenticated;

-- ------------------------------------------------------------
-- 12. Retention deadlines + pg_cron (if already enabled)
--     chat 365d, pings 180d, handled reports 365d (new kept),
--     feedback 365d, admin_log 730d, inactive announcements
--     365d, expired/revoked invites 90d past expiry, drops
--     90d; previous deadlines kept. Storage files are NOT
--     deleted here (Storage API only, as before).
-- ------------------------------------------------------------
create or replace function public.cleanup_old_data()
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  n int;
  out jsonb := '{}'::jsonb;
begin
  perform set_config('tirada.allow_delete', '1', true);
  begin
    delete from public.profile_locations
     where updated_at < now() - interval '7 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('profile_locations', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.chat_messages
     where created_at < now() - interval '365 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('chat_messages', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.pings
     where created_at < now() - interval '180 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('pings', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.reports
     where status <> 'new'
       and coalesce(handled_at, created_at)
           < now() - interval '365 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('reports_handled', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.feedback
     where created_at < now() - interval '365 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('feedback', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.admin_log
     where created_at < now() - interval '730 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('admin_log', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.announcements
     where not coalesce(active, false)
       and created_at < now() - interval '365 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('announcements', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.invite_codes
     where (expires_at is not null
              and expires_at < now() - interval '90 days')
        or (revoked_at is not null
              and revoked_at < now() - interval '90 days');
    get diagnostics n = row_count;
    out := out || jsonb_build_object('invite_codes', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.daily_drops
     where day < (now() at time zone 'utc')::date - 90;
    get diagnostics n = row_count;
    out := out || jsonb_build_object('daily_drops', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.push_log
     where sent_at < now() - interval '90 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('push_log', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.device_tokens
     where updated_at < now() - interval '180 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('device_tokens', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.invite_resolve_attempts
     where attempted_at < now() - interval '30 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('invite_resolve_attempts', n);
  exception when undefined_table or undefined_column then null;
  end;
  begin
    delete from public.admin_push_queue
     where status in ('sent', 'error')
       and created_at < now() - interval '90 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('admin_push_queue', n);
  exception when undefined_table or undefined_column then null;
  end;
  return out;
end $$;
revoke all on function public.cleanup_old_data()
  from public, anon, authenticated;

-- Schedule daily retention only if pg_cron is ALREADY
-- enabled (owner enables it in Dashboard > Extensions;
-- this file does not create extensions beyond 2.0.49).
do $$
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    begin
      perform cron.schedule(
        'tirada-cleanup-old-data', '23 4 * * *',
        'select public.cleanup_old_data()');
      raise notice 'pg_cron: tirada-cleanup-old-data scheduled '
        'daily 04:23 UTC';
    exception when others then
      raise notice 'pg_cron present but schedule failed (%); '
        'schedule cleanup_old_data() manually', sqlerrm;
    end;
  else
    raise notice 'pg_cron not enabled: cleanup_old_data() has '
      'retention deadlines but no schedule. Enable pg_cron '
      'and re-run this file, or run it manually.';
  end if;
end $$;

-- ------------------------------------------------------------
-- 12b. Legacy prod tables (prod audit 2026-12-20): migrations
-- 49-51 were NOT on prod; old tables friendships/events/votes/
-- push_subscriptions exist there. Tighten if present.
-- ------------------------------------------------------------
do $$
declare t text; pol record;
begin
  foreach t in array array['friendships','events','votes','push_subscriptions','user_stickers'] loop
    if to_regclass('public.'||t) is not null then
      execute format('alter table public.%I enable row level security', t);
      for pol in select policyname from pg_policies where schemaname='public' and tablename=t loop
        execute format('drop policy if exists %I on public.%I', pol.policyname, t);
      end loop;
      execute format('revoke all on public.%I from public, anon', t);
    end if;
  end loop;
  -- friendships: own rows only, addressee may only accept (status)
  if to_regclass('public.friendships') is not null then
    execute 'grant select, insert, update, delete on public.friendships to authenticated';
    execute $p$create policy friendships_own on public.friendships
      for all to authenticated
      using (requester_id = auth.uid() or addressee_id = auth.uid())
      with check (requester_id = auth.uid() or addressee_id = auth.uid())$p$;
  end if;
  if to_regclass('public.events') is not null then
    execute 'grant select on public.events to authenticated';
    execute $p$create policy events_read_auth on public.events
      for select to authenticated using (true)$p$;
  end if;
  if to_regclass('public.votes') is not null then
    execute 'grant select, insert, delete on public.votes to authenticated';
    execute $p$create policy votes_own on public.votes
      for all to authenticated using (user_id = auth.uid())
      with check (user_id = auth.uid())$p$;
  end if;
  if to_regclass('public.push_subscriptions') is not null then
    execute 'grant select, insert, update, delete on public.push_subscriptions to authenticated';
    execute $p$create policy push_subs_own on public.push_subscriptions
      for all to authenticated using (user_id = auth.uid())
      with check (user_id = auth.uid())$p$;
  end if;
  if to_regclass('public.user_stickers') is not null then
    execute 'grant select, insert, delete on public.user_stickers to authenticated';
    execute $p$create policy user_stickers_own on public.user_stickers
      for all to authenticated using (user_id = auth.uid())
      with check (user_id = auth.uid())$p$;
  end if;
exception when undefined_column then
  raise notice 'legacy table shape differs; check friendships/votes columns manually';
end $$;

-- profiles exact location: never readable/writable via API
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema='public' and table_name='profiles'
               and column_name in ('lat','lng')) then
    execute 'revoke select (lat, lng), update (lat, lng) on public.profiles from anon, authenticated';
    update public.profiles set lat = null, lng = null
     where lat is not null or lng is not null;
  end if;
exception when undefined_column then null;
end $$;

-- public buckets get size/MIME limits (avatars/stickers/place-photos)
update storage.buckets
   set file_size_limit = 10485760,
       allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif','audio/mpeg','audio/ogg','audio/mp4']
 where id in ('avatars','stickers','place-photos');

-- ------------------------------------------------------------
-- 13. Record versions 50/51/52 (objects re-asserted above)
-- ------------------------------------------------------------
insert into public.schema_migrations (version) values
  ('2.0.50'), ('2.0.51'), ('2.0.52')
on conflict (version) do nothing;

commit;

-- ============================================================
-- Verification (read-only; run after commit, save the output
-- as prod evidence for audit P0-3). Expect: migrations
-- 2.0.49..2.0.52; admins = 1 row prydmn7@gmail.com; no
-- app_settings_select policy; profiles policies = own-id
-- select + own insert/update only; authenticated has no
-- SELECT on profiles.name/avatar/online/stats (false), anon
-- has no SELECT on app_settings/profiles (false).
-- ============================================================
select version, applied_at from public.schema_migrations
 order by applied_at, version;

select p.id, p.name, u.email
  from public.profiles p join auth.users u on u.id = p.id
 where p.is_admin;

select tablename, policyname, cmd, roles
  from pg_policies
 where schemaname = 'public'
   and tablename in ('profiles', 'app_settings',
                     'photo_reactions', 'place_reviews',
                     'place_photos')
 order by tablename, policyname;

select
  has_column_privilege('authenticated', 'public.profiles',
                       'name', 'select') as auth_profiles_name,
  has_column_privilege('authenticated', 'public.profiles',
                       'stats', 'select') as auth_profiles_stats,
  has_column_privilege('authenticated', 'public.profiles',
                       'id', 'select') as auth_profiles_own_id,
  has_table_privilege('anon', 'public.profiles',
                      'select') as anon_profiles,
  has_table_privilege('anon', 'public.app_settings',
                      'select') as anon_app_settings,
  has_table_privilege('authenticated', 'public.app_settings',
                      'select') as auth_app_settings;

select count(*) as public_profiles_rows from public.public_profiles;
select key, value from public.app_settings
 where key in ('telegram_link', 'terms_version')
 order by key;

-- Owner steps outside SQL (audit order step 2): dump
-- pg_policies/grants/buckets after this file, redeploy and
-- archive send-fcm source, clean old public DM media via
-- Storage API and confirm old URLs die, rotate the Telegram
-- invite link, check Auth settings (email confirm, password
-- policy) and pg_cron job list. Then 2-account device test:
-- ghost invisible via UI and direct API, leaderboard without
-- ghost, anon feedback flood capped, banned upload blocked.
