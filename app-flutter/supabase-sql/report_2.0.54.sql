-- ============================================================
-- TiradA anon 2.0.54 — OWNER SQL (Supabase SQL editor).
-- Audit: TiradA-2.0.53-report-7-ru + one-shot package
-- (2026-12-20), SQL items only. Client items (orange
-- gradient, song, CI, manifest) are NOT in this file; the
-- orange gradient and the song stay by owner decision
-- (Yasha), contrary to the audit — see
-- OWNER-CHECKLIST-2.0.54.md, "Решения владельца".
--
-- RUN ORDER (strict, ONE maintenance window, see README.md
-- and OWNER-CHECKLIST-2.0.54.md — the single plan):
--   preflight-2.0.54.sql (read-only, save the output)
--   -> backup + verified restore + copy of the files of
--      the 3 public buckets
--   -> report_2.0.49.sql -> report_2.0.50.sql
--   -> report_2.0.51.sql -> report_2.0.52.sql
--   -> report_2.0.53.sql -> THIS FILE
--   -> retention dry-run review -> evidence dump
--   -> two-account test
--   -> only then the window's client to everyone
--   -> min_version.
-- Do NOT ship the client before the chain, and do NOT raise
-- min_version before the client is published.
-- NOTE: 2.0.53 schedules the retention pg_cron job ACTIVE;
-- this file disables it again (section 5). Do not run the
-- window across 04:23 UTC, or disable/unschedule the job
-- right after 2.0.53, so it cannot fire before this file
-- and before the dry-run review.
--
-- One transaction, idempotent: re-running THIS file is safe
-- (policies/grants/functions/view are re-asserted, lat/lng
-- are re-zeroed). One deliberate side effect of a re-run:
-- the retention cron job is disabled again — re-enable it
-- after the dry-run review (section 5 comment). Re-running
-- any OLDER file after this one is NOT safe (README table):
-- 2.0.53 alone would re-activate the cron job, drop the IP
-- feedback cap and restore report-deleting delete_account.
-- The guard aborts unless 2.0.53 is recorded in
-- schema_migrations. Run the WHOLE file in one go (it uses
-- pg_temp helpers); do not run it in pieces.
--
-- ADMIN: only prydmn7@gmail.com (is_admin flag AND that auth
-- email; nickname never grants admin). Verification RAISES
-- (whole file rolls back) if admins <> 1 or the one admin
-- is not that email.
--
-- Owner decisions recorded here (2026-12-20, checklist):
--   * pending friend requests are NOT migrated to follows;
--     they disappear from the interface, users re-add.
--   * events are NOT a public catalogue any more
--     (own-row/admin only, as 2.0.53 set them).
--   * mode and is_admin stay visible in public_profiles to
--     every authenticated user — deliberately, for the
--     admin badge/pin. This is a decision, not an oversight.
--
-- What this file does:
--   1. profiles.lat/lng: idempotent zeroing + column grants
--      revoked, verification RAISES if any non-null exact
--      coordinate remains stored. Closes the hole where a
--      rolled-back section 12b of 2.0.52 left exact coords
--      stored (read was closed, storage was not). Columns
--      may be absent on a fresh schema — then a notice.
--      Exact location lives only in profile_locations
--      (mutual-only locations_approx(), admin emergency).
--   2. public_profiles: online is computed on the server
--      with freshness — online=true AND last_seen within
--      5 minutes; a stuck online=true no longer shows
--      "Сейчас в сети". last_seen itself is still NOT
--      exposed. New last_seen_bucket text: 'now' (<=5 min),
--      'hour' (<=1 h), 'today' (<=24 h), 'recent'
--      (<=30 days), else null. Ghost/offline masking is
--      exactly as in 2.0.52/2.0.53 (name/avatar/city/online
--      masked, bucket null; self and admin unmasked; an
--      admin profile is never masked). mode/is_admin stay
--      visible — owner decision above.
--   3. Anon feedback cap by fingerprint AND IP at the same
--      time: two independent caps, both enforced, so
--      rotating the fingerprint still hits the IP cap and
--      rotating the IP still hits the fingerprint cap.
--      IP source: PostgREST x-forwarded-for /
--      cf-connecting-ip header (the real client behind the
--      pooler), falling back to inet_client_addr(). Only a
--      salted hash is stored (new feedback.ip_hash column);
--      the raw IP is never stored, as in 2.0.53. Caps/hour:
--      fingerprint 5, IP 20 (shared NAT / school Wi-Fi must
--      not close guest feedback for everyone), duplicate
--      text 3 per fingerprint and 5 per IP. Authenticated
--      cap unchanged (10/hour). This is abuse friction, not
--      identity: a forwarded header can be spoofed where
--      the proxy does not overwrite it.
--   4. delete_account(): reports where the deleted user is
--      the TARGET are anonymised, not deleted — target_id
--      set null, target_deleted=true, target_deleted_at
--      stamped (new columns) — moderation evidence (kind /
--      ref / reason / status / admin_note) survives without
--      the identity link. Reports the user FILED
--      (reporter_id) are still deleted with the account.
--      The FK sweep can no longer delete a target report
--      either. Rest of the 2.0.53 cleanup is unchanged.
--   5. Retention pg_cron job is created/left DISABLED
--      (cron.alter_job active=false) until the owner has
--      reviewed a cleanup_old_data() dry-run. If pg_cron
--      is not enabled, nothing is created (manual
--      retention, as before). Enable command is in the
--      section 5 comment and the checklist.
--   6. Verification inside the transaction RAISES on:
--      admins <> 1 / wrong admin, stored lat/lng, lat/lng
--      column grants, public_profiles exposing last_seen
--      or missing last_seen_bucket/online/mode/is_admin,
--      missing feedback.ip_hash / trigger / inet_client_addr
--      in the trigger function, missing
--      reports.target_deleted, an ACTIVE retention cron
--      job. Post-commit read-only evidence queries follow.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Order guard + prerequisites (same shape as 2.0.53)
-- ------------------------------------------------------------
do $$
declare t text;
begin
  if to_regclass('public.schema_migrations') is null then
    raise exception
      'order guard: public.schema_migrations missing. Run the '
      'chain report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql '
      '-> 2.0.52.sql -> 2.0.53.sql first (one maintenance '
      'window, see OWNER-CHECKLIST-2.0.54.md).';
  end if;
  if not exists (select 1 from public.schema_migrations
                  where version = '2.0.53') then
    raise exception
      'order guard: 2.0.53 not recorded in schema_migrations. '
      'Run report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql '
      '-> 2.0.52.sql -> 2.0.53.sql first (one maintenance '
      'window, see OWNER-CHECKLIST-2.0.54.md).';
  end if;
  foreach t in array array['profiles','feedback','reports']
  loop
    if to_regclass('public.' || t) is null then
      raise exception 'order guard: table public.% missing; '
        'base schema (2.0.49-2.0.53) not applied', t;
    end if;
  end loop;
