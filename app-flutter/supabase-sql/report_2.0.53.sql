-- ============================================================
-- TiradA anon 2.0.53 — OWNER SQL (Supabase SQL editor).
-- Audit: TiradA-2.0.52-report-6-ru (2026-12-20), K4/K6/K7 +
-- "Важно"/"Мелочи" SQL items.
--
-- RUN ORDER (strict, ONE maintenance window, see README.md
-- and OWNER-CHECKLIST-2.0.53.md — the single plan):
--   backup + restore check
--   -> report_2.0.49.sql -> report_2.0.50.sql
--   -> report_2.0.51.sql -> report_2.0.52.sql -> THIS FILE
--   -> verification dump -> two-account test
--   -> only then client 2.0.53 to everyone -> min_version.
-- Do NOT ship the client before the chain, and do NOT raise
-- min_version before the client is published.
--
-- One transaction, idempotent: re-running THIS file is safe
-- (data migration inserts nothing twice; policies/grants are
-- re-asserted). Re-running any OLDER file after it is NOT.
-- The guard aborts unless 2.0.52 is recorded in
-- schema_migrations. Run the WHOLE file in one go (it uses
-- pg_temp helpers); do not run it in pieces.
--
-- ADMIN: only prydmn7@gmail.com (is_admin flag AND that auth
-- email; nickname never grants admin). Verification RAISES
-- (whole file rolls back) if admins <> 1 or the one admin is
-- not that email — no more "success with a notice" at 0.
--
-- What this file does:
--   K4  friendships -> follows data migration: accepted
--       legacy friendships become mutual follows (both
--       directions, no duplicates). Legacy column names are
--       detected via information_schema (requester_id /
--       addressee_id / user_id / friend_id / status / state
--       and close variants). Absent table = explicit notice;
--       present-but-unrecognised shape = verification RAISE
--       with instructions, never a silent skip.
--       events/votes/push_subscriptions/user_stickers:
--       own-row tightening, data is NOT deleted.
--   K6  legacy tightening is one DO block PER TABLE: one
--       table's error cannot roll back the others, and the
--       final verification checks policies + grants and
--       RAISES if anything is still open. All grants of
--       anon/authenticated/PUBLIC are revoked first,
--       including TRUNCATE/REFERENCES/TRIGGER and
--       column-level grants, then the minimum is granted.
--   K7  friendships: separate select/insert/update/delete
--       policies. Insert only as requester=auth.uid() with
--       status 'pending'; update only by the addressee and
--       only from 'pending' to accepted/rejected; delete by
--       a participant. Column grants: insert(requester,
--       addressee[, status]), update(status) only.
--       Self-accept is impossible.
--   locations_approx(): self + MUTUAL follows only. Ghost
--       (and offline) users are excluded entirely — no more
--       rounded pin for every signed-in user. The loc_share
--       ping path is removed; admin emergency lookup stays
--       the separate audited RPC (now capped 5/day).
--   app_settings: authenticated reads ONLY public keys
--       (telegram_link, min_version, maintenance,
--       terms_version, feature_* — the keys the client and
--       admin_set_setting actually use); admin reads/writes
--       all; anon gets nothing. Secrets must still never be
--       stored there.
--   delete_account(): legacy tables cleaned dynamically
--       (friendships/events/votes/push_subscriptions/
--       user_stickers + an FK sweep over every public table
--       referencing profiles/auth.users), so a legacy FK
--       cannot refuse the deletion where avoidable.
--   daily_drops: hardcoded service-account UUID removed;
--       public read stays (guests see the daily block),
--       write = admin only (service_role pipeline bypasses
--       RLS and keeps working; a pipeline running as the old
--       hardcoded user must switch to service_role/admin).
--   Storage buckets: limits restored to the strict 2.0.49
--       levels (avatars/stickers 2 MiB, place-photos/
--       chat-media/place-photos-private 4 MiB; gif/audio
--       only where 2.0.49 allowed them — stickers/chat-media).
--   save_stats_capped(): unknown stats keys are preserved
--       (merge): old unknown keys survive, new scalar
--       unknown keys from the client are kept (bounded).
--   Retention: cleanup_old_data(p_dry_run boolean default
--       TRUE) — calling it with no argument only COUNTS.
--       Deletion needs cleanup_old_data(false) explicitly
--       and is capped per table per run. pg_cron, if already
--       enabled, is rescheduled to the explicit false call;
--       review a dry-run output before relying on it.
--   Feedback anon: no more single global cap. Per-
--       fingerprint cap (new feedback.fingerprint column the
--       client may send; otherwise a salted hash of the
--       PostgREST x-forwarded-for header, raw IP never
--       stored). Only requests with neither fingerprint nor
--       IP header share a last-resort bucket.
--   Verification (inside the transaction, before commit):
--       legacy policies/grants, bucket limits, admins = 1
--       and it is prydmn7@gmail.com, friendships self-accept
--       policy shape, follows count after migration.
--       Post-commit read-only evidence queries follow.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Order guard + prerequisites
-- ------------------------------------------------------------
do $$
declare t text;
begin
  if to_regclass('public.schema_migrations') is null then
    raise exception
      'order guard: public.schema_migrations missing. Run the '
      'chain report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql '
      '-> 2.0.52.sql first (one maintenance window).';
  end if;
  if not exists (select 1 from public.schema_migrations
                  where version = '2.0.52') then
    raise exception
      'order guard: 2.0.52 not recorded in schema_migrations. '
      'Run report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql '
      '-> 2.0.52.sql first (one maintenance window).';
  end if;
  foreach t in array array[
    'profiles','app_settings','follows','profile_locations',
    'feedback','blocks']
  loop
    if to_regclass('public.' || t) is null then
      raise exception 'order guard: table public.% missing; '
        'base schema (2.0.49-2.0.52) not applied', t;
    end if;
  end loop;
end $$;

-- Migration-time helpers (pg_temp: gone at session end, never
-- part of the app schema). Column detection is dynamic
-- because the legacy prod shape was never dumped (report K4).
create or replace function pg_temp.col_of(
  p_table text, p_candidates text[])
returns text language sql stable as $$
  select column_name
    from information_schema.columns
   where table_schema = 'public' and table_name = p_table
     and column_name = any (p_candidates)
   order by array_position(p_candidates, column_name)
   limit 1;
$$;

create or replace function pg_temp.col_type(
  p_table text, p_column text)
returns text language sql stable as $$
  select data_type
    from information_schema.columns
   where table_schema = 'public' and table_name = p_table
     and column_name = p_column;
$$;

-- Drop every policy on a table + revoke every grant of
-- PUBLIC/anon/authenticated, table-level (incl. TRUNCATE /
-- REFERENCES / TRIGGER, which bypass RLS) and column-level
-- (a table-level revoke does not drop column grants).
create or replace function pg_temp.close_table(p_table text)
returns void language plpgsql as $$
declare pol record; c record;
begin
  execute format(
    'alter table public.%I enable row level security', p_table);
  for pol in
    select policyname from pg_policies
     where schemaname = 'public' and tablename = p_table
  loop
    execute format('drop policy if exists %I on public.%I',
                   pol.policyname, p_table);
  end loop;
  execute format(
    'revoke all on public.%I from public, anon, authenticated',
    p_table);
  for c in
    select column_name from information_schema.columns
     where table_schema = 'public' and table_name = p_table
  loop
    execute format(
      'revoke select (%I), insert (%I), update (%I), '
      'references (%I) on public.%I '
      'from public, anon, authenticated',
      c.column_name, c.column_name, c.column_name,
      c.column_name, p_table);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 1. Admin = prydmn7@gmail.com only (re-asserted)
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

