-- ============================================================
-- TiradA anon 2.0.49 — OWNER SQL (Supabase SQL editor).
--
-- RUN ORDER (owner, top to bottom, each file once):
--   report_2.0.44.sql -> report_2.0.45.sql -> report_2.0.46.sql
--   -> report_2.0.47.sql -> report_2.0.48.sql -> THIS FILE
--   then redeploy Edge Function send-fcm.
--
-- !!! BEFORE RUNNING: take a dump / backup first !!!
--   1) Run SECTION 0 below ALONE, save its output (policies,
--      buckets, grants) somewhere safe — that is your rollback
--      reference for everything this file replaces.
--   2) Ideally also: Dashboard -> Database -> Backups, or a
--      pg_dump of the public schema.
-- This file is IDEMPOTENT (safe to re-run) and wrapped in
-- begin; ... commit; — if anything errors, NOTHING is applied
-- and the live schema stays exactly as it was. (No CREATE INDEX
-- CONCURRENTLY anywhere: it cannot run inside a transaction.)
--
-- What this file does (audit 2.0.48 hardening):
--   * base schema for every table the client touches
--     (create-if-not-exists + add-column-if-not-exists, so the
--     file cannot die halfway on a missing table/column);
--   * RLS rebuilt from scratch on every sensitive table: ALL
--     existing policies are dropped dynamically and replaced
--     with the exact set below (legacy permissive policies no
--     longer OR-open the tables);
--   * storage buckets + policies rebuilt the same way;
--     new PRIVATE bucket place-photos-private for 'friends'
--     photos (client 2.0.49 stores them as pp:<path>);
--   * invite codes: crypto-random, >=16 chars, 90-day expiry,
--     rotation, resolve rate-limit;
--   * old public DM media: REPORT ONLY. Nothing in this file
--     deletes from storage.objects (Supabase forbids it and it
--     corrupts the Storage API view). Deletion is done from
--     the app admin panel via the Storage API (2.0.49 button
--     fed by public_dm_media_report()).
--   * ban guard / word filter extended to UPDATE + more tables;
--     locations_approx freshness + banned-viewer check;
--     save_stats_capped advisory lock + streak caps;
--     reports/feedback validation + rate limits; indexes;
--     retention function cleanup_old_data() (owner/cron only).
--
-- Admin is still ONLY the owner account (profiles.is_admin,
-- set by report_2.0.46/47 by email). This file hardcodes no
-- email and no UUID. No paid services. Test with 2 accounts
-- after running: DM photo/voice, general chat, map, friends
-- photo, invite link, report, block, delete account.
-- ============================================================

-- ============================================================
-- SECTION 0: READ-ONLY DUMP — run this section ALONE first and
-- save the output. (If you run the whole file at once these
-- SELECTs still execute, but the SQL editor only shows the
-- last result set, so the dump would be lost on screen.)
-- ============================================================
select schemaname, tablename, policyname, permissive, roles,
       cmd, qual, with_check
  from pg_policies
 where schemaname in ('public', 'storage')
 order by schemaname, tablename, policyname;

select id, name, public, file_size_limit, allowed_mime_types,
       created_at
  from storage.buckets
 order by id;

select table_schema, table_name, grantee,
       string_agg(privilege_type, ', ' order by privilege_type)
         as privileges
  from information_schema.table_privileges
 where table_schema in ('public', 'storage')
   and grantee in ('anon', 'authenticated', 'public')
 group by table_schema, table_name, grantee
 order by table_schema, table_name, grantee;

select table_name, column_name, data_type, is_nullable,
       column_default
  from information_schema.columns
 where table_schema = 'public'
 order by table_name, ordinal_position;

-- ============================================================
-- Everything below is one transaction: all or nothing.
-- ============================================================
begin;

-- ------------------------------------------------------------
-- SECTION 1: extensions + schema_migrations
-- ------------------------------------------------------------
-- pgcrypto for gen_random_bytes() (invite codes). On Supabase
-- it normally lives in the `extensions` schema; functions below
-- use search_path = public, extensions so either home works.
do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'extensions') then
    execute 'create extension if not exists pgcrypto with schema extensions';
  else
    execute 'create extension if not exists pgcrypto';
  end if;
exception when insufficient_privilege or feature_not_supported then
  raise notice 'pgcrypto: could not create extension (%); '
    'gen_random_bytes must already exist or invite codes fail', sqlerrm;
end $$;

create table if not exists public.schema_migrations (
  version    text primary key,
  applied_at timestamptz not null default now()
);
alter table public.schema_migrations enable row level security;
revoke all on public.schema_migrations from public, anon, authenticated;
-- No policies: owner/SQL-editor only. The '2.0.49' row is
-- inserted at the end of this transaction (section 12), so a
-- rolled-back run never records a version that did not apply.
do $$
begin
  if not exists (select 1 from public.schema_migrations) then
    raise notice 'schema_migrations is empty: files 2.0.44-2.0.48 '
      'predate this table. Make sure they were applied before '
      'this file (see header run order).';
  end if;
end $$;

-- ------------------------------------------------------------
-- SECTION 2: base schema
-- Columns are exactly what the 2.0.48/2.0.49 client reads and
-- writes (main.dart .from(...) insert/upsert/select fields)
-- plus the server-only columns from report_2.0.44-48.
-- create-if-not-exists covers a fresh project; the
-- add-column-if-not-exists block after it covers a live table
-- that predates some column. Existing column TYPES are never
-- changed (e.g. if live profiles.favorites is text[] it stays
-- text[]; the client handles both).
-- NOTE: chat_messages.to_id is deliberately NOT created: the
-- client never reads or writes it (general chat only, DM lives
-- in pings). Section 4 builds its policy conditionally on
-- whether the column happens to exist live.
-- saved_routes / ready_routes are NOT used by the client at
-- all (routes are local SharedPreferences in 2.0.48); the
-- minimal tables below exist only so RLS/ban-guard have a safe
-- shape if a future client moves them server-side.
-- ------------------------------------------------------------
create table if not exists public.profiles (
  id                uuid primary key
                      references auth.users(id) on delete cascade,
  name              text,
  avatar            text,
  avatar_url        text,
  mode              text not null default 'visible',
  city              text,
  online            boolean not null default false,
  last_seen         timestamptz,
  favorites         jsonb not null default '[]'::jsonb,
  stats             jsonb not null default '{}'::jsonb,
  is_admin          boolean not null default false,
  accepted_terms_at timestamptz,
  age16_confirmed   boolean not null default false,
  banned_until      timestamptz,
  ban_reason        text,
  app_version       text,
  stats_updated_at  timestamptz,
  stats_day         date,
  stats_day_gain    int not null default 0,
  created_at        timestamptz not null default now()
);