end $$;

-- Migration-time helpers (pg_temp: gone at session end, never
-- part of the app schema), as in 2.0.53.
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

create or replace function pg_temp.has_col(
  p_table text, p_column text)
returns boolean language sql stable as $$
  select exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = p_table
       and column_name = p_column);
$$;

-- ------------------------------------------------------------
-- 1. profiles.lat/lng: zero stored exact coordinates.
-- Legacy prod profiles carried lat/lng; 2.0.52 section 12b
-- zeroed them, but if that block rolled back the values
-- stayed stored. Here it is its own idempotent step and
-- section 6 RAISES if anything non-null survives. Column
-- grants are revoked again so no client can write them
-- back (insert/update grants from 2.0.49/2.0.52 never
-- included lat/lng; this also kills any legacy grant).
-- ------------------------------------------------------------
do $$
declare
  v_cols text[];
  v_set text;
  v_where text;
  n bigint := 0;
begin
  select array_agg(column_name order by column_name)
    into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'profiles'
     and column_name in ('lat', 'lng');
  if v_cols is null then
    raise notice 'lat/lng: profiles has no lat/lng columns '
      '(fresh schema) — nothing stored, nothing to zero.';
    return;
  end if;
  select string_agg(format('%I = null', c), ', '),
         string_agg(format('%I is not null', c), ' or ')
    into v_set, v_where
    from unnest(v_cols) as c;
  execute format(
    'revoke select (%s), insert (%s), update (%s), '
    'references (%s) on public.profiles '
    'from public, anon, authenticated',
    (select string_agg(quote_ident(c), ', ')
       from unnest(v_cols) as c),
    (select string_agg(quote_ident(c), ', ')
       from unnest(v_cols) as c),
    (select string_agg(quote_ident(c), ', ')
       from unnest(v_cols) as c),
    (select string_agg(quote_ident(c), ', ')
       from unnest(v_cols) as c));
  execute format(
    'update public.profiles set %s where %s', v_set, v_where);
  get diagnostics n = row_count;
  raise notice 'lat/lng: columns % present; % profile row(s) '
    'zeroed now (0 on a re-run is expected).', v_cols, n;