-- ------------------------------------------------------------
-- 2. K4: friendships -> follows data migration
-- Accepted legacy friendships become mutual follows (both
-- directions). Dynamic columns; no duplicates (PK conflict =
-- already there, left as-is incl. a deliberate unfollow).
-- Rows pointing at deleted profiles are skipped and counted.
-- ------------------------------------------------------------
do $$
declare
  v_req text; v_addr text; v_status text; v_stype text;
  v_accepted_pred text;
  n_accepted bigint := 0; n_inserted bigint := 0;
  n_pairs bigint := 0; n_follows bigint := 0;
begin
  if to_regclass('public.friendships') is null then
    raise notice 'K4: public.friendships absent — nothing to '
      'migrate (fresh schema). follows count checked in '
      'verification.';
    return;
  end if;
  v_req := pg_temp.col_of('friendships', array[
    'requester_id','from_id','sender_id','initiator_id',
    'from_user_id','requester','user_id']);
  v_addr := pg_temp.col_of('friendships', array[
    'addressee_id','to_id','recipient_id','receiver_id',
    'friend_id','target_id','to_user_id','addressee']);
  v_status := pg_temp.col_of('friendships', array[
    'status','state','friendship_status']);
  if v_req is null or v_addr is null or v_req = v_addr then
    raise notice 'K4 WARNING: friendships exists but party '
      'columns not recognised (requester=%, addressee=%). '
      'NO rows migrated. Verification will RAISE: dump the '
      'shape (information_schema.columns for friendships), '
      'extend the candidate lists in section 2/3, re-run.',
      coalesce(v_req, '<none>'), coalesce(v_addr, '<none>');
    return;
  end if;
  if v_status is null then
    -- No status column: every row is a friendship row.
    v_accepted_pred := 'true';
    raise notice 'K4: friendships has no status/state column; '
      'treating every row as an accepted friendship.';
  else
    v_stype := pg_temp.col_type('friendships', v_status);
    if v_stype = 'boolean' then
      v_accepted_pred := format('coalesce(%I, false)', v_status);
    else
      v_accepted_pred := format(
        'lower(btrim(%I::text)) in (''accepted'',''approved'','
        '''confirmed'',''active'',''friends'',''friend'')',
        v_status);
    end if;
  end if;
  execute format(
    'select count(*) from public.friendships where %s',
    v_accepted_pred) into n_accepted;
  -- Both directions, only where both profiles still exist
  -- (follows FKs point at profiles), never self-pairs.
  execute format($q$
    insert into public.follows (from_id, to_id, active)
    select a, b, true from (
      select nullif(%I::text, '')::uuid as a,
             nullif(%I::text, '')::uuid as b
        from public.friendships where %s
      union
      select nullif(%I::text, '')::uuid,
             nullif(%I::text, '')::uuid
        from public.friendships where %s
    ) pairs
    where a is not null and b is not null and a <> b
      and exists (select 1 from public.profiles p
                   where p.id = pairs.a)
      and exists (select 1 from public.profiles p
                   where p.id = pairs.b)
    on conflict (from_id, to_id) do nothing
  $q$, v_req, v_addr, v_accepted_pred,
       v_addr, v_req, v_accepted_pred);
  get diagnostics n_inserted = row_count;
  execute format($q$
    select count(*) from (
      select distinct
        least(nullif(%I::text,'')::uuid,
              nullif(%I::text,'')::uuid) as lo,
        greatest(nullif(%I::text,'')::uuid,
                 nullif(%I::text,'')::uuid) as hi
        from public.friendships where %s
    ) s where lo is not null and hi is not null and lo <> hi
  $q$, v_req, v_addr, v_req, v_addr, v_accepted_pred)
    into n_pairs;
  select count(*) into n_follows from public.follows;
  raise notice 'K4: friendships columns requester=% '
    'addressee=% status=%; accepted rows=%, distinct '
    'pairs=%, follows rows inserted now=%, follows total '
    'after=% (pairs whose profile is gone were skipped; '
    'already-present follows incl. inactive were kept).',
    v_req, v_addr, coalesce(v_status, '<none>'),
    n_accepted, n_pairs, n_inserted, n_follows;
exception when others then
  raise notice 'K4 WARNING: friendships->follows migration '
    'failed (%). Nothing was silently dropped: verification '
    're-checks accepted pairs against follows and RAISES if '
    'any pair is missing.', sqlerrm;
end $$;

-- ------------------------------------------------------------
-- 3. K6/K7: legacy tightening, ONE DO BLOCK PER TABLE.
-- A failure in one block is a notice, not a rollback of the
-- others; section 12 verification then proves the result
-- and RAISES if any legacy table is still open. Data in
-- these tables is never deleted here.
-- ------------------------------------------------------------

-- 3a. friendships: separate policies, self-accept impossible.
do $$
declare
  v_req text; v_addr text; v_status text; v_stype text;
  v_pending text; v_decided text;
begin
  if to_regclass('public.friendships') is null then
    raise notice 'K6: friendships absent, skipped.';
    return;
  end if;
  v_req := pg_temp.col_of('friendships', array[
    'requester_id','from_id','sender_id','initiator_id',
    'from_user_id','requester','user_id']);
  v_addr := pg_temp.col_of('friendships', array[
    'addressee_id','to_id','recipient_id','receiver_id',
    'friend_id','target_id','to_user_id','addressee']);
  v_status := pg_temp.col_of('friendships', array[
    'status','state','friendship_status']);
  perform pg_temp.close_table('friendships');
  if v_req is null or v_addr is null or v_req = v_addr then
    raise notice 'K6 WARNING: friendships party columns not '
      'recognised; table left CLOSED (RLS on, no policies, '
      'no grants). Verification will RAISE until the shape '
      'is known — see section 2 notice.';
    return;
  end if;
  -- Read own rows; delete as a participant. Insert/update
  -- only through the column grants below.
  execute 'grant select, delete on public.friendships '
          'to authenticated';
  execute format(
    'create policy friendships_select_participant '
    'on public.friendships for select to authenticated '
    'using (%I = auth.uid() or %I = auth.uid())',
    v_req, v_addr);
  execute format(
    'create policy friendships_delete_participant '
    'on public.friendships for delete to authenticated '
    'using (%I = auth.uid() or %I = auth.uid())',
    v_req, v_addr);
  if v_status is null then
    -- No status to transition: insert as requester only,
    -- no update path at all.
    execute format(
      'grant insert (%I, %I) on public.friendships '
      'to authenticated', v_req, v_addr);
    execute format(
      'create policy friendships_insert_requester '
      'on public.friendships for insert to authenticated '
      'with check (%I = auth.uid() and %I <> %I)',
      v_req, v_req, v_addr);
    raise notice 'K7: friendships has no status column; '
      'insert=requester only, no update policy.';
    return;
  end if;
  v_stype := pg_temp.col_type('friendships', v_status);
  if v_stype = 'boolean' then
    v_pending := format('coalesce(%I, false) = false', v_status);
    v_decided := format('%I = true', v_status);
  else
    -- Canonical lifecycle. The current client no longer
    -- writes friendships (follows replaced it); legacy rows
    -- with other status words stay readable/deletable but
    -- cannot be transitioned through the API.
    v_pending := format('%I = ''pending''', v_status);
    v_decided := format(
      '%I in (''accepted'',''rejected'',''declined'')',
      v_status);
  end if;
  execute format(
    'grant insert (%I, %I, %I) on public.friendships '
    'to authenticated', v_req, v_addr, v_status);
  -- ONLY the status column may ever be updated, and only
  -- by the addressee, only out of 'pending'. The requester
  -- has no update policy: self-accept is impossible, and
  -- inserting a ready-made accepted row is impossible too.
  execute format(
    'grant update (%I) on public.friendships '
    'to authenticated', v_status);
  execute format(
    'create policy friendships_insert_requester '
    'on public.friendships for insert to authenticated '
    'with check (%I = auth.uid() and %I <> %I and %s)',
    v_req, v_req, v_addr, v_pending);
  execute format(
    'create policy friendships_update_addressee '
    'on public.friendships for update to authenticated '
    'using (%I = auth.uid() and %s) '
    'with check (%I = auth.uid() and %s)',
    v_addr, v_pending, v_addr, v_decided);
  raise notice 'K7: friendships policies rebuilt '
    '(requester=%, addressee=%, status=%).',
    v_req, v_addr, v_status;