create table if not exists public.profile_locations (
  user_id    uuid primary key
               references auth.users(id) on delete cascade,
  lat        double precision not null,
  lng        double precision not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.pings (
  id         uuid primary key default gen_random_uuid(),
  from_id    uuid not null,
  to_id      uuid not null,
  kind       text not null default 'hi',
  sticker    text,
  place_id   text,
  place_name text,
  seen_at    timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.device_tokens (
  user_id    uuid not null
               references auth.users(id) on delete cascade,
  token      text not null,
  platform   text,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  primary key (user_id, token)
);

create table if not exists public.place_photos (
  id         uuid primary key default gen_random_uuid(),
  place_id   text not null,
  user_id    uuid references auth.users(id) on delete cascade,
  url        text not null,
  visibility text not null default 'public',
  reports    int not null default 0,
  hidden     boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.place_reviews (
  id         uuid primary key default gen_random_uuid(),
  place_id   text not null,
  user_id    uuid references auth.users(id) on delete cascade,
  ghost      boolean not null default false,
  rating     int,
  text       text,
  hidden     boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.photo_reactions (
  photo_id   text not null,
  user_id    uuid not null
               references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (photo_id, user_id)
);

create table if not exists public.user_stickers (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null
               references auth.users(id) on delete cascade,
  path       text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.saved_routes (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references auth.users(id) on delete cascade,
  name       text,
  data       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.ready_routes (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references auth.users(id) on delete cascade,
  name       text,
  city       text,
  data       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Tables from report_2.0.44-48 / older files, re-asserted so
-- this file cannot die on a missing table if an older file was
-- skipped. Definitions match the originals.
create table if not exists public.blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create table if not exists public.reports (
  id          uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  target_id   uuid,
  kind        text not null,
  ref         text,
  reason      text not null default 'other',
  status      text not null default 'new',
  admin_note  text,
  handled_at  timestamptz,
  handled_by  uuid,
  created_at  timestamptz not null default now()
);

create table if not exists public.chat_messages (
  id         uuid primary key default gen_random_uuid(),
  from_id    uuid not null references auth.users(id) on delete cascade,
  text       text not null,
  kind       text not null default 'chat',
  reply_to   text,
  client_id  text unique,
  created_at timestamptz not null default now()
);

create table if not exists public.follows (
  from_id    uuid not null references public.profiles(id)
               on delete cascade,
  to_id      uuid not null references public.profiles(id)
               on delete cascade,
  active     boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (from_id, to_id),
  check (from_id <> to_id)
);

create table if not exists public.feedback (
  id         uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  user_id    uuid,
  type       text not null default 'bug',
  text       text not null,
  lang       text
);

create table if not exists public.banned_words (
  word       text primary key,
  active     boolean not null default true,
  created_at timestamptz not null default now(),
  created_by uuid
);

create table if not exists public.admin_log (
  id          bigint generated always as identity primary key,
  admin_id    uuid not null,
  action      text not null,
  target_id   text,
  target_kind text,
  reason      text,
  details     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);

create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid
);

create table if not exists public.announcements (
  id         bigint generated always as identity primary key,
  title      text not null default '',
  body       text not null,
  city       text,
  active     boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now()
);

create table if not exists public.admin_push_queue (
  id         bigint generated always as identity primary key,
  title      text not null,
  body       text not null,
  city       text,
  status     text not null default 'queued',
  error      text,
  created_by uuid,
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);

create table if not exists public.invite_codes (
  code         text primary key,
  user_id      uuid not null unique
                 references auth.users(id) on delete cascade,
  created_at   timestamptz not null default now(),
  expires_at   timestamptz,
  revoked_at   timestamptz,
  used_count   int not null default 0,
  last_used_at timestamptz
);

create table if not exists public.push_log (
  id         bigint generated always as identity primary key,
  user_id    uuid not null,
  dedupe_key text not null,
  sent_at    timestamptz not null default now()
);

create table if not exists public.daily_drops (
  day        date primary key,
  data       jsonb not null,
  created_at timestamptz not null default now()
);

-- Missing columns on pre-existing live tables. Every column
-- any policy/function below references is added here first,
-- so nothing downstream can fail on an absent column.
alter table public.profiles
  add column if not exists name text,
  add column if not exists avatar text,
  add column if not exists avatar_url text,
  add column if not exists mode text not null default 'visible',
  add column if not exists city text,
  add column if not exists online boolean not null default false,
  add column if not exists last_seen timestamptz,
  add column if not exists favorites jsonb not null default '[]'::jsonb,
  add column if not exists stats jsonb not null default '{}'::jsonb,
  add column if not exists is_admin boolean not null default false,
  add column if not exists accepted_terms_at timestamptz,
  add column if not exists age16_confirmed boolean not null default false,
  add column if not exists banned_until timestamptz,
  add column if not exists ban_reason text,
  add column if not exists app_version text,
  add column if not exists stats_updated_at timestamptz,
  add column if not exists stats_day date,
  add column if not exists stats_day_gain int not null default 0,
  add column if not exists created_at timestamptz not null default now();

alter table public.profile_locations
  add column if not exists lat double precision,
  add column if not exists lng double precision,
  add column if not exists updated_at timestamptz not null default now();

alter table public.pings
  add column if not exists from_id uuid,
  add column if not exists to_id uuid,
  add column if not exists kind text not null default 'hi',
  add column if not exists sticker text,
  add column if not exists place_id text,
  add column if not exists place_name text,
  add column if not exists seen_at timestamptz,
  add column if not exists created_at timestamptz not null default now();

alter table public.device_tokens
  add column if not exists user_id uuid,
  add column if not exists token text,
  add column if not exists platform text,
  add column if not exists updated_at timestamptz not null default now(),
  add column if not exists created_at timestamptz not null default now();

alter table public.place_photos
  add column if not exists place_id text,
  add column if not exists user_id uuid,
  add column if not exists url text,
  add column if not exists visibility text not null default 'public',
  add column if not exists reports int not null default 0,
  add column if not exists hidden boolean not null default false,
  add column if not exists created_at timestamptz not null default now();

alter table public.place_reviews
  add column if not exists place_id text,
  add column if not exists user_id uuid,
  add column if not exists ghost boolean not null default false,
  add column if not exists rating int,
  add column if not exists text text,
  add column if not exists hidden boolean not null default false,
  add column if not exists created_at timestamptz not null default now();

alter table public.photo_reactions
  add column if not exists photo_id text,
  add column if not exists user_id uuid,
  add column if not exists created_at timestamptz not null default now();

alter table public.user_stickers
  add column if not exists owner_id uuid,
  add column if not exists path text,
  add column if not exists created_at timestamptz not null default now();

alter table public.saved_routes
  add column if not exists user_id uuid,
  add column if not exists name text,
  add column if not exists data jsonb not null default '{}'::jsonb,
  add column if not exists created_at timestamptz not null default now(),
  add column if not exists updated_at timestamptz not null default now();

alter table public.ready_routes
  add column if not exists user_id uuid,
  add column if not exists name text,
  add column if not exists city text,
  add column if not exists data jsonb not null default '{}'::jsonb,
  add column if not exists created_at timestamptz not null default now(),
  add column if not exists updated_at timestamptz not null default now();

alter table public.reports
  add column if not exists target_id uuid,
  add column if not exists kind text,
  add column if not exists ref text,
  add column if not exists reason text not null default 'other',
  add column if not exists status text not null default 'new',
  add column if not exists admin_note text,
  add column if not exists handled_at timestamptz,
  add column if not exists handled_by uuid,
  add column if not exists created_at timestamptz not null default now();

alter table public.chat_messages
  add column if not exists kind text not null default 'chat',
  add column if not exists reply_to text,
  add column if not exists client_id text,
  add column if not exists created_at timestamptz not null default now();

alter table public.follows
  add column if not exists active boolean not null default true,
  add column if not exists created_at timestamptz not null default now(),
  add column if not exists updated_at timestamptz not null default now();

alter table public.feedback
  add column if not exists user_id uuid,
  add column if not exists type text not null default 'bug',
  add column if not exists text text,
  add column if not exists lang text,
  add column if not exists created_at timestamptz not null default now();

alter table public.invite_codes
  add column if not exists created_at timestamptz not null default now(),
  add column if not exists expires_at timestamptz,
  add column if not exists revoked_at timestamptz,
  add column if not exists used_count int not null default 0,
  add column if not exists last_used_at timestamptz;

-- Unified report statuses (2.0.46): 'new' | 'handled'.
update public.reports set status = 'new'
 where status in ('open', 'reviewed', 'actioned');
alter table public.reports alter column status set default 'new';

-- Seed rows the admin panel / app expect (no-op if present).
insert into public.app_settings (key, value) values
  ('maintenance', 'false'::jsonb),
  ('min_version', '"0.0.0"'::jsonb),
  ('feature_chat', 'true'::jsonb),
  ('feature_places', 'true'::jsonb),
  ('feature_friends', 'true'::jsonb)
on conflict (key) do nothing;

insert into public.banned_words (word) values
  ('nigger'),('nigga'),('faggot'),('kike'),('retard'),
  ('пидор'),('пидорас'),('ниггер'),('жид'),('хач'),
  ('чурка'),('даун'),
  ('הומו'),('כושי'),('ערבוש'),('מפגר')
on conflict (word) do nothing;

-- Realtime for chat tables (ignore if already added/absent).
do $$
begin
  begin
    alter publication supabase_realtime add table public.chat_messages;
  exception when duplicate_object or undefined_object then null;
  end;
  begin
    alter publication supabase_realtime add table public.pings;
  exception when duplicate_object or undefined_object then null;
  end;
end $$;

-- ------------------------------------------------------------
-- SECTION 3: policy helpers (security definer)
-- RLS policy subqueries run as the caller, so a direct
-- "exists (select from blocks where blocker_id = other)"
-- inside a policy can NEVER see the row (blocks policy only
-- shows own rows) — that is why the 2.0.45 block filter was
-- half-dead. These helpers bypass RLS for exactly one
-- yes/no question about the CALLER, nothing else.
-- ------------------------------------------------------------
create or replace function public._is_admin()
returns boolean language sql security definer stable
set search_path = public as $$
  select coalesce(
    (select is_admin from public.profiles where id = auth.uid()),
    false);
$$;
revoke all on function public._is_admin() from public;
grant execute on function public._is_admin() to anon, authenticated;

-- True if a block exists in either direction between the
-- caller and p_other. Only ever answers about the caller.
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
revoke all on function public._block_between_me(uuid) from public, anon;
grant execute on function public._block_between_me(uuid)
  to authenticated;

-- assert_admin (same contract as 2.0.47; re-asserted so this
-- file works even if 2.0.47 was skipped). The SQL-editor
-- owner (current_user=postgres, auth.uid() null) is allowed
-- so owner-run maintenance functions do not lock the owner
-- out; via PostgREST current_user is anon/authenticated and
-- auth.uid() is always set for a signed-in caller, so this
-- branch is unreachable from the app.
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
grant execute on function public.assert_admin() to authenticated;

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

-- ------------------------------------------------------------
-- SECTION 4: RLS rebuild
-- Step 1: dynamically drop EVERY existing policy on each
-- sensitive table (names unknown live; permissive leftovers
-- would OR-open the new rules). Step 2: create exactly the
-- policies below. daily_drops is intentionally NOT rebuilt:
-- its write policy belongs to the drops generator account
-- from daily_drops.sql; touching it could stop daily drops.
-- ------------------------------------------------------------
do $$
declare
  t text;
  r record;
begin
  foreach t in array array[
    'profiles','profile_locations','pings','device_tokens',
    'chat_messages','blocks','reports','follows',
    'place_photos','place_reviews','photo_reactions',
    'user_stickers','saved_routes','ready_routes','feedback',
    'invite_codes','banned_words','admin_log','app_settings',
    'announcements','admin_push_queue','push_log']
  loop
    if to_regclass('public.' || t) is null then
      raise notice 'RLS rebuild: table % absent, skipped', t;
      continue;
    end if;
    execute format('alter table public.%I enable row level security', t);
    for r in
      select policyname from pg_policies
       where schemaname = 'public' and tablename = t
    loop
      execute format('drop policy if exists %I on public.%I',
                     r.policyname, t);
    end loop;
  end loop;
end $$;

-- ---- profiles ----
-- SELECT stays table-wide for authenticated ON PURPOSE: the
-- 2.0.48 client reads its OWN row with select() (stats,
-- favorites, banned_until, ban_reason, consent) and reads
-- OTHER users' is_admin for the admin badge/pin. Revoking
-- select on sensitive columns now would break both. Instead
-- this file ships public_profiles (safe columns only, incl.
-- is_admin for the badge) + admin_badge() below, and the
-- client should migrate to them; only then can a follow-up
-- migration revoke direct select on ban_reason /
-- accepted_terms_at / favorites / stats. Until then those
-- columns ARE readable by any signed-in user via the API —
-- known, documented, not silently "fixed" by breaking the app.
-- WRITE side is closed now: column grants (as 2.0.46) mean a
-- user can never set own is_admin / stats / ban / consent.
revoke all on public.profiles from public, anon, authenticated;
grant select on public.profiles to authenticated;
grant insert (id, name, avatar, avatar_url, mode, city, online,
              last_seen, favorites)
  on public.profiles to authenticated;
grant update (name, avatar, avatar_url, mode, city, online,
              last_seen, favorites, app_version)
  on public.profiles to authenticated;
create policy profiles_select_authenticated on public.profiles
  for select to authenticated using (true);
create policy profiles_insert_own on public.profiles
  for insert to authenticated with check (id = auth.uid());
create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- No delete policy: account deletion is delete_account() RPC.

-- Safe public projection for the client migration described
-- above. A plain view runs as its owner, so it can expose
-- exactly these columns regardless of table RLS/grants.
create or replace view public.public_profiles as
  select id, name, avatar, avatar_url, mode, city, online,
         last_seen, is_admin
    from public.profiles;
revoke all on public.public_profiles from public, anon;
grant select on public.public_profiles to authenticated;

create or replace function public.admin_badge(p_user uuid)
returns boolean language sql security definer stable
set search_path = public as $$
  select coalesce(
    (select is_admin from public.profiles where id = p_user),
    false);
$$;
revoke all on function public.admin_badge(uuid) from public, anon;
grant execute on function public.admin_badge(uuid) to authenticated;

-- ---- profile_locations: exact coords own-row only ----
-- Everyone else goes through locations_approx() (section 9).
revoke all on public.profile_locations
  from public, anon, authenticated;
grant select, insert, update, delete
  on public.profile_locations to authenticated;
create policy profile_locations_own on public.profile_locations
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- ---- pings: DM + invites + general-chat single rows ----
-- General chat/react rows are single rows (to_id = sender,
-- sticker k:chat|... / k:react|..., or kind chat/react) that
-- every signed-in user must read — that model is preserved.
-- Block filter now actually works via _block_between_me().
revoke all on public.pings from public, anon, authenticated;
grant select, insert, delete on public.pings to authenticated;
grant update (seen_at) on public.pings to authenticated;
create policy pings_select on public.pings
  for select to authenticated using (
    (from_id = auth.uid()
     or to_id = auth.uid()
     or sticker like 'k:chat%'
     or sticker like 'k:react%'
     or kind in ('chat', 'react'))
    and (from_id = auth.uid()
         or not public._block_between_me(from_id)));
create policy pings_insert_own on public.pings
  for insert to authenticated with check (
    from_id = auth.uid()
    and not public._block_between_me(to_id));
-- Recipient marks seen (only seen_at, via column grant).
create policy pings_update_seen on public.pings
  for update to authenticated
  using (to_id = auth.uid()) with check (to_id = auth.uid());
-- Sender deletes own message; recipient deletes inbox rows
-- (client 24h cleanup deletes both directions).
create policy pings_delete_involved on public.pings
  for delete to authenticated
  using (from_id = auth.uid() or to_id = auth.uid());

-- ---- device_tokens: own rows, token globally unique ----
-- Unique index is created in section 11 (after dedupe), so a
-- token can never be registered to a second account: the
-- upsert then fails instead of hijacking push delivery.
revoke all on public.device_tokens from public, anon, authenticated;
grant select, insert, update, delete
  on public.device_tokens to authenticated;
create policy device_tokens_own on public.device_tokens
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid()
              and char_length(token) between 10 and 4096);

-- ---- chat_messages: general chat, block-aware ----
-- Conditional on to_id: the client does not use it, but if a
-- live column exists (2.0.48 assumed one), rows with a
-- recipient are participant-only and to_id-null rows are the
-- general chat. Without the column: general chat for all
-- signed-in users minus blocks. The block filter from 2.0.45
-- is kept in BOTH branches (2.0.48 dropped it — restored).
revoke all on public.chat_messages from public, anon, authenticated;
grant select, insert, delete on public.chat_messages to authenticated;
do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public'
                and table_name = 'chat_messages'
                and column_name = 'to_id') then
    execute $pol$
      create policy chat_messages_select on public.chat_messages
        for select to authenticated using (
          (to_id is null
           or from_id = auth.uid()
           or to_id = auth.uid())
          and (from_id = auth.uid()
               or not public._block_between_me(from_id)))
    $pol$;
    raise notice 'chat_messages.to_id exists: participant policy used';
  else
    execute $pol$
      create policy chat_messages_select on public.chat_messages
        for select to authenticated using (
          from_id = auth.uid()
          or not public._block_between_me(from_id))
    $pol$;
    raise notice 'chat_messages.to_id absent (client model): '
      'general-chat policy used, column NOT created';
  end if;
end $$;
create policy chat_messages_insert_own on public.chat_messages
  for insert to authenticated with check (from_id = auth.uid());
create policy chat_messages_delete_own on public.chat_messages
  for delete to authenticated using (from_id = auth.uid());
-- No update policy: client never edits chat_messages rows.

-- ---- blocks: own rows only ----
revoke all on public.blocks from public, anon, authenticated;
grant select, insert, update, delete on public.blocks to authenticated;
create policy blocks_own on public.blocks
  for all to authenticated
  using (blocker_id = auth.uid())
  with check (blocker_id = auth.uid() and blocked_id <> auth.uid());

-- ---- reports: insert own, read own-or-admin, admin updates ----
-- Column grants stop forging status/admin_note on insert and
-- limit direct updates to status (admin panel); the full
-- action path is admin_report_action() (security definer).
revoke all on public.reports from public, anon, authenticated;
grant select on public.reports to authenticated;
grant insert (reporter_id, target_id, kind, ref, reason)
  on public.reports to authenticated;
grant update (status) on public.reports to authenticated;
create policy reports_insert_own on public.reports
  for insert to authenticated with check (
    reporter_id = auth.uid()
    and (target_id is null or target_id <> reporter_id));
create policy reports_select_own_or_admin on public.reports
  for select to authenticated
  using (reporter_id = auth.uid() or public._is_admin());
create policy reports_update_admin on public.reports
  for update to authenticated
  using (public._is_admin()) with check (public._is_admin());

-- ---- follows: involved read, own write (as 2.0.47) ----
revoke all on public.follows from public, anon, authenticated;
grant select, insert, update, delete on public.follows to authenticated;
create policy follows_select_involved on public.follows
  for select to authenticated
  using (from_id = auth.uid() or to_id = auth.uid());
create policy follows_insert_own on public.follows
  for insert to authenticated
  with check (from_id = auth.uid() and to_id <> auth.uid()
              and not public._block_between_me(to_id));
create policy follows_update_own on public.follows
  for update to authenticated
  using (from_id = auth.uid())
  with check (from_id = auth.uid()
              and (not active
                   or not public._block_between_me(to_id)));
create policy follows_delete_own on public.follows
  for delete to authenticated using (from_id = auth.uid());

-- ---- place_photos ----
-- Guests see public photos; signed-in also 'friends' rows
-- (the FILE for friends photos moves to the private bucket
-- in 2.0.49 — row visibility alone never protected the old
-- public URL). Hidden rows: owner + admin only.
-- UPDATE is column-granted to reports only (client "+1
-- report" tap); a trigger in section 8 forces exactly +1
-- for non-admins, so nobody can reset or inflate the counter
-- or touch visibility/hidden/url via the API.
revoke all on public.place_photos from public, anon, authenticated;
grant select on public.place_photos to anon, authenticated;
grant insert (place_id, user_id, url, visibility)
  on public.place_photos to authenticated;
grant update (reports) on public.place_photos to authenticated;
grant delete on public.place_photos to authenticated;
create policy place_photos_select on public.place_photos
  for select to anon, authenticated using (
    user_id = auth.uid()
    or public._is_admin()
    or (not coalesce(hidden, false)
        and (visibility = 'public'
             or (auth.uid() is not null
                 and visibility = 'friends'))));
create policy place_photos_insert_own on public.place_photos
  for insert to authenticated with check (
    user_id = auth.uid()
    and visibility in ('public', 'friends'));
create policy place_photos_update_reports on public.place_photos
  for update to authenticated using (true) with check (true);
create policy place_photos_delete_own on public.place_photos
  for delete to authenticated
  using (user_id = auth.uid() or public._is_admin());

-- ---- place_reviews ----
revoke all on public.place_reviews from public, anon, authenticated;
grant select on public.place_reviews to anon, authenticated;
grant insert (place_id, user_id, ghost, rating, text)
  on public.place_reviews to authenticated;
grant delete on public.place_reviews to authenticated;
create policy place_reviews_select on public.place_reviews
  for select to anon, authenticated using (
    user_id = auth.uid()
    or public._is_admin()
    or not coalesce(hidden, false));
create policy place_reviews_insert_own on public.place_reviews
  for insert to authenticated with check (
    user_id = auth.uid()
    and (rating is null or rating between 1 and 5)
    and char_length(coalesce(text, '')) <= 2000);
create policy place_reviews_delete_own on public.place_reviews
  for delete to authenticated
  using (user_id = auth.uid() or public._is_admin());

-- ---- photo_reactions: counts public, write own ----
revoke all on public.photo_reactions from public, anon, authenticated;
grant select on public.photo_reactions to anon, authenticated;
grant insert (photo_id, user_id)
  on public.photo_reactions to authenticated;
grant delete on public.photo_reactions to authenticated;
create policy photo_reactions_select on public.photo_reactions
  for select to anon, authenticated using (true);
create policy photo_reactions_insert_own on public.photo_reactions
  for insert to authenticated with check (user_id = auth.uid());
create policy photo_reactions_delete_own on public.photo_reactions
  for delete to authenticated using (user_id = auth.uid());

-- ---- user_stickers: own rows only ----
-- (Sticker FILES are shared via public bucket URLs in chat;
-- the table is just "my stickers / saved stickers".)
revoke all on public.user_stickers from public, anon, authenticated;
grant select, insert, update, delete
  on public.user_stickers to authenticated;
create policy user_stickers_own on public.user_stickers
  for all to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

-- ---- saved_routes: own rows only ----
revoke all on public.saved_routes from public, anon, authenticated;
grant select, insert, update, delete
  on public.saved_routes to authenticated;
create policy saved_routes_own on public.saved_routes
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- ---- ready_routes: catalog read, own write ----
revoke all on public.ready_routes from public, anon, authenticated;
grant select, insert, update, delete
  on public.ready_routes to authenticated;
create policy ready_routes_select on public.ready_routes
  for select to authenticated using (true);
create policy ready_routes_insert_own on public.ready_routes
  for insert to authenticated with check (user_id = auth.uid());
create policy ready_routes_update_own on public.ready_routes
  for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy ready_routes_delete_own on public.ready_routes
  for delete to authenticated using (user_id = auth.uid());

-- ---- feedback: anyone may send, only admin reads ----
-- Replaces the old hardcoded-account select policy from
-- feedback.sql with the is_admin check. If the feedback
-- inbox was read by a separate service account that is not
-- is_admin, that account loses read access — the owner
-- (admin) reads it in the app/SQL editor instead.
revoke all on public.feedback from public, anon, authenticated;
grant insert (user_id, type, text, lang)
  on public.feedback to anon, authenticated;
grant select on public.feedback to authenticated;
create policy feedback_insert on public.feedback
  for insert to anon, authenticated with check (
    (user_id is null or user_id = auth.uid())
    and type in ('bug', 'fix', 'add')
    and char_length(btrim(coalesce(text, ''))) between 1 and 2000
    and char_length(coalesce(lang, '')) <= 16);
create policy feedback_select_admin on public.feedback
  for select to authenticated using (public._is_admin());

-- ---- invite_codes: read own, write only via RPCs ----
revoke all on public.invite_codes from public, anon, authenticated;
grant select on public.invite_codes to authenticated;
create policy invite_codes_select_own on public.invite_codes
  for select to authenticated using (user_id = auth.uid());

-- ---- server-only / read-only tables ----
revoke all on public.banned_words from public, anon, authenticated;
revoke all on public.admin_push_queue from public, anon, authenticated;
revoke all on public.push_log from public, anon, authenticated;
-- (RLS on + no policies + no grants = service role only.)

revoke all on public.admin_log from public, anon, authenticated;
grant select on public.admin_log to authenticated;
create policy admin_log_select_admin on public.admin_log
  for select to authenticated using (public._is_admin());

revoke all on public.app_settings from public, anon, authenticated;
grant select on public.app_settings to anon, authenticated;
create policy app_settings_select on public.app_settings
  for select to anon, authenticated using (true);

revoke all on public.announcements from public, anon, authenticated;
grant select on public.announcements to anon, authenticated;
create policy announcements_select_active on public.announcements
  for select to anon, authenticated
  using (active or public._is_admin());

-- ------------------------------------------------------------
-- SECTION 5: storage buckets + policies
-- Buckets: avatars/stickers/place-photos public (URLs are
-- shared in chat/profile/places), chat-media private (DM),
-- place-photos-private NEW private ('friends' photos, client
-- 2.0.49 pp:<path> + signed URL). Size/MIME caps are set on
-- the bucket so the Storage API enforces them server-side.
-- NOTE stickers also carries GENERAL-chat photo/voice
-- (<uid>/chat-*.jpg, <uid>/chat-voice-*.m4a), hence audio
-- MIME types there; DM media goes to chat-media only.
-- ------------------------------------------------------------
insert into storage.buckets
  (id, name, public, file_size_limit, allowed_mime_types)
values
  ('avatars', 'avatars', true, 2097152,
   array['image/jpeg','image/png','image/webp']),
  ('stickers', 'stickers', true, 2097152,
   array['image/jpeg','image/png','image/webp','image/gif',
         'audio/mp4','audio/x-m4a','audio/aac','audio/ogg',
         'audio/mpeg']),
  ('place-photos', 'place-photos', true, 4194304,
   array['image/jpeg','image/png','image/webp']),
  ('chat-media', 'chat-media', false, 4194304,
   array['image/jpeg','image/png','image/webp',
         'audio/mp4','audio/x-m4a','audio/aac','audio/ogg',
         'audio/mpeg']),
  ('place-photos-private', 'place-photos-private', false, 4194304,
   array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- Drop every existing storage.objects policy that touches
-- our buckets — including bucket-less broad policies (using
-- (true) etc.), which would otherwise OR-open everything
-- below. Policies that name only OTHER buckets are kept.
-- (This is why the SECTION 0 dump matters: if some other
-- feature relied on a broad storage policy, restore it from
-- the dump scoped to its own bucket.)
do $$
declare r record;
begin
  for r in
    select policyname, qual, with_check from pg_policies
     where schemaname = 'storage' and tablename = 'objects'
  loop
    if coalesce(r.qual, '') || ' ' || coalesce(r.with_check, '')
         ilike any (array['%avatars%', '%stickers%',
                          '%place-photos%', '%chat-media%'])
       or (coalesce(r.qual, '') || ' ' ||
           coalesce(r.with_check, '')) not ilike '%bucket_id%'
    then
      execute format('drop policy if exists %I on storage.objects',
                     r.policyname);
      raise notice 'storage policy dropped: %', r.policyname;
    end if;
  end loop;
end $$;

-- Public buckets: anyone may read (public URL anyway),
-- write/delete only inside own <uid>/ folder. Admin may
-- delete anywhere (app admin panel removes old public DM
-- media from stickers via the Storage API — section 7).
create policy tirada_public_buckets_select on storage.objects
  for select to anon, authenticated
  using (bucket_id in ('avatars', 'stickers', 'place-photos'));
create policy tirada_public_buckets_insert on storage.objects
  for insert to authenticated with check (
    bucket_id in ('avatars', 'stickers', 'place-photos')
    and (storage.foldername(name))[1] = auth.uid()::text);
create policy tirada_public_buckets_update on storage.objects
  for update to authenticated
  using (bucket_id in ('avatars', 'stickers', 'place-photos')
         and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id in ('avatars', 'stickers', 'place-photos')
         and (storage.foldername(name))[1] = auth.uid()::text);
create policy tirada_public_buckets_delete on storage.objects
  for delete to authenticated using (
    bucket_id in ('avatars', 'stickers', 'place-photos')
    and ((storage.foldername(name))[1] = auth.uid()::text
         or public._is_admin()));

-- chat-media (private DM): path <sender>/<recipient>/<file>.
-- Only the two participants may read/sign; only the sender
-- writes/deletes. Legacy <sender>/<file> rows stay readable
-- by the sender only.
create policy tirada_chat_media_select on storage.objects
  for select to authenticated using (
    bucket_id = 'chat-media'
    and ((storage.foldername(name))[1] = auth.uid()::text
         or (storage.foldername(name))[2] = auth.uid()::text));
create policy tirada_chat_media_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'chat-media'
    and (storage.foldername(name))[1] = auth.uid()::text
    and (storage.foldername(name))[2] is not null);
create policy tirada_chat_media_update on storage.objects
  for update to authenticated
  using (bucket_id = 'chat-media'
         and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'chat-media'
         and (storage.foldername(name))[1] = auth.uid()::text);
create policy tirada_chat_media_delete on storage.objects
  for delete to authenticated using (
    bucket_id = 'chat-media'
    and ((storage.foldername(name))[1] = auth.uid()::text
         or public._is_admin()));

-- place-photos-private ('friends' photos): path <uid>/<file>.
-- Read/sign only for the owner, the admin, or a MUTUAL
-- follower (follows active both ways; text comparison avoids
-- casting a non-uuid folder name). Honest limit: a signed
-- URL, once issued, works for anyone holding it until it
-- expires (client uses 3600 s) — that is inherent to signed
-- URLs and still far tighter than the old public bucket.
-- NOTE: this is stricter than the old client rule "friends
-- photo = any signed-in user": non-mutual signed-in users
-- will no longer get a signed URL for friends photos.
create policy tirada_place_private_select on storage.objects
  for select to authenticated using (
    bucket_id = 'place-photos-private'
    and ((storage.foldername(name))[1] = auth.uid()::text
         or public._is_admin()
         or (exists (select 1 from public.follows f
                      where f.from_id = auth.uid()
                        and f.to_id::text =
                            (storage.foldername(name))[1]
                        and f.active)
             and exists (select 1 from public.follows f
                          where f.to_id = auth.uid()
                            and f.from_id::text =
                                (storage.foldername(name))[1]
                            and f.active))));
create policy tirada_place_private_insert on storage.objects
  for insert to authenticated with check (
    bucket_id = 'place-photos-private'
    and (storage.foldername(name))[1] = auth.uid()::text);
create policy tirada_place_private_update on storage.objects
  for update to authenticated
  using (bucket_id = 'place-photos-private'
         and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'place-photos-private'
         and (storage.foldername(name))[1] = auth.uid()::text);
create policy tirada_place_private_delete on storage.objects
  for delete to authenticated using (
    bucket_id = 'place-photos-private'
    and ((storage.foldername(name))[1] = auth.uid()::text
         or public._is_admin()));

-- ------------------------------------------------------------
-- SECTION 6: invite codes (crypto, expiry, rate limit)
-- Signatures are unchanged from 2.0.48, so the current
-- client keeps working: my_invite_code() -> text,
-- resolve_invite_code(p_code) -> uuid.
-- New codes: 20 uppercase hex chars from gen_random_bytes
-- (80 bits; client accepts ^[A-Za-z0-9_-]{10,64}$). Existing
-- short/expired/revoked codes are ROTATED on next
-- my_invite_code() call — old invite links stop working,
-- share the fresh link instead.
-- ------------------------------------------------------------
update public.invite_codes
   set expires_at = created_at + interval '90 days'
 where expires_at is null;

create table if not exists public.invite_resolve_attempts (
  id           bigint generated always as identity primary key,
  user_id      uuid not null,
  attempted_at timestamptz not null default now(),
  success      boolean not null default false
);
alter table public.invite_resolve_attempts
  enable row level security;
revoke all on public.invite_resolve_attempts
  from public, anon, authenticated;
-- No policies: only the definer RPC below writes/reads it.
create index if not exists invite_resolve_attempts_user_idx
  on public.invite_resolve_attempts (user_id, attempted_at desc);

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
      -- Code collision with another user: draw again.
      null;
    end;
  end loop;
end $$;
revoke all on function public.my_invite_code() from public, anon;
grant execute on function public.my_invite_code() to authenticated;

-- Revoke own code (next my_invite_code() mints a fresh one).
create or replace function public.revoke_my_invite_code()
returns void language plpgsql security definer
set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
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
  -- Rate limit: max 20 resolves per user per hour. The
  -- attempt row is written before the check; if we raise,
  -- only this attempt rolls back, the previous 20 stay and
  -- keep the limit engaged until the window slides past.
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
  if v_owner is null or v_owner = v_uid then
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
-- SECTION 7: old public DM media — REPORT ONLY, never delete
-- DM photo/voice sent before the private chat-media bucket
-- may sit in the PUBLIC stickers bucket as
-- <uid>/chat-<ts>.jpg / <uid>/chat-voice-<ts>.m4a (general
-- chat media uses the same names, so the report can include
-- general-chat files too — review the count in the app
-- before confirming). Deletion happens ONLY through the
-- Storage API from the app admin panel (2.0.49 button):
-- storage.from('stickers').remove(paths). Direct DELETE on
-- storage.objects is forbidden by Supabase and is not used
-- anywhere in this file.
-- ------------------------------------------------------------
create or replace function public.public_dm_media_report()
returns table (path text, created_at timestamptz, size bigint)
language plpgsql security definer
set search_path = public, storage as $$
begin
  perform public.assert_admin();
  return query
    select o.name,
           o.created_at,
           case when o.metadata->>'size' ~ '^[0-9]+$'
                then (o.metadata->>'size')::bigint end
      from storage.objects o
     where o.bucket_id = 'stickers'
       and o.name ~* '(^|/)chat-(voice-)?[^/]*\.(jpg|jpeg|png|webp|m4a|aac|ogg)$'
     order by o.created_at;
end $$;
revoke all on function public.public_dm_media_report()
  from public, anon;
grant execute on function public.public_dm_media_report()
  to authenticated;

-- 2.0.48 shipped cleanup_public_dm_media(true) deleting from
-- storage.objects directly. Redefined: NEVER deletes, with
-- any argument; returns the same report shape as before so
-- old owner notes still run, plus a notice pointing at the
-- Storage API route.
create or replace function public.cleanup_public_dm_media(
  p_execute boolean default false)
returns table (object_name text, action text)
language plpgsql security definer
set search_path = public, storage as $$
begin
  perform public.assert_admin();
  raise notice 'cleanup_public_dm_media no longer deletes. '
    'Use the app admin panel (Storage API remove) fed by '
    'public_dm_media_report(). p_execute=% ignored.', p_execute;
  return query
    select r.path, 'report_only_use_storage_api'
      from public.public_dm_media_report() r;
end $$;
revoke all on function public.cleanup_public_dm_media(boolean)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- SECTION 8: guards — ban, word filter, validation, limits
-- ------------------------------------------------------------

-- Ban guard: banned_until > now blocks INSERT and UPDATE.
-- Actor is the CALLER (auth.uid()) when present, so a
-- recipient marking a banned sender's ping as seen, or a
-- user reporting a banned author's photo, is not blocked;
-- for service-role writes (auth.uid() null) the row's own
-- actor column is checked. profiles is included so a banned
-- user cannot rename/re-avatar or save stats; admin writes
-- pass because the caller is the (unbanned) admin.
create or replace function public.ban_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  j jsonb := to_jsonb(new);
  actor uuid;
begin
  -- Owner in the SQL editor / service role must always be
  -- able to unban or fix rows by hand.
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
    'user_stickers','saved_routes','ready_routes']
  loop
    if to_regclass('public.' || t) is not null then
      execute format(
        'drop trigger if exists aaa_ban_guard on public.%I', t);
      execute format(
        'create trigger aaa_ban_guard before insert or update '
        'on public.%I for each row '
        'execute function public.ban_guard()', t);
    else
      raise notice 'ban_guard: table % absent, skipped', t;
    end if;
  end loop;
end $$;

-- Word filter (list + matching as 2.0.46/47; re-asserted).
-- Now also on UPDATE, but an update that does not change
-- the text passes (marking seen / counters must not fail
-- on a pre-filter legacy message).
create or replace function public._word_blocked(p_text text)
returns boolean language plpgsql security definer
set search_path = public as $$
declare t text; squashed text; w text;
begin
  t := ' ' || regexp_replace(
    translate(lower(coalesce(p_text, '')), '@013$', 'aoies'),
    '[^a-zа-яёіїєґ0-9֐-׿]+', ' ', 'g') || ' ';
  squashed := replace(t, ' ', '');
  if t ~ ' (niggers?|niggas?|faggots?|kikes?|retards?|retarded|пидор[а-яё]*|пидорас[а-яё]*|ниггер[а-яё]*|жид|хач|чурк[а-яё]*|даун|הומו|כושי[א-ת]*|ערבוש[א-ת]*|מפגר[א-ת]*) '
     or squashed ~ '(nigger|nigga|faggot|kike|retard|пидор|пидорас|ниггер|чурка|ערבוש|מפגר)' then
    return true;
  end if;
  if to_regclass('public.banned_words') is not null then
    for w in select lower(word) from public.banned_words
              where active and btrim(word) <> '' loop
      w := replace(replace(replace(w, '\', '\\'), '%', '\%'),
                   '_', '\_');
      if t like '% ' || w || ' %'
         or (length(w) >= 5
             and squashed like '%' || w || '%') then
        return true;
      end if;
    end loop;
  end if;
  return false;
end $$;
revoke all on function public._word_blocked(text)
  from public, anon, authenticated;

create or replace function public.word_filter_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  if tg_op = 'UPDATE'
     and new.text is not distinct from old.text then
    return new;
  end if;
  if coalesce(new.text,'') like 'img:%'
     or coalesce(new.text,'') like 'voc:%'
     or coalesce(new.text,'') like 'stk:%' then
    return new;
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
     and new.place_name is not distinct from old.place_name then
    return new;
  end if;
  if coalesce(new.place_name,'') like 'img:%'
     or coalesce(new.place_name,'') like 'voc:%'
     or coalesce(new.place_name,'') like 'stk:%'
     or coalesce(new.place_name,'') like 'report:%'
     or coalesce(new.sticker,'') = 'k:system' then
    return new;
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
-- Reviews are user text too (vibe:/me_too: markers pass the
-- filter; they contain no banned words).
drop trigger if exists place_reviews_words on public.place_reviews;
create trigger place_reviews_words before insert or update
  on public.place_reviews
  for each row execute function public.word_filter_guard();

-- Chat rate limit + length (as 2.0.46; re-asserted).
do $$ begin
  alter table public.chat_messages
    add constraint chat_messages_text_len
    check (char_length(text) <= 2000);
exception when duplicate_object then null;
          when check_violation then
  raise notice 'chat_messages_text_len skipped: existing '
    'rows over 2000 chars';
end $$;

create or replace function public.chat_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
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

-- Pings (DM/invites/chat dual-write) rate limit: generous
-- enough for invite fan-out to a friends list, stops DM spam
-- loops. 60 inserts/minute per sender.
create or replace function public.pings_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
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

-- place_photos.reports: non-admin update may ONLY bump the
-- counter by exactly 1 and change nothing else. Admin and
-- service-role (auth.uid() null) writes pass untouched, so
-- admin hide/restore keeps working.
create or replace function public.place_photos_reports_guard()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  v_reporters int;
begin
  if auth.uid() is null or public._is_admin() then
    return new;
  end if;
  if (to_jsonb(new) - 'reports') is distinct from
     (to_jsonb(old) - 'reports')
     or coalesce(new.reports, 0) <> coalesce(old.reports, 0) + 1
  then
    raise exception 'place_photos: only reports +1 allowed';
  end if;
  -- Anti-inflation: the counter may lead the distinct
  -- reporter count by at most 1 (client bumps the counter
  -- just before filing its report row), so one account
  -- looping this update cannot auto-hide a photo alone.
  select count(distinct reporter_id) into v_reporters
    from public.reports
   where kind = 'photo' and ref = old.id::text;
  if new.reports > v_reporters + 1 then
    raise exception 'place_photos: reports counter cap';
  end if;
  return new;
end $$;
revoke all on function public.place_photos_reports_guard()
  from public, anon, authenticated;
drop trigger if exists place_photos_reports_guard
  on public.place_photos;
create trigger place_photos_reports_guard before update
  on public.place_photos
  for each row
  execute function public.place_photos_reports_guard();

-- reports / feedback validation. Check constraints are added
-- only if existing rows already satisfy them (otherwise a
-- notice, never a failed migration); the insert policies in
-- section 4 + rate-limit triggers below enforce the rules
-- for new rows either way. Client values (main.dart):
-- reports.kind in profile|chat|photo|review|note,
-- reports.reason in spam|harassment|sexual|other,
-- feedback.type in bug|fix|add.
do $$
begin
  begin
    alter table public.reports
      add constraint reports_kind_check
      check (kind in ('profile','chat','photo','review','note'));
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'reports_kind_check skipped: legacy kinds exist';
  end;
  begin
    alter table public.reports
      add constraint reports_reason_check
      check (reason in ('spam','harassment','sexual','other'));
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'reports_reason_check skipped: legacy reasons exist';
  end;
  begin
    alter table public.reports
      add constraint reports_no_self
      check (target_id is null or target_id <> reporter_id);
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'reports_no_self skipped: legacy self-reports exist';
  end;
  begin
    alter table public.reports
      add constraint reports_ref_len
      check (char_length(coalesce(ref, '')) <= 200);
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'reports_ref_len skipped: long legacy refs exist';
  end;
  begin
    alter table public.feedback
      add constraint feedback_type_check
      check (type in ('bug','fix','add'));
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'feedback_type_check skipped: legacy types exist';
  end;
  begin
    alter table public.feedback
      add constraint feedback_text_len
      check (char_length(btrim(coalesce(text, '')))
             between 1 and 2000);
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'feedback_text_len skipped: legacy rows exist';
  end;
  begin
    alter table public.place_photos
      add constraint place_photos_visibility_check
      check (visibility in ('public','friends'));
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'place_photos_visibility_check skipped: '
      'legacy visibility values exist';
  end;
  begin
    alter table public.pings
      add constraint pings_kind_check
      check (kind in (
        'hi','sticker','invite','invite_route','invite_friend',
        'invite_accepted','invite_declined','msg','chat','react',
        'follow','unfollow','deal','deal_off','loc_share',
        'report','system','anonka','anonka_ok','route'));
  exception when duplicate_object then null;
            when check_violation then
    raise notice 'pings_kind_check skipped: legacy kinds exist '
      '(client encoding keeps working either way)';
  end;
end $$;

create or replace function public.reports_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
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

create or replace function public.feedback_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
begin
  if new.user_id is not null
     and (select count(*) from public.feedback
           where user_id = new.user_id
             and created_at > now() - interval '1 hour') >= 10
  then
    raise exception 'rate limit: max 10 feedback/hour';
  end if;
  return new;
end $$;
revoke all on function public.feedback_rate_limit()
  from public, anon, authenticated;
drop trigger if exists feedback_rate on public.feedback;
create trigger feedback_rate before insert on public.feedback
  for each row execute function public.feedback_rate_limit();

-- ------------------------------------------------------------
-- SECTION 9: core RPCs re-asserted with audit fixes
-- ------------------------------------------------------------

-- locations_approx: 2.0.47 body (mode + mutual follows via
-- follows table + 2h loc_share + blocks) PLUS: locations
-- older than 24 h are not shown to others (stale ghost pins),
-- a banned viewer sees only themself, and a banned user's
-- location is hidden from others. Signature unchanged.
create or replace function public.locations_approx()
returns table (user_id uuid, lat double precision,
               lng double precision, updated_at timestamptz)
language sql security definer set search_path = public as $$
  select pl.user_id,
    case when e.exact then pl.lat
         else round(pl.lat::numeric,2)::double precision end,
    case when e.exact then pl.lng
         else round(pl.lng::numeric,2)::double precision end,
    pl.updated_at
  from public.profile_locations pl
  join public.profiles p on p.id = pl.user_id
  cross join lateral (
    select (
      pl.user_id = auth.uid()
      or (coalesce(p.mode,'visible') = 'visible' and (
        (exists (select 1 from public.follows f
                 where f.from_id = auth.uid()
                   and f.to_id = pl.user_id and f.active)
         and exists (select 1 from public.follows f
                 where f.from_id = pl.user_id
                   and f.to_id = auth.uid() and f.active))
        or exists (select 1 from public.pings s
                   where s.from_id = pl.user_id
                     and s.to_id = auth.uid()
                     and (s.kind = 'loc_share'
                          or s.sticker like 'k:loc_share%')
                     and s.created_at > now() - interval '2 hours')
      ))) as exact
  ) e
  where (
      pl.user_id = auth.uid()
      or (
        coalesce(p.mode,'visible') <> 'offline'
        -- freshness: no stale pins for other people
        and pl.updated_at > now() - interval '24 hours'
        -- banned users are not shown on the map
        and (p.banned_until is null or p.banned_until <= now())
        -- banned viewer sees nobody but themself
        and not exists (
          select 1 from public.profiles v
           where v.id = auth.uid()
             and v.banned_until is not null
             and v.banned_until > now())
      ))
    and not exists (
      select 1 from public.blocks b
      where (b.blocker_id = auth.uid() and b.blocked_id = pl.user_id)
         or (b.blocked_id = auth.uid() and b.blocker_id = pl.user_id));
$$;
revoke all on function public.locations_approx() from public, anon;
grant execute on function public.locations_approx() to authenticated;

-- set_consent (as 2.0.46).
create or replace function public.set_consent()
returns void language plpgsql security definer
set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  update public.profiles
     set accepted_terms_at = coalesce(accepted_terms_at, now()),
         age16_confirmed = true
   where id = auth.uid();
end $$;
revoke all on function public.set_consent() from public, anon;
grant execute on function public.set_consent() to authenticated;

-- report_counts (as 2.0.46): weighted auto-hide counts only,
-- never reporter identities.
create or replace function public.report_counts()
returns table (target_id uuid, ref text, reporters bigint)
language sql security definer set search_path = public as $$
  select r.target_id, r.ref, count(distinct r.reporter_id)
  from public.reports r
  join auth.users u on u.id = r.reporter_id
  where r.status = 'new' and r.kind <> 'profile'
    and (u.created_at < now() - interval '1 day'
         or (select count(*) from public.chat_messages cm
             where cm.from_id = r.reporter_id) > 5)
  group by r.target_id, r.ref
  having count(distinct r.reporter_id) >= 3;
$$;
revoke all on function public.report_counts() from public, anon;
grant execute on function public.report_counts() to authenticated;

-- save_stats_capped: 2.0.46/47 body (whitelist, per-call and
-- daily caps, streak handling) PLUS an advisory lock +
-- row lock so parallel calls cannot race the daily budget,
-- and streak/bestStreak growth caps (+7 per call; streak
-- growth also counts into the daily gain budget, so looping
-- the RPC cannot inflate a streak in one day).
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
  streak_v int; streak_old int; best_v int; best_old int;
  places_old jsonb; places_new jsonb;
  deal_old text; deal_new text;
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  if p_stats is null or jsonb_typeof(p_stats) <> 'object' then
    return jsonb_build_object('saved', false,
                              'limit_reached', false);
  end if;
  -- Serialize concurrent saves for this user (transaction
  -- scoped; released on commit/rollback automatically).
  perform pg_advisory_xact_lock(
    hashtext('tirada_stats'), hashtext(auth.uid()::text));
  select stats, case when stats_day = today
                     then stats_day_gain else 0 end
    into old, day_gain
    from public.profiles where id = auth.uid()
    for update;
  if not found then
    return jsonb_build_object('saved', false,
                              'limit_reached', false,
                              'error', 'profile_not_found');
  end if;
  old := coalesce(old, '{}'::jsonb);
  day_gain := coalesce(day_gain, 0);
  -- Monotonic XP counters: per-call growth cap, never decrease.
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
  -- streak: may DECREASE (broken series resets to 0); growth
  -- capped at +7 per call and charged to the daily budget
  -- (10/day of streak), so RPC looping cannot farm it.
  -- bestStreak: monotonic, growth capped at +7 per call.
  streak_old := least(greatest(public._stats_int(old,'streak'),0),
                      3650);
  streak_v := least(greatest(public._stats_int(p_stats,'streak'),0),
                    streak_old + 7, 3650);
  gain := gain + greatest(0, streak_v - streak_old) * 10;
  best_old := least(greatest(public._stats_int(old,'bestStreak'),0),
                    3650);
  best_v := greatest(best_old,
    least(greatest(public._stats_int(p_stats,'bestStreak'),
                   streak_v),
          best_old + 7, 3650));
  result := jsonb_set(result, array['streak'], to_jsonb(streak_v));
  result := jsonb_set(result, array['bestStreak'],
                      to_jsonb(best_v));
  old_result := jsonb_set(old_result, array['streak'],
                          to_jsonb(streak_old));
  old_result := jsonb_set(old_result, array['bestStreak'],
                          to_jsonb(best_old));
  -- places: validated string list, growth cap +50 per call.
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
  -- lastDealDay: ISO date string only, not in the future.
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
    -- Budget exhausted: XP counters keep old values, but a
    -- streak reset / deal day still lands so it is not lost.
    -- A streak INCREASE does not land past the budget.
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
         stats_day = today, stats_day_gain = day_gain + gain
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

-- Account deletion (2.0.47 shared logic + newer tables).
-- Storage files are NOT deleted here: the app removes own
-- <uid>/ files via the Storage API first (all buckets incl.
-- place-photos-private), then calls delete_account().
create or replace function public._delete_user_data(p_uid uuid)
returns void language plpgsql security definer
set search_path = public as $$
begin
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
grant execute on function public.delete_account() to authenticated;

-- ------------------------------------------------------------
-- SECTION 10: admin RPC fixes (2.0.47 functions, hardened)
-- Only these two are redefined; the rest of the admin panel
-- RPCs from 2.0.47 keep their bodies and get their grants
-- re-asserted dynamically in section 12.
-- ------------------------------------------------------------

-- LIKE-wildcard hole closed: the old
--   sticker like '%|' || p_id
-- let p_id='%' match every ping. Exact suffix match instead.
create or replace function public.admin_delete_message(
  p_id text, p_reason text default null)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare n1 int; n2 int;
begin
  perform public.assert_admin();
  if p_id is null or btrim(p_id) = '' then
    raise exception 'message id required';
  end if;
  delete from public.chat_messages
   where id::text = p_id or client_id = p_id;
  get diagnostics n1 = row_count;
  delete from public.pings
   where id::text = p_id
      or right(coalesce(sticker, ''), length(p_id) + 1)
         = '|' || p_id;
  get diagnostics n2 = row_count;
  if n1 + n2 = 0 then raise exception 'message not found'; end if;
  perform public._admin_log('delete_message', p_id,
    'chat_message', p_reason,
    jsonb_build_object('chat_rows', n1, 'ping_rows', n2));
  return jsonb_build_object('ok', true, 'deleted', n1 + n2);
end $$;
revoke all on function public.admin_delete_message(text, text)
  from public, anon;
grant execute on function public.admin_delete_message(text, text)
  to authenticated;

-- Key allowlist + TYPE validation: maintenance/feature_* must
-- be JSON booleans, min_version a "x.y.z" string. The old
-- version accepted any jsonb for any feature_* key.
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
-- SECTION 11: indexes, uniqueness, retention
-- Plain CREATE INDEX (transaction-safe). Two dedupes run
-- first so the unique indexes cannot fail on legacy rows:
-- device_tokens keeps the freshest row per token (a token
-- registered to two accounts is exactly the hijack case),
-- photo_reactions keeps one row per (photo, user).
-- ------------------------------------------------------------
do $$
declare n int;
begin
  delete from public.device_tokens d
   using public.device_tokens k
   where d.token = k.token
     and (coalesce(d.updated_at, '-infinity'::timestamptz)
          < coalesce(k.updated_at, '-infinity'::timestamptz)
          or (coalesce(d.updated_at, '-infinity'::timestamptz)
              = coalesce(k.updated_at, '-infinity'::timestamptz)
              and d.ctid < k.ctid));
  get diagnostics n = row_count;
  if n > 0 then
    raise notice 'device_tokens: removed % duplicate-token rows', n;
  end if;
  delete from public.photo_reactions d
   using public.photo_reactions k
   where d.photo_id = k.photo_id
     and d.user_id = k.user_id
     and d.ctid < k.ctid;
  get diagnostics n = row_count;
  if n > 0 then
    raise notice 'photo_reactions: removed % duplicate rows', n;
  end if;
end $$;

do $$
declare n int;
begin
  delete from public.invite_codes d
   using public.invite_codes k
   where d.user_id = k.user_id
     and (d.created_at < k.created_at
          or (d.created_at = k.created_at and d.ctid < k.ctid));
  get diagnostics n = row_count;
  if n > 0 then
    raise notice 'invite_codes: removed % duplicate-user rows', n;
  end if;
end $$;
create unique index if not exists invite_codes_user_unique_idx
  on public.invite_codes (user_id);
create unique index if not exists device_tokens_token_unique_idx
  on public.device_tokens (token);
create unique index if not exists photo_reactions_photo_user_idx
  on public.photo_reactions (photo_id, user_id);

-- Unique nickname (guarded, as 2.0.46/47).
do $$
begin
  if exists (select 1 from public.profiles
              where name is not null and btrim(name) <> ''
              group by lower(name) having count(*) > 1) then
    raise notice 'profiles: duplicate lower(name) values exist; '
      'unique index NOT created. Rename duplicates, re-run file.';
  else
    create unique index if not exists profiles_name_lower_unique_idx
      on public.profiles (lower(name));
  end if;
end $$;

create index if not exists pings_from_to_created_idx
  on public.pings (from_id, to_id, created_at desc);
create index if not exists pings_to_created_idx
  on public.pings (to_id, created_at desc);
create index if not exists pings_kind_created_idx
  on public.pings (kind, created_at desc);
create index if not exists chat_messages_from_created_idx
  on public.chat_messages (from_id, created_at desc);
create index if not exists chat_messages_created_idx
  on public.chat_messages (created_at desc);
create index if not exists reports_status_created_idx
  on public.reports (status, created_at desc);
create index if not exists reports_reporter_created_idx
  on public.reports (reporter_id, created_at desc);
create index if not exists profile_locations_updated_idx
  on public.profile_locations (updated_at);
create index if not exists place_photos_place_idx
  on public.place_photos (place_id, created_at desc);
create index if not exists place_reviews_place_idx
  on public.place_reviews (place_id, created_at desc);
create index if not exists device_tokens_user_idx
  on public.device_tokens (user_id);
create index if not exists photo_reactions_photo_idx
  on public.photo_reactions (photo_id);
create index if not exists user_stickers_owner_idx
  on public.user_stickers (owner_id, created_at desc);
create index if not exists blocks_blocked_idx
  on public.blocks (blocked_id);
create index if not exists follows_to_active_idx
  on public.follows (to_id) where active;
create index if not exists follows_from_active_idx
  on public.follows (from_id) where active;
create index if not exists admin_log_created_idx
  on public.admin_log (created_at desc);
create index if not exists feedback_created_idx
  on public.feedback (created_at desc);

-- Retention: owner/cron only (revoked from authenticated).
-- Every delete is guarded so a missing table/column can
-- never break the whole cleanup.
create or replace function public.cleanup_old_data()
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  n int;
  out jsonb := '{}'::jsonb;
begin
  begin
    delete from public.profile_locations
     where updated_at < now() - interval '7 days';
    get diagnostics n = row_count;
    out := out || jsonb_build_object('profile_locations', n);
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

-- 2.0.48 name kept working (owner/cron only).
create or replace function public.cleanup_stale_locations()
returns int language plpgsql security definer
set search_path = public as $$
declare n int;
begin
  delete from public.profile_locations
   where updated_at < now() - interval '7 days';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.cleanup_stale_locations()
  from public, anon, authenticated;

-- Owner: schedule daily IF pg_cron is enabled (free, in-DB).
-- Uncomment only after checking: select * from pg_extension
-- where extname = 'pg_cron';
-- select cron.schedule('tirada-cleanup-old-data', '23 4 * * *',
--   $$select public.cleanup_old_data()$$);

-- ------------------------------------------------------------
-- SECTION 12: function grants sweep + record version
-- admin_* : no anon/public; authenticated may call, every
--   one asserts is_admin inside (2.0.47 bodies + section 10).
-- _* internal helpers: nobody via API, EXCEPT _is_admin and
--   _block_between_me which RLS policies must execute.
-- Public RPCs: authenticated only, never anon.
-- ------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig, p.proname
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and (p.proname like 'admin\_%'
            or p.proname like '\_%'
            or p.proname in (
              'assert_admin','ban_guard','word_filter_guard',
              'word_filter_guard_pings','chat_rate_limit','pings_rate_limit',
              'reports_rate_limit','feedback_rate_limit',
              'place_photos_reports_guard',
              'cleanup_old_data','cleanup_stale_locations',
              'cleanup_public_dm_media','public_dm_media_report',
              'my_invite_code','revoke_my_invite_code',
              'resolve_invite_code','locations_approx',
              'save_stats_capped','set_consent','delete_account',
              'report_counts','admin_badge'))
  loop
    execute format('revoke all on function %s from public, anon',
                   r.sig);
    if r.proname like 'admin\_%'
       or r.proname in (
         'assert_admin','public_dm_media_report',
         'my_invite_code','revoke_my_invite_code',
         'resolve_invite_code','locations_approx',
         'save_stats_capped','set_consent','delete_account',
         'report_counts','admin_badge') then
      execute format('grant execute on function %s to authenticated',
                     r.sig);
    elsif r.proname = '_is_admin' then
      execute format(
        'grant execute on function %s to anon, authenticated',
        r.sig);
    elsif r.proname = '_block_between_me' then
      execute format('grant execute on function %s to authenticated',
                     r.sig);
    else
      execute format(
        'revoke all on function %s from authenticated', r.sig);
    end if;
  end loop;
end $$;

insert into public.schema_migrations (version)
values ('2.0.49')
on conflict (version) do nothing;

commit;

-- ============================================================
-- SECTION 13: verification (read-only; run after commit)
-- Expect: policies = the section 4/5 set only; buckets:
-- avatars/stickers/place-photos public=true, chat-media and
-- place-photos-private public=false; admins = 1;
-- tables_without_rls = 0 rows; schema_migrations has 2.0.49.
-- ============================================================
select schemaname, tablename, policyname, cmd, roles
  from pg_policies
 where schemaname in ('public', 'storage')
 order by schemaname, tablename, policyname;

select id, public, file_size_limit, allowed_mime_types
  from storage.buckets
 where id in ('avatars','stickers','place-photos',
              'chat-media','place-photos-private')
 order by id;

select count(*) as admins from public.profiles where is_admin;

select tablename as tables_without_rls
  from pg_tables
 where schemaname = 'public' and not rowsecurity;

select version, applied_at from public.schema_migrations
 order by applied_at;

-- Then, owner steps outside SQL:
--   1) redeploy Edge Function send-fcm;
--   2) test with 2 accounts (DM media, general chat, map,
--      friends photo mutual/non-mutual, invite link, report,
--      block, admin panel, delete account);
--   3) in the app admin panel, review public DM media count
--      and delete via Storage API if the list looks right;
--   4) share a FRESH invite link (old short codes rotated).