end $$;

-- ------------------------------------------------------------
-- 2. public_profiles: server-side online freshness +
-- last_seen_bucket, last_seen never exposed.
-- Masking predicate is byte-for-byte the 2.0.52/2.0.53 one:
-- ghost/offline others are masked (name/avatar/city null,
-- online false, bucket null); self, the admin viewer and
-- admin profiles are unmasked. mode and is_admin are NOT
-- masked — owner decision (admin badge/pin), see header.
-- online now also requires a fresh last_seen, for the self
-- row too (my_profile() still returns the raw own values).
-- Adding last_seen_bucket at the end keeps every existing
-- explicit-column select working.
-- ------------------------------------------------------------
drop view if exists public.public_profiles;
create view public.public_profiles as
  select
    p.id,
    case when masked then null else p.name end as name,
    case when masked then null else p.avatar end as avatar,
    case when masked then null else p.avatar_url end
      as avatar_url,
    p.mode,
    case when masked then null else p.city end as city,
    (not masked
     and coalesce(p.online, false)
     and p.last_seen > now() - interval '5 minutes')
      as online,
    p.is_admin,
    case
      when masked then null
      when p.last_seen is null then null
      when p.last_seen > now() - interval '5 minutes'
        then 'now'
      when p.last_seen > now() - interval '1 hour'
        then 'hour'
      when p.last_seen > now() - interval '24 hours'
        then 'today'
      when p.last_seen > now() - interval '30 days'
        then 'recent'
      else null
    end as last_seen_bucket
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

-- ------------------------------------------------------------
-- 3. Anon feedback: cap by fingerprint AND IP together.
-- 2.0.53 capped only the fingerprint, which an attacker
-- rotates. Now both caps are enforced on every anonymous
-- insert. The IP is taken from the PostgREST forwarded
-- header (inet_client_addr() alone is the pooler/PostgREST
-- address on Supabase, shared by everyone) with
-- inet_client_addr() as the fallback for direct DB access.
-- Only a salted hash is stored (feedback.ip_hash); the raw
-- IP is never stored. The trigger always overwrites
-- ip_hash, so a client cannot forge another sender's hash,
-- and no insert grant on the column is given.
-- ------------------------------------------------------------
alter table public.feedback
  add column if not exists fingerprint text,
  add column if not exists ip_hash text;
grant insert (fingerprint) on public.feedback
  to anon, authenticated;
revoke insert (ip_hash), update (ip_hash)
  on public.feedback from public, anon, authenticated;

create index if not exists feedback_anon_fp_created_idx
  on public.feedback (fingerprint, created_at desc)
  where user_id is null;
create index if not exists feedback_anon_ip_created_idx
  on public.feedback (ip_hash, created_at desc)
  where user_id is null;

-- Insert policy re-asserted as in 2.0.53 (ip_hash is not
-- client-writable, so it needs no policy clause).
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
  v_ip_hash text;