exception when others then
  raise notice 'K6 WARNING: friendships tightening failed '
    '(%); verification will RAISE if it is still open.',
    sqlerrm;
end $$;

-- 3b. events: own-row only (was read-all in 2.0.52). The
-- client does not read events; data is kept, admin can read.
do $$
declare v_owner text;
begin
  if to_regclass('public.events') is null then
    raise notice 'K6: events absent, skipped.';
    return;
  end if;
  v_owner := pg_temp.col_of('events', array[
    'user_id','owner_id','created_by','author_id',
    'creator_id','host_id','organizer_id']);
  perform pg_temp.close_table('events');
  if v_owner is null then
    execute 'grant select on public.events to authenticated';
    execute 'create policy events_select_admin '
            'on public.events for select to authenticated '
            'using (public._is_admin())';
    raise notice 'K6 WARNING: events owner column not '
      'recognised; left admin-read-only, no writes, data '
      'kept. Dump its columns and extend section 3b if the '
      'app ever needs it.';
    return;
  end if;
  execute 'grant select, insert, update, delete '
          'on public.events to authenticated';
  execute format(
    'create policy events_select_own on public.events '
    'for select to authenticated '
    'using (%I = auth.uid() or public._is_admin())', v_owner);
  execute format(
    'create policy events_insert_own on public.events '
    'for insert to authenticated '
    'with check (%I = auth.uid())', v_owner);
  execute format(
    'create policy events_update_own on public.events '
    'for update to authenticated '
    'using (%I = auth.uid()) with check (%I = auth.uid())',
    v_owner, v_owner);
  execute format(
    'create policy events_delete_own on public.events '
    'for delete to authenticated '
    'using (%I = auth.uid() or public._is_admin())', v_owner);
  raise notice 'K6: events own-row via %.', v_owner;
exception when others then
  raise notice 'K6 WARNING: events tightening failed (%); '
    'verification will RAISE if it is still open.', sqlerrm;
end $$;

-- 3c. votes: own rows only.
do $$
declare v_owner text;
begin
  if to_regclass('public.votes') is null then
    raise notice 'K6: votes absent, skipped.';
    return;
  end if;
  v_owner := pg_temp.col_of('votes', array[
    'user_id','voter_id','owner_id','created_by']);
  perform pg_temp.close_table('votes');
  if v_owner is null then
    raise notice 'K6 WARNING: votes owner column not '
      'recognised; left CLOSED (no policies/grants), data '
      'kept. Dump its columns and extend section 3c.';
    return;
  end if;
  execute 'grant select, insert, delete on public.votes '
          'to authenticated';
  execute format(
    'create policy votes_select_own on public.votes '
    'for select to authenticated using (%I = auth.uid())',
    v_owner);
  execute format(
    'create policy votes_insert_own on public.votes '
    'for insert to authenticated '
    'with check (%I = auth.uid())', v_owner);
  execute format(
    'create policy votes_delete_own on public.votes '
    'for delete to authenticated using (%I = auth.uid())',
    v_owner);
  raise notice 'K6: votes own-row via %.', v_owner;
exception when others then
  raise notice 'K6 WARNING: votes tightening failed (%); '
    'verification will RAISE if it is still open.', sqlerrm;
end $$;

-- 3d. push_subscriptions: own rows only (endpoint secrets
-- must never be listable by other users).
do $$
declare v_owner text;
begin
  if to_regclass('public.push_subscriptions') is null then
    raise notice 'K6: push_subscriptions absent, skipped.';
    return;
  end if;
  v_owner := pg_temp.col_of('push_subscriptions', array[
    'user_id','owner_id','created_by']);
  perform pg_temp.close_table('push_subscriptions');
  if v_owner is null then
    raise notice 'K6 WARNING: push_subscriptions owner '
      'column not recognised; left CLOSED (no '
      'policies/grants), data kept. Dump its columns and '
      'extend section 3d.';
    return;
  end if;
  execute 'grant select, insert, update, delete '
          'on public.push_subscriptions to authenticated';
  execute format(
    'create policy push_subs_select_own '
    'on public.push_subscriptions for select '
    'to authenticated using (%I = auth.uid())', v_owner);
  execute format(
    'create policy push_subs_insert_own '
    'on public.push_subscriptions for insert '
    'to authenticated with check (%I = auth.uid())', v_owner);
  execute format(
    'create policy push_subs_update_own '
    'on public.push_subscriptions for update '
    'to authenticated using (%I = auth.uid()) '
    'with check (%I = auth.uid())', v_owner, v_owner);
  execute format(
    'create policy push_subs_delete_own '
    'on public.push_subscriptions for delete '
    'to authenticated using (%I = auth.uid())', v_owner);
  raise notice 'K6: push_subscriptions own-row via %.',
    v_owner;
exception when others then
  raise notice 'K6 WARNING: push_subscriptions tightening '
    'failed (%); verification will RAISE if it is still '
    'open.', sqlerrm;
end $$;