begin
  if new.user_id is not null then
    -- Authenticated: unchanged 2.0.53 cap; no IP hash kept.
    new.ip_hash := null;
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
  -- Anonymous: resolve the sender IP as well as the DB can.
  begin
    v_headers := nullif(
      current_setting('request.headers', true), '')::jsonb;
  exception when others then
    v_headers := null;
  end;
  v_ip := nullif(btrim(split_part(coalesce(
    v_headers->>'x-forwarded-for',
    v_headers->>'cf-connecting-ip', ''), ',', 1)), '');
  if v_ip is null then
    -- Direct DB connection (no PostgREST header): the TCP
    -- peer. Behind the Supabase pooler this is shared, which
    -- is exactly why the header above is tried first.
    v_ip := host(inet_client_addr());
  end if;
  if v_ip is not null then
    v_ip_hash := md5('tirada-feedback-ip:' || v_ip);
  end if;
  new.ip_hash := v_ip_hash;
  -- No client fingerprint: derive one from the IP, as in
  -- 2.0.53, so old clients keep a per-sender cap.
  if v_fp is null and v_ip is not null then
    v_fp := 'ip:' || md5('tirada-feedback:' || v_ip);
  end if;
  new.fingerprint := left(v_fp, 128);
  -- Lock both identities (fixed order: fingerprint, then
  -- IP) so concurrent inserts cannot race either cap.
  perform pg_advisory_xact_lock(
    hashtext('tirada_feedback_rate'),
    hashtext(coalesce(v_fp, 'anon-no-fingerprint')));
  if v_ip_hash is not null then
    perform pg_advisory_xact_lock(
      hashtext('tirada_feedback_rate_ip'),
      hashtext(v_ip_hash));
  end if;
  if v_fp is not null then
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
  end if;
  if v_ip_hash is not null then
    -- The cap fingerprint rotation cannot dodge. 20/hour,
    -- not 5: a school / shared NAT is many legit guests
    -- behind one IP and must not lose guest feedback.
    if (select count(*) from public.feedback
         where user_id is null and ip_hash = v_ip_hash
           and created_at > now() - interval '1 hour') >= 20 then
      raise exception
        'rate limit: max 20 anon feedback/hour per network';
    end if;
    if (select count(*) from public.feedback
         where user_id is null and ip_hash = v_ip_hash
           and lower(btrim(text)) = lower(btrim(new.text))
           and created_at > now() - interval '1 hour') >= 5 then
      raise exception 'rate limit: duplicate anon feedback';
    end if;
  end if;
  if v_fp is null and v_ip_hash is null then
    -- Neither fingerprint nor any IP (should not happen via
    -- PostgREST): shared last-resort bucket, as in 2.0.53.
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
-- 4. delete_account(): target reports are anonymised.
-- 2.0.53 deleted reports where the user was the target,
-- destroying moderation evidence with the account. Now the
-- identity link is cut (target_id = null) and the row is
-- flagged (target_deleted / target_deleted_at); kind, ref,
-- reason, status and admin_note stay for the admin. Note
-- ref/reason are free text the reporter wrote — they are
-- evidence and are kept as-is; the deleted user's id is
-- gone from the row. Reports the user filed (reporter_id)
-- are still deleted. Everything else is the 2.0.53
-- cleanup unchanged (legacy tables + FK sweep); the sweep
-- is taught never to row-delete a target report.
-- Storage files are NOT deleted here — Storage API only,
-- as before (checklist).
-- ------------------------------------------------------------
alter table public.reports
  add column if not exists target_deleted boolean
    not null default false,
  add column if not exists target_deleted_at timestamptz;
-- The flag columns are server-written only.
revoke insert (target_deleted, target_deleted_at),
       update (target_deleted, target_deleted_at)
  on public.reports from public, anon, authenticated;