-- 3e. user_stickers: own rows only. 2.0.49 shape is
-- owner_id; 2.0.52 assumed user_id, which is exactly the
-- kind of mismatch that rolled its whole 12b block back.
do $$
declare v_owner text;
begin
  if to_regclass('public.user_stickers') is null then
    raise notice 'K6: user_stickers absent, skipped.';
    return;
  end if;
  v_owner := pg_temp.col_of('user_stickers', array[
    'owner_id','user_id','created_by']);
  perform pg_temp.close_table('user_stickers');
  if v_owner is null then
    raise notice 'K6 WARNING: user_stickers owner column '
      'not recognised; left CLOSED (no policies/grants), '
      'data kept. Dump its columns and extend section 3e.';
    return;
  end if;
  execute 'grant select, insert, delete '
          'on public.user_stickers to authenticated';
  execute format(
    'create policy user_stickers_select_own '
    'on public.user_stickers for select to authenticated '
    'using (%I = auth.uid())', v_owner);
  execute format(
    'create policy user_stickers_insert_own '
    'on public.user_stickers for insert to authenticated '
    'with check (%I = auth.uid())', v_owner);
  execute format(
    'create policy user_stickers_delete_own '
    'on public.user_stickers for delete to authenticated '
    'using (%I = auth.uid())', v_owner);
  raise notice 'K6: user_stickers own-row via %.', v_owner;
exception when others then
  raise notice 'K6 WARNING: user_stickers tightening '
    'failed (%); verification will RAISE if it is still '
    'open.', sqlerrm;
end $$;

-- ------------------------------------------------------------
-- 4. locations_approx(): self + mutual follows ONLY.
-- Ghost/offline excluded entirely (no rounded pin for every
-- signed-in user, as 2.0.49 had). No loc_share ping path.
-- Exact coords only inside that mutual pair (and self);
-- freshness 24 h, banned target hidden, banned viewer sees
-- only themself, blocks honoured both ways. Admin exact
-- lookup stays admin_emergency_location() (section 10).
-- ------------------------------------------------------------
create or replace function public.locations_approx()
returns table (user_id uuid, lat double precision,
               lng double precision, updated_at timestamptz)
language sql security definer stable
set search_path = public as $$
  select pl.user_id, pl.lat, pl.lng, pl.updated_at
    from public.profile_locations pl
    join public.profiles p on p.id = pl.user_id
   where pl.user_id = auth.uid()
      or (
        -- mutual follows only, target visible (not ghost,
        -- not offline), fresh, not banned, viewer not banned
        coalesce(p.mode, 'visible') = 'visible'
        and pl.updated_at > now() - interval '24 hours'
        and (p.banned_until is null or p.banned_until <= now())
        and not public._is_banned_me()
        and exists (select 1 from public.follows f
                     where f.from_id = auth.uid()
                       and f.to_id = pl.user_id and f.active)
        and exists (select 1 from public.follows f
                     where f.from_id = pl.user_id
                       and f.to_id = auth.uid() and f.active)
        and not exists (
          select 1 from public.blocks b
           where (b.blocker_id = auth.uid()
                  and b.blocked_id = pl.user_id)
              or (b.blocked_id = auth.uid()
                  and b.blocker_id = pl.user_id))
      );
$$;
revoke all on function public.locations_approx()
  from public, anon;
grant execute on function public.locations_approx()
  to authenticated;

-- ------------------------------------------------------------
-- 5. app_settings: authenticated reads ONLY public keys.
-- Public = the keys the client actually reads
-- (telegram_link, maintenance, min_version) + terms_version
-- (consent screen) + feature_* flags admin_set_setting can
-- set. Admin reads/writes everything; anon nothing. Any
-- other key is invisible to non-admins — still never store
-- secrets here.
-- ------------------------------------------------------------
do $$
begin
  perform pg_temp.close_table('app_settings');
end $$;
grant select on public.app_settings to authenticated;
grant insert, update, delete on public.app_settings
  to authenticated;
create policy app_settings_read_public on public.app_settings
  for select to authenticated using (
    public._is_admin()
    or key in ('telegram_link', 'min_version', 'maintenance',
               'terms_version')
    or key like 'feature\_%');
create policy app_settings_admin_insert on public.app_settings
  for insert to authenticated with check (public._is_admin());
create policy app_settings_admin_update on public.app_settings
  for update to authenticated
  using (public._is_admin()) with check (public._is_admin());
create policy app_settings_admin_delete on public.app_settings
  for delete to authenticated using (public._is_admin());

-- Seed public keys if missing; never overwrite owner values
-- (in particular min_version is NOT reset here).
insert into public.app_settings (key, value) values
  ('telegram_link', '"https://t.me/anoncarmiel"'::jsonb),
  ('terms_version', '"2026-12-20"'::jsonb),
  ('maintenance', 'false'::jsonb),
  ('min_version', '"0.0.0"'::jsonb),
  ('feature_chat', 'true'::jsonb),
  ('feature_places', 'true'::jsonb),
  ('feature_friends', 'true'::jsonb)
on conflict (key) do nothing;

-- ------------------------------------------------------------
-- 6. daily_drops: hardcoded account removed. Public read
-- stays (guests see the daily block — daily_drops.sql);
-- write = admin only. A pipeline on service_role bypasses
-- RLS and is unaffected; a pipeline authenticating as the
-- old hardcoded user MUST switch to service_role or the
-- admin account before this runs (checklist).
-- ------------------------------------------------------------
create table if not exists public.daily_drops (
  day        date primary key,
  data       jsonb not null,
  created_at timestamptz not null default now()
);
do $$
begin
  perform pg_temp.close_table('daily_drops');
end $$;
grant select on public.daily_drops to anon, authenticated;
grant insert, update, delete on public.daily_drops
  to authenticated;
create policy daily_drops_select on public.daily_drops
  for select to anon, authenticated using (true);
create policy daily_drops_admin_insert on public.daily_drops
  for insert to authenticated with check (public._is_admin());
create policy daily_drops_admin_update on public.daily_drops
  for update to authenticated
  using (public._is_admin()) with check (public._is_admin());
create policy daily_drops_admin_delete on public.daily_drops
  for delete to authenticated using (public._is_admin());

-- ------------------------------------------------------------
-- 7. Storage buckets: back to strict 2.0.49 limits.
-- 2.0.52 loosened the public buckets to 10 MiB with
-- gif/audio everywhere; that is reverted. gif/audio remain
-- only where 2.0.49 allowed them (stickers general-chat
-- media, chat-media DM voice).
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
  ('place-photos-private', 'place-photos-private', false,
   4194304, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- ------------------------------------------------------------
-- 8. delete_account(): legacy tables cleaned dynamically.
-- 2.0.52 never touched friendships/events/votes/
-- push_subscriptions: rows either survived as traces or
-- their FK refused the whole deletion. Now: explicit
-- dynamic cleanup per known shape, then an FK sweep over
-- every public table referencing profiles/auth.users
-- (delete own rows; where that fails, null the column;
-- settings/config tables are only nulled, never row-deleted
-- by the sweep). Storage files are NOT deleted here —
-- Storage API only, as before (checklist).
-- ------------------------------------------------------------
create or replace function public._delete_user_data(p_uid uuid)
returns void language plpgsql security definer
set search_path = public as $$
declare
  r record; pass int; v_req text; v_addr text;
  -- table -> candidate owner columns (first existing wins)
  v_single constant text[][] := array[
    ['photo_reactions','user_id'],
    ['user_stickers','owner_id'], ['user_stickers','user_id'],
    ['place_photos','user_id'], ['place_reviews','user_id'],
    ['saved_routes','user_id'], ['ready_routes','user_id'],
    ['feedback','user_id'], ['invite_codes','user_id'],
    ['invite_resolve_attempts','user_id'],
    ['push_log','user_id'], ['device_tokens','user_id'],
    ['profile_locations','user_id'], ['reports','reporter_id'],
    ['reports','target_id'],
    ['votes','user_id'], ['votes','voter_id'],
    ['votes','owner_id'],
    ['push_subscriptions','user_id'],
    ['push_subscriptions','owner_id'],
    ['events','user_id'], ['events','owner_id'],
    ['events','created_by'], ['events','author_id'],
    ['events','creator_id'], ['events','host_id'],
    ['events','organizer_id'],
    ['chat_messages','from_id']];
  i int;
begin
  perform set_config('tirada.allow_delete', '1', true);
  -- Creator links are nulled, not row-deleted (content of
  -- other people must survive one account deletion).
  for r in select * from (values
      ('announcements','created_by'),
      ('admin_push_queue','created_by'),
      ('app_settings','updated_by'),
      ('banned_words','created_by'),
      ('reports','handled_by')) as t(tbl, col)
  loop
    if exists (select 1 from information_schema.columns
                where table_schema = 'public'
                  and table_name = r.tbl
                  and column_name = r.col) then
      begin
        execute format(
          'update public.%I set %I = null where %I = $1',
          r.tbl, r.col, r.col) using p_uid;
      exception when others then
        raise notice 'delete_account: null %.% failed (%)',
          r.tbl, r.col, sqlerrm;
      end;
    end if;
  end loop;
  -- Known own-row tables (legacy included), shape-checked.
  for i in 1 .. array_length(v_single, 1) loop
    if exists (select 1 from information_schema.columns
                where table_schema = 'public'
                  and table_name = v_single[i][1]
                  and column_name = v_single[i][2]) then
      begin
        execute format('delete from public.%I where %I = $1',
                       v_single[i][1], v_single[i][2])
          using p_uid;
      exception when others then
        raise notice 'delete_account: delete %.% failed (%)',
          v_single[i][1], v_single[i][2], sqlerrm;
      end;
    end if;
  end loop;
  -- Two-party tables.
  begin
    delete from public.follows
     where from_id = p_uid or to_id = p_uid;
  exception when others then
    raise notice 'delete_account: follows failed (%)', sqlerrm;
  end;
  begin
    delete from public.blocks
     where blocker_id = p_uid or blocked_id = p_uid;
  exception when others then
    raise notice 'delete_account: blocks failed (%)', sqlerrm;
  end;
  begin
    delete from public.pings
     where from_id = p_uid or to_id = p_uid;
  exception when others then
    raise notice 'delete_account: pings failed (%)', sqlerrm;
  end;
  -- friendships: dynamic party columns.
  if to_regclass('public.friendships') is not null then
    select column_name into v_req
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'friendships'
       and column_name = any (array[
         'requester_id','from_id','sender_id','initiator_id',
         'from_user_id','requester','user_id'])
     order by array_position(array[
         'requester_id','from_id','sender_id','initiator_id',
         'from_user_id','requester','user_id'], column_name)
     limit 1;
    select column_name into v_addr
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'friendships'
       and column_name = any (array[
         'addressee_id','to_id','recipient_id','receiver_id',
         'friend_id','target_id','to_user_id','addressee'])
     order by array_position(array[
         'addressee_id','to_id','recipient_id','receiver_id',
         'friend_id','target_id','to_user_id','addressee'],
         column_name)
     limit 1;
    if v_req is not null and v_addr is not null
       and v_req <> v_addr then
      begin
        execute format(
          'delete from public.friendships '
          'where %I = $1 or %I = $1', v_req, v_addr)
          using p_uid;
      exception when others then
        raise notice 'delete_account: friendships failed (%)',
          sqlerrm;
      end;
    end if;
  end if;
  -- FK sweep: anything else in public referencing profiles
  -- or auth.users. Three passes so inter-legacy FKs unwind.
  -- Config tables: null only, never delete their rows.
  for pass in 1 .. 3 loop
    for r in
      select distinct t.relname as tbl, a.attname as col
        from pg_constraint c
        join pg_class t on t.oid = c.conrelid
        join pg_namespace n on n.oid = t.relnamespace
        join unnest(c.conkey) as k(attnum) on true
        join pg_attribute a
          on a.attrelid = c.conrelid and a.attnum = k.attnum
       where c.contype = 'f' and n.nspname = 'public'
         and c.confrelid in (
           'public.profiles'::regclass, 'auth.users'::regclass)
         and t.relname <> 'profiles'
    loop
      begin
        if r.tbl in ('app_settings', 'daily_drops',
                     'schema_migrations', 'banned_words') then
          execute format(
            'update public.%I set %I = null where %I = $1',
            r.tbl, r.col, r.col) using p_uid;
        else
          execute format('delete from public.%I where %I = $1',
                         r.tbl, r.col) using p_uid;
        end if;
      exception when others then
        begin
          execute format(
            'update public.%I set %I = null where %I = $1',
            r.tbl, r.col, r.col) using p_uid;
        exception when others then
          if pass = 3 then
            raise notice 'delete_account: FK sweep %.% '
              'still failing (%)', r.tbl, r.col, sqlerrm;
          end if;
        end;
      end;
    end loop;
  end loop;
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

-- ------------------------------------------------------------
-- 9. save_stats_capped(): unknown keys preserved (merge).
-- 2.0.52 rebuilt stats from known keys only, silently
-- dropping anything else the client stored. Now: result
-- starts from the OLD stats (unknown server keys survive),
-- known counters are capped exactly as in 2.0.52, and new
-- unknown SCALAR keys from the client are merged in
-- (bounded: key <= 64 chars, string <= 128, number within
-- +-1e9, at most 50 such keys; objects/arrays under unknown
-- keys are not accepted, so stats cannot be bloated).
-- ------------------------------------------------------------
drop function if exists public.save_stats_capped(jsonb);
create function public.save_stats_capped(p_stats jsonb)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  old jsonb; result jsonb; old_result jsonb;
  unknown_new jsonb;
  k text; oldv int; newv int; v int; gain int := 0;
  day_gain int; today date := (now() at time zone 'utc')::date;
  daily_cap constant int := 2000;
  weights constant jsonb := '{"nights":30,"routes":40,"photos":25,
    "tasks":20,"questSteps":15,"quests":100,"votes":5,
    "aiXp":1}'::jsonb;
  known constant text[] := array['nights','routes','photos',
    'tasks','questSteps','quests','votes','aiXp','streak',
    'bestStreak','places','lastDealDay'];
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
  -- Unknown keys: keep old ones, merge bounded new scalars.
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb)
    into unknown_new
    from (select key, value from jsonb_each(p_stats)
           where not (key = any (known))
             and char_length(key) between 1 and 64
             and (jsonb_typeof(value) = 'boolean'
                  or (jsonb_typeof(value) = 'string'
                      and char_length(value #>> '{}') <= 128)
                  or (jsonb_typeof(value) = 'number'
                      and abs((value #>> '{}')::numeric)
                          <= 1000000000))
           limit 50) s;
  result := old || unknown_new;
  old_result := old;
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
  -- Streak anti-farm: unchanged from 2.0.52.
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
    -- Budget exhausted: counters keep old values (unknown
    -- keys still merge); a streak RESET / deal day lands,
    -- an increase does not.
    update public.profiles
       set stats = (old_result || unknown_new)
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
-- 10. Retention: dry-run by default.
-- cleanup_old_data() with no argument only COUNTS what
-- would be deleted; deletion requires the explicit
-- cleanup_old_data(false). Same deadlines as 2.0.52, plus a
-- per-table per-run cap so even the first real run cannot
-- mass-delete in one go (repeat runs drain the backlog).
-- Return shape: {"dry_run": bool, "counts": {...}}.
-- ------------------------------------------------------------
drop function if exists public.cleanup_old_data();
drop function if exists public.cleanup_old_data(boolean);
create function public.cleanup_old_data(
  p_dry_run boolean default true)
returns jsonb language plpgsql security definer
set search_path = public as $$
declare
  v_dry boolean := coalesce(p_dry_run, true);
  v_cap constant int := 10000;
  counts jsonb := '{}'::jsonb;
  r record; n bigint;
begin
  if not v_dry then
    perform set_config('tirada.allow_delete', '1', true);
  end if;
  for r in select * from (values
    ('profile_locations',
     'updated_at < now() - interval ''7 days'''),
    ('chat_messages',
     'created_at < now() - interval ''365 days'''),
    ('pings', 'created_at < now() - interval ''180 days'''),
    ('reports',
     'status <> ''new'' and coalesce(handled_at, created_at) '
     '< now() - interval ''365 days'''),
    ('feedback',
     'created_at < now() - interval ''365 days'''),
    ('admin_log',
     'created_at < now() - interval ''730 days'''),
    ('announcements',
     'not coalesce(active, false) '
     'and created_at < now() - interval ''365 days'''),
    ('invite_codes',
     '(expires_at is not null '
     ' and expires_at < now() - interval ''90 days'') '
     'or (revoked_at is not null '
     ' and revoked_at < now() - interval ''90 days'')'),
    ('daily_drops',
     'day < (now() at time zone ''utc'')::date - 90'),
    ('push_log', 'sent_at < now() - interval ''90 days'''),
    ('device_tokens',
     'updated_at < now() - interval ''180 days'''),
    ('invite_resolve_attempts',
     'attempted_at < now() - interval ''30 days'''),
    ('admin_push_queue',
     'status in (''sent'', ''error'') '
     'and created_at < now() - interval ''90 days''')
  ) as t(tbl, cond)
  loop
    if to_regclass('public.' || r.tbl) is null then
      continue;
    end if;
    begin
      if v_dry then
        execute format(
          'select count(*) from public.%I where %s',
          r.tbl, r.cond) into n;
      else
        execute format(
          'delete from public.%I where ctid in '
          '(select ctid from public.%I where %s limit %s)',
          r.tbl, r.tbl, r.cond, v_cap);
        get diagnostics n = row_count;
      end if;
      counts := counts || jsonb_build_object(r.tbl, n);
    exception when undefined_column then
      raise notice 'cleanup_old_data: %. shape differs, '
        'skipped', r.tbl;
    end;
  end loop;
  return jsonb_build_object('dry_run', v_dry,
                            'per_table_cap', v_cap,
                            'counts', counts);
end $$;
revoke all on function public.cleanup_old_data(boolean)
  from public, anon, authenticated;

-- pg_cron: only if already enabled. The job now calls the
-- EXPLICIT deleting form; owner reviews a dry-run first
-- (checklist) — if the counts look wrong, unschedule:
--   select cron.unschedule('tirada-cleanup-old-data');
do $$
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    begin
      perform cron.schedule(
        'tirada-cleanup-old-data', '23 4 * * *',
        'select public.cleanup_old_data(false)');
      raise notice 'pg_cron: tirada-cleanup-old-data '
        'scheduled daily 04:23 UTC as cleanup_old_data(false). '
        'Run select public.cleanup_old_data(); (dry-run) and '
        'review counts BEFORE the first scheduled run.';
    exception when others then
      raise notice 'pg_cron present but schedule failed (%); '
        'schedule cleanup_old_data(false) manually after a '
        'dry-run review', sqlerrm;
    end;
  else
    raise notice 'pg_cron not enabled: retention is manual. '
      'Dry-run: select public.cleanup_old_data(); '
      'Delete:  select public.cleanup_old_data(false);';
  end if;
end $$;

-- ------------------------------------------------------------
-- 11a. Emergency location: cap 30/day -> 5/day (one admin;
-- reason required and every lookup logged, as before).
-- ------------------------------------------------------------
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
  if v_day >= 5 then
    raise exception 'rate limit: max 5 emergency lookups/day';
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

-- ------------------------------------------------------------
-- 11b. Feedback anon: per-fingerprint cap, not global.
-- feedback.fingerprint is new: the client MAY send a stable
-- anonymous id; if it does not, the trigger derives one as
-- a salted hash of the PostgREST x-forwarded-for /
-- cf-connecting-ip header (raw IP is never stored). Only a
-- request with neither fingerprint nor IP header falls into
-- a shared last-resort bucket. Authenticated cap unchanged.
-- ------------------------------------------------------------
alter table public.feedback
  add column if not exists fingerprint text;
grant insert (fingerprint) on public.feedback
  to anon, authenticated;

drop policy if exists feedback_insert on public.feedback;
create policy feedback_insert on public.feedback
  for insert to anon, authenticated with check (
    (user_id is null or user_id = auth.uid())
    and type in ('bug', 'fix', 'add')
    and char_length(btrim(coalesce(text, ''))) between 1 and 2000
    and char_length(coalesce(lang, '')) <= 16
    and char_length(coalesce(fingerprint, '')) <= 128);

create or replace function public.feedback_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  v_fp text := nullif(btrim(coalesce(new.fingerprint, '')), '');
  v_headers jsonb;
  v_ip text;
begin
  if new.user_id is not null then
    perform pg_advisory_xact_lock(
      hashtext('tirada_feedback_rate'),
      hashtext(new.user_id::text));
    if (select count(*) from public.feedback
         where user_id = new.user_id
           and created_at > now() - interval '1 hour') >= 10 then
      raise exception 'rate limit: max 10 feedback/hour';
    end if;
    return new;
  end if;
  -- Anonymous: identify the sender as well as the DB can.
  if v_fp is null then
    begin
      v_headers := nullif(
        current_setting('request.headers', true), '')::jsonb;
    exception when others then
      v_headers := null;
    end;
    v_ip := nullif(btrim(split_part(coalesce(
      v_headers->>'x-forwarded-for',
      v_headers->>'cf-connecting-ip', ''), ',', 1)), '');
    if v_ip is not null then
      v_fp := 'ip:' || md5('tirada-feedback:' || v_ip);
    end if;
  end if;
  new.fingerprint := left(v_fp, 128);
  perform pg_advisory_xact_lock(
    hashtext('tirada_feedback_rate'),
    hashtext(coalesce(v_fp, 'anon-no-fingerprint')));
  if v_fp is not null then
    -- Per sender: one flooder cannot close guest feedback
    -- for everyone else.
    if (select count(*) from public.feedback
         where user_id is null and fingerprint = new.fingerprint
           and created_at > now() - interval '1 hour') >= 5 then
      raise exception 'rate limit: max 5 anon feedback/hour';
    end if;
    if (select count(*) from public.feedback
         where user_id is null and fingerprint = new.fingerprint
           and lower(btrim(text)) = lower(btrim(new.text))
           and created_at > now() - interval '1 hour') >= 3 then
      raise exception 'rate limit: duplicate anon feedback';
    end if;
  else
    -- No fingerprint and no IP header (direct DB access):
    -- shared bucket, duplicate-text cap still applies.
    if (select count(*) from public.feedback
         where user_id is null and fingerprint is null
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
-- 12. Record 2.0.53, then VERIFY inside the transaction.
-- Any RAISE below rolls the WHOLE file back — a half-closed
-- legacy table can no longer hide behind a notice.
-- ------------------------------------------------------------
insert into public.schema_migrations (version) values ('2.0.53')
on conflict (version) do nothing;

do $$
declare
  n int; t text; bad text;
  v_req text; v_addr text; v_status text; v_pred text;
  n_follows bigint; n_missing bigint;
begin
  -- Admins: exactly 1, and it is Yasha. RAISE at 0 (or >1).
  select count(*) into n from public.profiles where is_admin;
  if n <> 1 then
    raise exception 'verification: admins = % (expected '
      'exactly 1, prydmn7@gmail.com). If 0, that account has '
      'no profile row yet — create it, then re-run this file.',
      n;
  end if;
  if not exists (
    select 1 from public.profiles p
      join auth.users u on u.id = p.id
     where p.is_admin
       and lower(u.email) = 'prydmn7@gmail.com') then
    raise exception 'verification: the one admin is not '
      'prydmn7@gmail.com';
  end if;

  -- Legacy tables: RLS on, no anon/PUBLIC policy or grant,
  -- authenticated table grants within the allowed set
  -- (this also proves no TRUNCATE/REFERENCES/TRIGGER).
  foreach t in array array['friendships','events','votes',
      'push_subscriptions','user_stickers']
  loop
    if to_regclass('public.' || t) is null then
      raise notice 'verification: legacy % absent (ok).', t;
      continue;
    end if;
    if not exists (select 1 from pg_class c
                    join pg_namespace ns
                      on ns.oid = c.relnamespace
                   where ns.nspname = 'public'
                     and c.relname = t and c.relrowsecurity) then
      raise exception 'verification: RLS disabled on %', t;
    end if;
    select string_agg(policyname, ', ') into bad
      from pg_policies
     where schemaname = 'public' and tablename = t
       and (roles::text ilike '%anon%'
            or roles::text ilike '%public%');
    if bad is not null then
      raise exception 'verification: % has anon/public '
        'policies: %', t, bad;
    end if;
    select string_agg(grantee || ':' || privilege_type, ', ')
      into bad
      from information_schema.role_table_grants
     where table_schema = 'public' and table_name = t
       and grantee in ('anon', 'PUBLIC');
    if bad is not null then
      raise exception 'verification: % grants to anon/'
        'PUBLIC: %', t, bad;
    end if;
    select string_agg(grantee || ':' || column_name || ':'
                      || privilege_type, ', ')
      into bad
      from information_schema.role_column_grants
     where table_schema = 'public' and table_name = t
       and grantee in ('anon', 'PUBLIC');
    if bad is not null then
      raise exception 'verification: % column grants to '
        'anon/PUBLIC: %', t, bad;
    end if;
    select string_agg(privilege_type, ', ') into bad
      from information_schema.role_table_grants
     where table_schema = 'public' and table_name = t
       and grantee = 'authenticated'
       and privilege_type <> all (case t
         when 'friendships' then array['SELECT','DELETE']
         when 'events' then
           array['SELECT','INSERT','UPDATE','DELETE']
         when 'votes' then array['SELECT','INSERT','DELETE']
         when 'push_subscriptions' then
           array['SELECT','INSERT','UPDATE','DELETE']
         when 'user_stickers' then
           array['SELECT','INSERT','DELETE']
       end);
    if bad is not null then
      raise exception 'verification: % authenticated has '
        'excess table grants: %', t, bad;
    end if;
  end loop;

  -- Friendships self-accept shape + K4 completeness.
  if to_regclass('public.friendships') is not null then
    v_req := pg_temp.col_of('friendships', array[
      'requester_id','from_id','sender_id','initiator_id',
      'from_user_id','requester','user_id']);
    v_addr := pg_temp.col_of('friendships', array[
      'addressee_id','to_id','recipient_id','receiver_id',
      'friend_id','target_id','to_user_id','addressee']);
    v_status := pg_temp.col_of('friendships', array[
      'status','state','friendship_status']);
    if v_req is null or v_addr is null or v_req = v_addr then
      raise exception 'verification: friendships exists but '
        'party columns are not recognised (requester=%, '
        'addressee=%); migration + self-accept closure '
        'cannot be proven. Dump: select column_name, '
        'data_type from information_schema.columns where '
        'table_schema=''public'' and table_name='
        '''friendships''; then extend the candidate lists in '
        'sections 2/3a/12 and re-run this file.',
        coalesce(v_req, '<none>'), coalesce(v_addr, '<none>');
    end if;
    if exists (select 1 from pg_policies
                where schemaname = 'public'
                  and tablename = 'friendships'
                  and cmd = 'ALL') then
      raise exception 'verification: friendships still has '
        'a FOR ALL policy (self-accept risk)';
    end if;
    if not exists (select 1 from pg_policies
                    where schemaname = 'public'
                      and tablename = 'friendships'
                      and cmd = 'INSERT'
                      and with_check ilike '%' || v_req || '%'
                      and with_check ilike '%auth.uid()%') then
      raise exception 'verification: friendships insert '
        'policy missing or not requester-bound';
    end if;
    if v_status is not null then
      if not exists (select 1 from pg_policies
                      where schemaname = 'public'
                        and tablename = 'friendships'
                        and cmd = 'INSERT'
                        and (with_check ilike '%pending%'
                             or with_check ilike '%false%')) then
        raise exception 'verification: friendships insert '
          'does not force pending status';
      end if;
      if not exists (select 1 from pg_policies
                      where schemaname = 'public'
                        and tablename = 'friendships'
                        and cmd = 'UPDATE'
                        and qual ilike '%' || v_addr || '%'
                        and qual ilike '%auth.uid()%') then
        raise exception 'verification: friendships update '
          'policy missing or not addressee-bound '
          '(self-accept risk)';
      end if;
      select string_agg(column_name || ':' || privilege_type,
                        ', ')
        into bad
        from information_schema.role_column_grants
       where table_schema = 'public'
         and table_name = 'friendships'
         and grantee = 'authenticated'
         and ((privilege_type = 'INSERT'
               and column_name not in (v_req, v_addr, v_status))
              or (privilege_type = 'UPDATE'
                  and column_name <> v_status));
      if bad is not null then
        raise exception 'verification: friendships excess '
          'column grants: %', bad;
      end if;
    end if;
    -- Every accepted pair (both profiles alive) must exist
    -- in follows in BOTH directions after section 2.
    if v_status is null then
      v_pred := 'true';
    elsif pg_temp.col_type('friendships', v_status)
          = 'boolean' then
      v_pred := format('coalesce(%I, false)', v_status);
    else
      v_pred := format(
        'lower(btrim(%I::text)) in (''accepted'',''approved'','
        '''confirmed'',''active'',''friends'',''friend'')',
        v_status);
    end if;
    execute format($q$
      select count(*) from (
        select distinct
          nullif(%I::text,'')::uuid as a,
          nullif(%I::text,'')::uuid as b
          from public.friendships where %s
      ) pairs
      where a is not null and b is not null and a <> b
        and exists (select 1 from public.profiles p
                     where p.id = pairs.a)
        and exists (select 1 from public.profiles p
                     where p.id = pairs.b)
        and (not exists (select 1 from public.follows f
                          where f.from_id = pairs.a
                            and f.to_id = pairs.b)
             or not exists (select 1 from public.follows f
                             where f.from_id = pairs.b
                               and f.to_id = pairs.a))
    $q$, v_req, v_addr, v_pred) into n_missing;
    if n_missing > 0 then
      raise exception 'verification: % accepted friendships '
        'pairs are missing from follows after migration (K4 '
        'incomplete) — see section 2 notices', n_missing;
    end if;
  end if;
  select count(*) into n_follows from public.follows;
  raise notice 'verification: follows total after '
    'migration = %', n_follows;

  -- app_settings: anon nothing, read policy key-restricted.
  if has_table_privilege('anon', 'public.app_settings',
                         'select')
     or exists (select 1
                  from information_schema.role_column_grants
                 where table_schema = 'public'
                   and table_name = 'app_settings'
                   and grantee in ('anon', 'PUBLIC')) then
    raise exception 'verification: anon can read app_settings';
  end if;
  if not exists (select 1 from pg_policies
                  where schemaname = 'public'
                    and tablename = 'app_settings'
                    and cmd = 'SELECT'
                    and qual ilike '%telegram_link%') then
    raise exception 'verification: app_settings read policy '
      'is not restricted to public keys';
  end if;

  -- daily_drops: no hardcoded account UUID left in policies,
  -- write policies are admin-bound.
  select string_agg(policyname, ', ') into bad
    from pg_policies
   where schemaname = 'public' and tablename = 'daily_drops'
     and (coalesce(qual, '') || coalesce(with_check, ''))
         ~ '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
           '[0-9a-fA-F]{4}-[0-9a-fA-F]{12}';
  if bad is not null then
    raise exception 'verification: daily_drops still has '
      'hardcoded-UUID policies: %', bad;
  end if;
  if not exists (select 1 from pg_policies
                  where schemaname = 'public'
                    and tablename = 'daily_drops'
                    and cmd = 'INSERT'
                    and with_check ilike '%_is_admin%') then
    raise exception 'verification: daily_drops write is '
      'not admin-bound';
  end if;

  -- Buckets at strict 2.0.49 limits.
  select string_agg(id || '=' ||
                    coalesce(file_size_limit::text, 'null'),
                    ', ')
    into bad
    from storage.buckets
   where (id in ('avatars','stickers')
          and coalesce(file_size_limit, 0) <> 2097152)
      or (id in ('place-photos','chat-media',
                 'place-photos-private')
          and coalesce(file_size_limit, 0) <> 4194304);
  if bad is not null then
    raise exception 'verification: bucket limits not at '
      '2.0.49 levels: %', bad;
  end if;
  if (select count(*) from storage.buckets
       where id in ('avatars','stickers','place-photos',
                    'chat-media','place-photos-private')) <> 5
  then
    raise exception 'verification: expected 5 TiradA buckets';
  end if;
  select string_agg(id, ', ') into bad
    from storage.buckets
   where id in ('avatars','place-photos',
                'place-photos-private')
     and allowed_mime_types && array[
       'image/gif','audio/mpeg','audio/ogg','audio/mp4',
       'audio/aac','audio/x-m4a'];
  if bad is not null then
    raise exception 'verification: gif/audio allowed in '
      'image-only buckets: %', bad;
  end if;

  -- New objects present.
  if to_regprocedure('public.locations_approx()') is null
     or to_regprocedure('public.cleanup_old_data(boolean)')
        is null
     or not exists (select 1 from information_schema.columns
                     where table_schema = 'public'
                       and table_name = 'feedback'
                       and column_name = 'fingerprint') then
    raise exception 'verification: locations_approx / '
      'cleanup_old_data(boolean) / feedback.fingerprint '
      'missing';
  end if;
  raise notice 'verification: 2.0.53 checks passed '
    '(admins=1 prydmn7@gmail.com, legacy closed, buckets '
    'at 2.0.49 limits, follows=%)', n_follows;
end $$;

commit;

-- ============================================================
-- Evidence (read-only, after commit — save the output).
-- Expect: migrations ..2.0.53; one admin row
-- prydmn7@gmail.com; legacy policies own-row/participant
-- only, no anon grants, no TRUNCATE/REFERENCES/TRIGGER for
-- authenticated; buckets 2097152/2097152/4194304...;
-- app_settings anon=false; follows count as migrated.
-- ============================================================
select version, applied_at from public.schema_migrations
 order by applied_at, version;

select p.id, p.name, u.email
  from public.profiles p join auth.users u on u.id = p.id
 where p.is_admin;

select tablename, policyname, cmd, roles, qual, with_check
  from pg_policies
 where schemaname = 'public'
   and tablename in ('friendships', 'events', 'votes',
                     'push_subscriptions', 'user_stickers',
                     'app_settings', 'daily_drops', 'feedback')
 order by tablename, policyname;

select table_name, grantee, privilege_type
  from information_schema.role_table_grants
 where table_schema = 'public'
   and table_name in ('friendships', 'events', 'votes',
                      'push_subscriptions', 'user_stickers',
                      'app_settings', 'daily_drops')
   and grantee in ('anon', 'authenticated', 'PUBLIC')
 order by table_name, grantee, privilege_type;

select table_name, column_name, grantee, privilege_type
  from information_schema.role_column_grants
 where table_schema = 'public'
   and table_name in ('friendships', 'app_settings')
   and grantee in ('anon', 'authenticated', 'PUBLIC')
 order by table_name, column_name, privilege_type;

select id, public, file_size_limit, allowed_mime_types
  from storage.buckets
 where id in ('avatars', 'stickers', 'place-photos',
              'chat-media', 'place-photos-private')
 order by id;

select
  has_table_privilege('anon', 'public.app_settings',
                      'select') as anon_app_settings,
  has_table_privilege('authenticated', 'public.app_settings',
                      'select') as auth_app_settings,
  (select count(*) from public.follows) as follows_total,
  (select count(*) from public.follows where active)
    as follows_active;

select key, value from public.app_settings
 where key in ('telegram_link', 'min_version', 'maintenance',
               'terms_version')
    or key like 'feature\_%'
 order by key;

-- Retention first look (dry-run, deletes nothing):
select public.cleanup_old_data() as retention_dry_run;