create or replace function public._delete_user_data(p_uid uuid)
returns void language plpgsql security definer
set search_path = public as $$
declare
  r record; pass int; v_req text; v_addr text;
  -- table -> candidate owner columns (first existing wins).
  -- reports/target_id is deliberately NOT here any more:
  -- target reports are anonymised below, never deleted.
  v_single constant text[][] := array[
    ['photo_reactions','user_id'],
    ['user_stickers','owner_id'], ['user_stickers','user_id'],
    ['place_photos','user_id'], ['place_reviews','user_id'],
    ['saved_routes','user_id'], ['ready_routes','user_id'],
    ['feedback','user_id'], ['invite_codes','user_id'],
    ['invite_resolve_attempts','user_id'],
    ['push_log','user_id'], ['device_tokens','user_id'],
    ['profile_locations','user_id'], ['reports','reporter_id'],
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
  -- FIRST, before any deletion and before auth.users goes:
  -- anonymise reports about this user. Nulling target_id
  -- also disarms a legacy FK (cascade/restrict) on it.
  if to_regclass('public.reports') is not null
     and exists (select 1 from information_schema.columns
                  where table_schema = 'public'
                    and table_name = 'reports'
                    and column_name = 'target_id') then
    begin
      if exists (select 1 from information_schema.columns
                  where table_schema = 'public'
                    and table_name = 'reports'
                    and column_name = 'target_deleted') then
        update public.reports
           set target_id = null,
               target_deleted = true,
               target_deleted_at = now()
         where target_id = p_uid;
      else
        update public.reports
           set target_id = null
         where target_id = p_uid;
      end if;
    exception when others then
      raise notice 'delete_account: anonymise target reports '
        'failed (%)', sqlerrm;
    end;
  end if;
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
  -- reports: only reporter_id rows are deleted; any other
  -- reports column pointing at the user (target above all)
  -- is nulled/anonymised, never row-deleted, so evidence
  -- survives even a shape this file did not foresee.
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
        elsif r.tbl = 'reports' and r.col = 'target_id' then
          update public.reports
             set target_id = null,
                 target_deleted = true,
                 target_deleted_at = now()
           where target_id = p_uid;
        elsif r.tbl = 'reports' and r.col <> 'reporter_id' then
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
-- 5. Retention cron: created/left DISABLED until dry-run.
-- 2.0.53 scheduled tirada-cleanup-old-data ACTIVE, so the
-- first deleting run could fire before anyone read a
-- dry-run. Here the job is (re)scheduled with the same
-- command and then immediately disabled with
-- cron.alter_job(..., active := false). Re-running this
-- file disables it again — deliberate.
--
-- HOW TO ENABLE (owner, only after reviewing the dry-run):
--   select public.cleanup_old_data();  -- dry-run, counts
--   -- read the counts; if they look like sane retention:
--   select cron.alter_job(jobid, active := true)
--     from cron.job
--    where jobname = 'tirada-cleanup-old-data';
--   select jobname, schedule, active from cron.job
--    where jobname = 'tirada-cleanup-old-data';
-- To stop it again: same alter_job with active := false,
-- or select cron.unschedule('tirada-cleanup-old-data');
-- If pg_cron is not enabled, no job is created at all and
-- retention stays manual (dry-run / explicit false call).
-- ------------------------------------------------------------
do $$
declare v_jobid bigint;
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    begin
      execute 'select cron.schedule($1, $2, $3)'
        into v_jobid
        using 'tirada-cleanup-old-data', '23 4 * * *',
              'select public.cleanup_old_data(false)';
      execute 'select cron.alter_job($1, active := false)'
        using v_jobid;
      raise notice 'pg_cron: tirada-cleanup-old-data exists '
        'but is DISABLED (active=false). Review '
        'select public.cleanup_old_data(); (dry-run), then '
        'enable per the section 5 comment / checklist.';
    exception when others then
      raise notice 'pg_cron present but schedule/disable '
        'failed (%); retention stays manual until the owner '
        'schedules cleanup_old_data(false) after a dry-run '
        'review. Check for an active job by hand: '
        'select jobname, active from cron.job;', sqlerrm;
    end;
  else
    raise notice 'pg_cron not enabled: no retention job '
      'created. Dry-run: select public.cleanup_old_data(); '
      'Delete: select public.cleanup_old_data(false);';
  end if;
end $$;

-- ------------------------------------------------------------
-- 6. Record 2.0.54, then VERIFY inside the transaction.
-- Any RAISE below rolls the WHOLE file back.
-- ------------------------------------------------------------
insert into public.schema_migrations (version) values ('2.0.54')
on conflict (version) do nothing;

do $$
declare
  n int; bad text; v_cols text[]; v_where text;
  n_stored bigint; c text; v_active boolean;
begin
  -- Admins: exactly 1, and it is Yasha (as in 2.0.53).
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

  -- 1. No exact coordinates stored on profiles, and no
  -- client column grant can write/read them back.
  select array_agg(column_name order by column_name)
    into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'profiles'
     and column_name in ('lat', 'lng');
  if v_cols is not null then
    select string_agg(format('%I is not null', x), ' or ')
      into v_where from unnest(v_cols) as x;
    execute format(
      'select count(*) from public.profiles where %s',
      v_where) into n_stored;
    if n_stored > 0 then
      raise exception 'verification: % profile row(s) still '
        'store exact lat/lng after zeroing', n_stored;
    end if;
    foreach c in array v_cols loop
      if has_column_privilege('anon', 'public.profiles', c,
                              'select')
         or has_column_privilege('authenticated',
                                 'public.profiles', c,
                                 'select')
         or has_column_privilege('authenticated',
                                 'public.profiles', c,
                                 'insert')
         or has_column_privilege('authenticated',
                                 'public.profiles', c,
                                 'update') then
        raise exception 'verification: profiles.% is still '
          'readable/writable by anon/authenticated', c;
      end if;
    end loop;
  end if;

  -- 2. public_profiles shape: bucket + freshness inputs in,
  -- last_seen itself never out; mode/is_admin present by
  -- owner decision (admin badge).
  if pg_temp.has_col('public_profiles', 'last_seen') then
    raise exception 'verification: public_profiles exposes '
      'last_seen (must stay server-side; bucket only)';
  end if;
  foreach c in array array['id','name','avatar','avatar_url',
      'mode','city','online','is_admin','last_seen_bucket']
  loop
    if not pg_temp.has_col('public_profiles', c) then
      raise exception 'verification: public_profiles is '
        'missing column %', c;
    end if;
  end loop;
  if has_table_privilege('anon', 'public.public_profiles',
                         'select') then
    raise exception 'verification: anon can read '
      'public_profiles';
  end if;

  -- 3. Feedback IP cap objects.
  if not pg_temp.has_col('feedback', 'fingerprint')
     or not pg_temp.has_col('feedback', 'ip_hash') then
    raise exception 'verification: feedback.fingerprint / '
      'feedback.ip_hash missing';
  end if;
  if not exists (select 1 from pg_trigger
                  where tgname = 'feedback_rate'
                    and tgrelid = 'public.feedback'::regclass
                    and not tgisinternal) then
    raise exception 'verification: feedback_rate trigger '
      'missing on public.feedback';
  end if;
  if pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       not ilike '%inet_client_addr%' then
    raise exception 'verification: feedback_rate_limit() '
      'does not resolve the sender IP (inet_client_addr)';
  end if;

  -- 4. Target-report anonymisation objects.
  if not pg_temp.has_col('reports', 'target_deleted')
     or not pg_temp.has_col('reports', 'target_deleted_at') then
    raise exception 'verification: reports.target_deleted / '
      'target_deleted_at missing';
  end if;
  if pg_get_functiondef(
       'public._delete_user_data(uuid)'::regprocedure)
       not ilike '%target_deleted%' then
    raise exception 'verification: _delete_user_data() does '
      'not anonymise target reports';
  end if;

  -- 5. Retention cron must not be active. Absent job (no
  -- pg_cron, or scheduling failed with a notice above) is
  -- an acceptable manual-retention state; ACTIVE is not.
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    begin
      execute 'select active from cron.job '
              'where jobname = $1'
        into v_active using 'tirada-cleanup-old-data';
      if coalesce(v_active, false) then
        raise exception 'verification: retention cron job '
          'tirada-cleanup-old-data is ACTIVE before the '
          'dry-run review; disable it (cron.alter_job '
          'active := false) and re-run this file';
      end if;
    exception
      when raise_exception then raise;
      when others then
        raise notice 'verification: cron.job not readable '
          '(%); check by hand that tirada-cleanup-old-data '
          'is not active before the dry-run review', sqlerrm;
    end;
  end if;

  raise notice 'verification: 2.0.54 checks passed '
    '(admins=1 prydmn7@gmail.com, no stored lat/lng, '
    'public_profiles bucket without last_seen, feedback '
    'fingerprint+IP caps, target reports anonymised, '
    'retention cron not active)';
end $$;

commit;

-- ============================================================
-- Evidence (read-only, after commit — save the output).
-- Expect: migrations ..2.0.54; one admin row
-- prydmn7@gmail.com; public_profiles columns with
-- last_seen_bucket and NO last_seen; lat/lng stored count 0
-- (or columns absent); feedback ip_hash and reports
-- target_deleted present; retention cron absent or
-- active=false; retention dry-run counts to review BEFORE
-- enabling cron.
-- ============================================================
select version, applied_at from public.schema_migrations
 order by applied_at, version;

select p.id, p.name, u.email
  from public.profiles p join auth.users u on u.id = p.id
 where p.is_admin;

select column_name, data_type
  from information_schema.columns
 where table_schema = 'public'
   and table_name = 'public_profiles'
 order by ordinal_position;

select table_name, column_name, data_type
  from information_schema.columns
 where table_schema = 'public'
   and ((table_name = 'feedback'
         and column_name in ('fingerprint', 'ip_hash'))
     or (table_name = 'reports'
         and column_name in ('target_id', 'target_deleted',
                             'target_deleted_at'))
     or (table_name = 'profiles'
         and column_name in ('lat', 'lng', 'online',
                             'last_seen', 'mode', 'is_admin')))
 order by table_name, ordinal_position;

-- Stored exact coordinates (notice: absent or 0).
do $$
declare v_cols text[]; v_where text; n bigint;
begin
  select array_agg(column_name order by column_name)
    into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'profiles'
     and column_name in ('lat', 'lng');
  if v_cols is null then
    raise notice 'evidence: profiles.lat/lng columns absent';
  else
    select string_agg(format('%I is not null', x), ' or ')
      into v_where from unnest(v_cols) as x;
    execute format(
      'select count(*) from public.profiles where %s',
      v_where) into n;
    raise notice 'evidence: profiles rows storing lat/lng '
      '= % (must be 0)', n;
  end if;
end $$;

-- Retention cron state (notice: absent / disabled).
do $$
declare r record; v_found boolean := false;
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    for r in execute
      'select jobname, schedule, command, active from cron.job '
      'where jobname = ''tirada-cleanup-old-data'''
    loop
      v_found := true;
      raise notice 'evidence: cron job % schedule=% '
        'active=% command=%', r.jobname, r.schedule,
        r.active, r.command;
    end loop;
    if not v_found then
      raise notice 'evidence: no tirada-cleanup-old-data '
        'cron job (manual retention)';
    end if;
  else
    raise notice 'evidence: pg_cron not enabled '
      '(manual retention)';
  end if;
exception when others then
  raise notice 'evidence: cron.job unreadable (%); check '
    'select jobname, active from cron.job; by hand', sqlerrm;
end $$;

select count(*) as public_profiles_rows,
       count(*) filter (where online) as online_fresh_rows,
       count(*) filter (where last_seen_bucket = 'now')
         as bucket_now,
       count(*) filter (where last_seen_bucket is not null)
         as bucket_any
  from public.public_profiles;

-- Retention first look (dry-run, deletes nothing). Review
-- these counts before enabling the cron job (section 5).
select public.cleanup_old_data() as retention_dry_run;
