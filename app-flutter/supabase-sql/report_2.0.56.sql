-- ============================================================
-- TiradA anon 2.0.56 — OWNER SQL (Supabase SQL editor).
-- Audit: TiradA-2.0.55-report-9-ru (2026-12-20), SQL items:
-- trust in cf-connecting-ip is unverified on prod (if the
-- edge does not strip/overwrite a client-supplied header,
-- it can be forged), verification did not cover trigger
-- integration by an actual insert, the preflight file name
-- lagged the window version (now preflight-2.0.56.sql),
-- ghost last_seen masking is server-side (kept, verified
-- harder), ip_hash salt is plaintext in the DB (dump =
-- secret, _server_secrets stays client-inaccessible,
-- re-verified). Client items are NOT in this file. In
-- particular the orange gradient is NOT changed here or
-- anywhere in 2.0.56: report №9 (К1) records it as an OPEN
-- owner decision — charter «без оранжевого» versus the
-- gradient that stayed. The owner must either amend the
-- charter in writing or schedule the gradient change
-- (#7A0C12 -> #E11D1D). It is NOT closed by this release.
-- See OWNER-CHECKLIST-2.0.56.md, "Открытый конфликт".
--
-- RUN ORDER (strict, ONE maintenance window, see README.md
-- and OWNER-CHECKLIST-2.0.56.md — the single plan):
--   preflight-2.0.56.sql (read-only, save the output)
--   + forged-header anon feedback test by the owner
--     (checklist §0; recorded, see below)
--   -> backup + verified restore + copy of the files of
--      ALL buckets (public AND private) with a sha256
--      manifest
--   -> report_2.0.49.sql -> report_2.0.50.sql
--   -> report_2.0.51.sql -> report_2.0.52.sql
--   -> report_2.0.53.sql
--   -> *** MANDATORY, immediately after 2.0.53 (report №8
--      К2): unschedule the retention cron job 53 just
--      created ACTIVE, and verify it is gone, BEFORE
--      running 2.0.54:
--        select cron.unschedule('tirada-cleanup-old-data');
--        select jobname, active from cron.job
--         where jobname = 'tirada-cleanup-old-data';
--      (0 rows expected; skip only if preflight showed
--      pg_cron is not enabled at all.) 2.0.54 then
--      recreates the job DISABLED. ***
--   -> report_2.0.54.sql -> report_2.0.55.sql -> THIS FILE
--   -> retention dry-run review -> evidence dump
--   -> two-account test
--   -> only then the window's client to everyone
--      (report №9 К2: client before the migrations on
--      prod is forbidden)
--   -> min_version.
-- Do NOT ship the client before the chain, and do NOT raise
-- min_version before the client is published. This SQL is
-- compatible with the 2.0.55 and 2.0.56 clients: the only
-- schema addition is the server-written feedback.ip_hash_alt
-- column, which no client reads or writes.
--
-- One transaction, idempotent: re-running THIS file is safe
-- (helpers/trigger/view are re-asserted; the ip_hash salt
-- row is KEPT, never rotated by a re-run, so caps do not
-- reset; the retention cron job is NOT touched). Re-running
-- any OLDER file after this one is NOT safe (README table):
-- 2.0.55 alone would restore cf-only trust and silently
-- drop the dual cap below; 2.0.54 would additionally
-- restore first-entry x-forwarded-for, the in-code md5 salt
-- and the admin bucket for everyone, and would disable the
-- retention cron again. The guard aborts unless the WHOLE
-- chain 2.0.49..2.0.55 is recorded in schema_migrations.
-- Run the WHOLE file in one go (it uses pg_temp helpers);
-- do not run it in pieces.
--
-- ADMIN: only prydmn7@gmail.com (is_admin flag AND that auth
-- email; nickname never grants admin). Verification RAISES
-- (whole file rolls back) if admins <> 1 or the one admin
-- is not that email.
--
-- What this file does:
--   1. Defence in depth for a forged cf-connecting-ip
--      (report №9). 2.0.55 trusted cf-connecting-ip alone
--      whenever present: correct IF Cloudflare overwrites
--      it, but if the edge passes a client-supplied value
--      through, rotating forged cf values dodges the
--      per-IP cap completely (fingerprint is client-chosen
--      too). Corroborating cf against x-forwarded-for
--      cannot fix that: the client also supplies the early
--      XFF entries, so a forged cf can be "corroborated"
--      by a forged XFF entry — only the LAST XFF entry,
--      appended by the nearest proxy, is unforgeable.
--      So 2.0.56 caps BOTH identities at once:
--        primary   = cf-connecting-ip if valid, else last
--                    XFF entry, else inet_client_addr()
--                    (exactly the 2.0.55 resolution);
--                    cap 20/hour, duplicates 5/hour —
--                    unchanged, shared-NAT aware.
--        secondary = last XFF entry, when cf was present
--                    and the two differ; cap 60/hour,
--                    duplicates 15/hour.
--      Both salted hashes are stored (ip_hash = primary,
--      new ip_hash_alt = secondary) and each identity is
--      counted in EITHER column, so rotating forged cf
--      values still piles up under the one unforgeable
--      secondary identity and hits its cap. The secondary
--      cap is 60, not 20, on purpose: behind real
--      Cloudflare the last XFF entry may be a shared edge
--      egress address serving many legitimate guests, and
--      a 20/hour cap on it would become a near-global anon
--      feedback cap. 60 bounds a forged-cf flood to
--      3x the NAT cap per real network instead of
--      unbounded, without throttling legitimate Cloudflare
--      traffic; the per-client primary cap stays 20. If
--      the owner's header test (checklist §0/§5) shows the
--      last XFF entry IS the real client address on this
--      project (cf == XFF-last for honest traffic, so the
--      secondary identity normally does not even exist),
--      a future file can tighten 60 -> 20. Honest limit:
--      if cf is forgeable, framing one victim IP under
--      the primary cap is bounded by the attacker's own
--      secondary budget but not eliminated — only the
--      edge stripping/overwriting cf eliminates it, which
--      is what the owner's header test establishes.
--      No secondary identity is derived from
--      inet_client_addr(): via PostgREST that is the proxy
--      peer, shared by everyone, and capping it would
--      throttle all anon feedback.
--   2. Verification now INTEGRATION-tests the trigger by
--      real inserts inside the transaction (report №9):
--      synthetic headers (cf rotating every attempt, one
--      fixed XFF-last) are inserted into feedback in a
--      subtransaction; the first row must come back with
--      ip_hash/ip_hash_alt filled for the two identities,
--      and the rotating-cf flood must hit the secondary
--      cap. A deliberate exception then rolls the whole
--      subtransaction back, and verification asserts no
--      self-test row remains. Pre-existing rows under the
--      test identities are counted first (documentation
--      TEST-NET addresses, so normally zero) and the
--      expected cap point is adjusted; if the cap is
--      already exhausted before the test starts, that is
--      reported as "cap path verified, insert path not"
--      instead of failing the migration or silently
--      passing. A missing/disabled trigger fails loudly:
--      the insert would succeed with ip_hash null and no
--      cap would ever fire.
--   3. public_profiles re-asserted exactly as in 2.0.55
--      (ghost/offline masking, admin bucket hidden from
--      non-admins, online freshness). Ghost stamping
--      last_seen is a client fix (other agent); server
--      masking already covers it, so no SQL change is
--      duplicated here — verification of the masking is
--      strengthened instead (view definition must contain
--      the ghost/offline mask, masked bucket cases).
--   4. _server_secrets re-verified: salt present (>= 64
--      chars, kept across re-runs, restored if deleted),
--      RLS on, zero client policies/grants. The salt is
--      plaintext inside the DB by design of 2.0.55 — a DB
--      dump is a secret (it also contains auth data).
--   5. Order guard checks the whole chain 2.0.49..2.0.55
--      by name; 2.0.56 is recorded in schema_migrations;
--      verification RAISES on any failure (whole file
--      rolls back). Post-commit evidence prints no admin
--      name/id and no salt/hash values.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Order guard: the WHOLE chain, not just 2.0.55.
-- ------------------------------------------------------------
do $$
declare
  v_missing text[];
  t text;
begin
  if to_regclass('public.schema_migrations') is null then
    raise exception
      'order guard: public.schema_migrations missing. Run the '
      'chain report_2.0.49.sql -> 2.0.50.sql -> 2.0.51.sql '
      '-> 2.0.52.sql -> 2.0.53.sql -> (unschedule retention '
      'cron, mandatory) -> 2.0.54.sql -> 2.0.55.sql first '
      '(one maintenance window, see '
      'OWNER-CHECKLIST-2.0.56.md).';
  end if;
  select array_agg(v order by v) into v_missing
    from unnest(array['2.0.49', '2.0.50', '2.0.51', '2.0.52',
                      '2.0.53', '2.0.54', '2.0.55']) as v
   where not exists (select 1 from public.schema_migrations sm
                      where sm.version = v);
  if v_missing is not null then
    raise exception
      'order guard: migration chain incomplete, missing: %. '
      'Run the missing files in order first (49 -> 50 -> 51 '
      '-> 52 -> 53 -> unschedule retention cron -> 54 -> '
      '55), one maintenance window, see '
      'OWNER-CHECKLIST-2.0.56.md.',
      array_to_string(v_missing, ', ');
  end if;
  foreach t in array array['profiles', 'feedback', 'reports']
  loop
    if to_regclass('public.' || t) is null then
      raise exception 'order guard: table public.% missing; '
        'base schema (2.0.49-2.0.55) not applied', t;
    end if;
  end loop;
  if to_regclass('public.public_profiles') is null
     or to_regprocedure('public._is_admin()') is null
     or to_regclass('public._server_secrets') is null then
    raise exception 'order guard: public_profiles view, '
      '_is_admin() or _server_secrets missing; 2.0.55 not '
      'really applied';
  end if;
end $$;

-- Migration-time helpers (pg_temp: gone at session end, never
-- part of the app schema), as in 2.0.53/2.0.54/2.0.55.
create or replace function pg_temp.has_col(
  p_table text, p_column text)
returns boolean language sql stable as $$
  select exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = p_table
       and column_name = p_column);
$$;

do $$
declare c text;
begin
  foreach c in array array[
      'feedback.fingerprint', 'feedback.ip_hash',
      'reports.target_deleted', 'profiles.is_admin',
      'profiles.last_seen', 'profiles.mode', 'profiles.online']
  loop
    if not pg_temp.has_col(split_part(c, '.', 1),
                           split_part(c, '.', 2)) then
      raise exception 'order guard: column % missing; '
        '2.0.49-2.0.55 not really applied', c;
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------
-- 1. IP identity helpers (pure, unit-tested in section 6).
-- _ip_normalise as in 2.0.55; _feedback_xff_last_ip is the
-- LAST non-empty x-forwarded-for entry (appended by the
-- nearest proxy; earlier entries are client-supplied);
-- _feedback_ip_identities returns array[primary, secondary]
-- per the header design note. _feedback_ip_from_headers
-- keeps its 2.0.55 meaning (= primary) for compatibility.
-- ------------------------------------------------------------
create or replace function public._ip_normalise(p_text text)
returns text language plpgsql immutable
set search_path = public as $$
declare
  v text := nullif(btrim(coalesce(p_text, '')), '');
begin
  if v is null then
    return null;
  end if;
  v := split_part(v, '%', 1);  -- zone id, e.g. fe80::1%eth0
  if v like '[%]' then
    v := substring(v from 2 for length(v) - 2);
  elsif v ~ '^\[[0-9A-Fa-f:]+\]:[0-9]+$' then
    v := substring(v from 2 for position(']' in v) - 2);
  elsif v ~ '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$' then
    v := split_part(v, ':', 1);  -- IPv4 with port
  end if;
  begin
    return host(v::inet);
  exception when others then
    return null;
  end;
end $$;
revoke all on function public._ip_normalise(text)
  from public, anon, authenticated;

create or replace function public._feedback_xff_last_ip(
  p_headers jsonb)
returns text language plpgsql immutable
set search_path = public as $$
declare
  v_parts text[];
  v_last text;
  i int;
begin
  v_parts := string_to_array(
    coalesce(p_headers ->> 'x-forwarded-for', ''), ',');
  if v_parts is not null
     and array_length(v_parts, 1) is not null then
    for i in reverse array_upper(v_parts, 1)
                  .. array_lower(v_parts, 1) loop
      if nullif(btrim(coalesce(v_parts[i], '')), '')
           is not null then
        v_last := v_parts[i];
        exit;
      end if;
    end loop;
  end if;
  -- Garbage last entry -> null, NEVER an earlier
  -- (client-controlled) entry.
  return public._ip_normalise(v_last);
end $$;
revoke all on function public._feedback_xff_last_ip(jsonb)
  from public, anon, authenticated;

-- array[1] = primary (cf, else XFF-last, else peer
-- fallback — the 2.0.55 resolution); array[2] = secondary
-- (XFF-last, only when a valid cf was present and differs
-- from it). Secondary is never derived from the peer
-- fallback: via PostgREST that peer is shared by everyone.
create or replace function public._feedback_ip_identities(
  p_headers jsonb, p_fallback text)
returns text[] language plpgsql immutable
set search_path = public as $$
declare
  v_cf text := public._ip_normalise(
    p_headers ->> 'cf-connecting-ip');
  v_xff text := public._feedback_xff_last_ip(p_headers);
begin
  if v_cf is not null then
    return array[v_cf,
      case when v_xff is not null and v_xff <> v_cf
           then v_xff end];
  end if;
  if v_xff is not null then
    return array[v_xff, null::text];
  end if;
  return array[public._ip_normalise(p_fallback), null::text];
end $$;
revoke all on function
  public._feedback_ip_identities(jsonb, text)
  from public, anon, authenticated;

create or replace function public._feedback_ip_from_headers(
  p_headers jsonb, p_fallback text)
returns text language sql immutable
set search_path = public as $$
  select (public._feedback_ip_identities(
    p_headers, p_fallback))[1];
$$;
revoke all on function
  public._feedback_ip_from_headers(jsonb, text)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 2. Salt storage: as in 2.0.55 — generated once, KEPT
-- across re-runs (caps must not reset), restored if the
-- row was deleted. No policies, no client grants.
-- ------------------------------------------------------------
create table if not exists public._server_secrets (
  key        text primary key,
  value      text not null check (char_length(value) >= 64),
  created_at timestamptz not null default now()
);
alter table public._server_secrets enable row level security;
revoke all on public._server_secrets
  from public, anon, authenticated;

do $$
declare v_key text; v_len int;
begin
  insert into public._server_secrets (key, value) values (
    'feedback_ip_salt',
    replace(gen_random_uuid()::text
            || gen_random_uuid()::text, '-', ''))
  on conflict (key) do nothing
  returning key into v_key;
  if v_key is not null then
    raise notice 'ip_hash salt: generated and stored in '
      '_server_secrets (value never printed).';
  else
    update public._server_secrets
       set value = replace(gen_random_uuid()::text
                           || gen_random_uuid()::text, '-', '')
     where key = 'feedback_ip_salt'
       and char_length(value) < 64
    returning char_length(value) into v_len;
    if v_len is not null then
      raise notice 'ip_hash salt: existing value was short; '
        'rotated to a fresh 64-char salt (IP cap window '
        'restarts).';
    else
      raise notice 'ip_hash salt: existing salt kept '
        '(re-run does not rotate it).';
    end if;
  end if;
end $$;

-- Salted, purpose-separated sha256 (as in 2.0.55; only the
-- restore hint now names this file, because re-running
-- 2.0.55 after 2.0.56 is forbidden).
create or replace function public._feedback_ip_hash(
  p_purpose text, p_ip text)
returns text language plpgsql security definer stable
set search_path = public as $$
declare v_salt text;
begin
  if p_ip is null then
    return null;
  end if;
  if p_purpose not in ('ip', 'fp') then
    raise exception 'unknown feedback hash purpose';
  end if;
  select value into v_salt
    from public._server_secrets
   where key = 'feedback_ip_salt';
  if v_salt is null or char_length(v_salt) < 64 then
    raise exception 'feedback ip salt missing or short; '
      're-run report_2.0.56.sql to restore it';
  end if;
  return encode(
    sha256(convert_to(
      v_salt || ':tirada-feedback:' || p_purpose || ':' || p_ip,
      'UTF8')),
    'hex');
end $$;
revoke all on function public._feedback_ip_hash(text, text)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 3. Feedback trigger: dual-identity caps (header note 1).
-- ip_hash_alt is server-written only, like ip_hash.
-- ------------------------------------------------------------
alter table public.feedback
  add column if not exists ip_hash_alt text;
create index if not exists feedback_anon_ip_alt_created_idx
  on public.feedback (ip_hash_alt, created_at desc)
  where user_id is null;
grant insert (fingerprint) on public.feedback
  to anon, authenticated;
revoke insert (ip_hash), update (ip_hash),
       insert (ip_hash_alt), update (ip_hash_alt)
  on public.feedback from public, anon, authenticated;

create or replace function public.feedback_rate_limit()
returns trigger language plpgsql security definer
set search_path = public as $$
declare
  v_fp text := nullif(btrim(coalesce(new.fingerprint, '')), '');
  v_headers jsonb;
  v_ids text[];
  v_ip text;
  v_ip_hash text;
  v_ip_hash_alt text;
  r record;
  v_hash text;
begin
  if new.user_id is not null then
    -- Authenticated: unchanged cap; no IP hashes kept.
    new.ip_hash := null;
    new.ip_hash_alt := null;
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
  -- Anonymous: resolve BOTH identities. Primary is the
  -- 2.0.55 resolution (cf-connecting-ip, else last
  -- x-forwarded-for entry, else TCP peer). Secondary is
  -- the last XFF entry when cf was present and differs —
  -- the proxy-appended, unforgeable identity that a
  -- rotating forged cf cannot dodge (report №9).
  begin
    v_headers := nullif(
      current_setting('request.headers', true), '')::jsonb;
  exception when others then
    v_headers := null;
  end;
  v_ids := public._feedback_ip_identities(
    v_headers, host(inet_client_addr()));
  v_ip := v_ids[1];
  if v_ip is not null then
    v_ip_hash := public._feedback_ip_hash('ip', v_ip);
  end if;
  if v_ids[2] is not null then
    v_ip_hash_alt := public._feedback_ip_hash('ip', v_ids[2]);
  end if;
  new.ip_hash := v_ip_hash;
  new.ip_hash_alt := v_ip_hash_alt;
  -- No client fingerprint: derive one from the primary IP,
  -- as in 2.0.53-2.0.55. Purpose-separated from ip_hash.
  if v_fp is null and v_ip is not null then
    v_fp := 'ip:' || public._feedback_ip_hash('fp', v_ip);
  end if;
  new.fingerprint := left(v_fp, 128);
  -- Lock every identity (fingerprint first, then IP hashes
  -- in sorted order so two inserts whose primary/secondary
  -- are swapped cannot deadlock) so concurrent inserts
  -- cannot race any cap.
  perform pg_advisory_xact_lock(
    hashtext('tirada_feedback_rate'),
    hashtext(coalesce(v_fp, 'anon-no-fingerprint')));
  for v_hash in
    select h from unnest(array[v_ip_hash, v_ip_hash_alt]) as h
     where h is not null
     order by h
  loop
    perform pg_advisory_xact_lock(
      hashtext('tirada_feedback_rate_ip'), hashtext(v_hash));
  end loop;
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
  -- Per-identity caps. Each identity is counted in EITHER
  -- hash column: a network that was primary in one request
  -- (no cf) and secondary in another (cf present) is the
  -- same sender. Primary 20/hour (shared NAT), secondary
  -- 60/hour (may be a shared Cloudflare egress; see the
  -- header design note).
  for r in
    select * from (values
      (v_ip_hash, 20, 5,
       'rate limit: max 20 anon feedback/hour per network'),
      (v_ip_hash_alt, 60, 15,
       'rate limit: max 60 anon feedback/hour per network '
       '(secondary identity)')
    ) as t(h, cap, dup_cap, msg)
  loop
    if r.h is not null then
      if (select count(*) from public.feedback
           where user_id is null
             and (ip_hash = r.h or ip_hash_alt = r.h)
             and created_at > now() - interval '1 hour')
           >= r.cap then
        raise exception '%', r.msg;
      end if;
      if (select count(*) from public.feedback
           where user_id is null
             and (ip_hash = r.h or ip_hash_alt = r.h)
             and lower(btrim(text)) = lower(btrim(new.text))
             and created_at > now() - interval '1 hour')
           >= r.dup_cap then
        raise exception 'rate limit: duplicate anon feedback';
      end if;
    end if;
  end loop;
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
-- 4. public_profiles: re-asserted exactly as in 2.0.55.
-- Ghost/offline masking and the admin-bucket gate are
-- server-side and already cover a ghost client stamping
-- last_seen (report №9); the client-side ghost fix is the
-- other agent's, no SQL change is duplicated here.
-- ------------------------------------------------------------
create or replace function public._last_seen_bucket(
  p_last_seen timestamptz, p_is_admin boolean,
  p_viewer_is_admin boolean, p_masked boolean)
returns text language sql stable
set search_path = public as $$
  select case
    when coalesce(p_masked, false) then null
    when coalesce(p_is_admin, false)
         and not coalesce(p_viewer_is_admin, false)
      then null
    when p_last_seen is null then null
    when p_last_seen > now() - interval '5 minutes'
      then 'now'
    when p_last_seen > now() - interval '1 hour'
      then 'hour'
    when p_last_seen > now() - interval '24 hours'
      then 'today'
    when p_last_seen > now() - interval '30 days'
      then 'recent'
    else null
  end;
$$;
revoke all on function public._last_seen_bucket(
  timestamptz, boolean, boolean, boolean)
  from public, anon;
grant execute on function public._last_seen_bucket(
  timestamptz, boolean, boolean, boolean)
  to authenticated;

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
    public._last_seen_bucket(
      p.last_seen, p.is_admin, va.viewer_is_admin, masked)
      as last_seen_bucket
  from public.profiles p
  cross join lateral (
    select public._is_admin() as viewer_is_admin
  ) va
  cross join lateral (
    select (
      coalesce(p.mode, 'visible') in ('ghost', 'offline')
      and not coalesce(p.is_admin, false)
      and p.id is distinct from auth.uid()
      and not va.viewer_is_admin
    ) as masked
  ) m;
revoke all on public.public_profiles from public, anon;
grant select on public.public_profiles to authenticated;

-- ------------------------------------------------------------
-- 5. Record 2.0.56, then VERIFY inside the transaction:
-- logic cases (section 6) and a real trigger integration
-- test by inserts with rollback (section 7). Any RAISE
-- rolls the WHOLE file back.
-- ------------------------------------------------------------
insert into public.schema_migrations (version) values ('2.0.56')
on conflict (version) do nothing;

-- ------------------------------------------------------------
-- 6. Verification: admins, chain, IP identity logic,
-- bucket/masking logic, hash + salt storage, privileges,
-- wiring. (Trigger integration by inserts: section 7.)
-- ------------------------------------------------------------
do $$
declare
  n int;
  c text;
  r record;
  v_got text;
  v_ids text[];
  v_h1 text; v_h2 text; v_h3 text; v_hfp text;
  v_salt_len int;
begin
  -- Admins: exactly 1, and it is Yasha (as in 2.0.53-55).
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

  -- Whole chain recorded, including this file.
  select count(*) into n
    from unnest(array['2.0.49', '2.0.50', '2.0.51', '2.0.52',
                      '2.0.53', '2.0.54', '2.0.55', '2.0.56'])
      as v
   where exists (select 1 from public.schema_migrations sm
                  where sm.version = v);
  if n <> 8 then
    raise exception 'verification: schema_migrations chain '
      '49..56 incomplete (% of 8 recorded)', n;
  end if;

  -- LOGIC: primary resolution unchanged from 2.0.55.
  -- Documentation-range IPs only.
  for r in
    select * from (values
      ('cf preferred over xff',
       '{"cf-connecting-ip":"203.0.113.9",'
       '"x-forwarded-for":"198.51.100.1, 198.51.100.2"}'::jsonb,
       '192.0.2.1', '203.0.113.9'),
      ('xff last entry, not first',
       '{"x-forwarded-for":'
       '"198.51.100.1, 198.51.100.2, 203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('xff garbage last: fallback, never spoofable first',
       '{"x-forwarded-for":"198.51.100.1, garbage"}'::jsonb,
       '192.0.2.55', '192.0.2.55'),
      ('no headers: fallback',
       '{}'::jsonb, '192.0.2.55', '192.0.2.55'),
      ('nothing at all: null',
       '{}'::jsonb, null, null),
      ('ipv6 cf canonicalised',
       '{"cf-connecting-ip":'
       '"2001:0db8:0000:0000:0000:0000:0000:0001"}'::jsonb,
       '192.0.2.1', '2001:db8::1')
    ) as t(case_name, headers, fallback, expected)
  loop
    v_got := public._feedback_ip_from_headers(
      r.headers, r.fallback);
    if v_got is distinct from r.expected then
      raise exception 'verification: IP logic case "%" '
        'got %, expected %', r.case_name,
        coalesce(v_got, '<null>'),
        coalesce(r.expected, '<null>');
    end if;
  end loop;

  -- LOGIC: dual identities (report №9). Secondary exists
  -- only when a valid cf differs from the XFF-last entry;
  -- it is never the peer fallback.
  for r in
    select * from (values
      ('cf + different xff-last: both identities',
       '{"cf-connecting-ip":"203.0.113.9",'
       '"x-forwarded-for":"198.51.100.1, 198.51.100.2"}'::jsonb,
       '192.0.2.1', '203.0.113.9', '198.51.100.2'),
      ('cf == xff-last (honest Cloudflare): one identity',
       '{"cf-connecting-ip":"203.0.113.9",'
       '"x-forwarded-for":"198.51.100.1, 203.0.113.9"}'::jsonb,
       '192.0.2.1', '203.0.113.9', null::text),
      ('no cf: xff-last primary, no secondary',
       '{"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7', null::text),
      ('cf + garbage xff-last: cf only, peer not secondary',
       '{"cf-connecting-ip":"203.0.113.9",'
       '"x-forwarded-for":"198.51.100.1, garbage"}'::jsonb,
       '192.0.2.55', '203.0.113.9', null::text),
      ('cf garbage + xff: xff-last primary, no secondary',
       '{"cf-connecting-ip":"not-an-ip",'
       '"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7', null::text),
      ('no headers: peer primary, no secondary',
       '{}'::jsonb, '192.0.2.55', '192.0.2.55', null::text),
      ('nothing at all: both null',
       '{}'::jsonb, null, null::text, null::text),
      ('ipv6 cf + ipv4 xff-last: both identities',
       '{"cf-connecting-ip":"2001:db8::1",'
       '"x-forwarded-for":"198.51.100.1, 203.0.113.7:8443"}'
         ::jsonb,
       '192.0.2.1', '2001:db8::1', '203.0.113.7')
    ) as t(case_name, headers, fallback, exp_primary,
           exp_secondary)
  loop
    v_ids := public._feedback_ip_identities(
      r.headers, r.fallback);
    if v_ids[1] is distinct from r.exp_primary
       or v_ids[2] is distinct from r.exp_secondary then
      raise exception 'verification: identity logic case '
        '"%" got [%, %], expected [%, %]', r.case_name,
        coalesce(v_ids[1], '<null>'),
        coalesce(v_ids[2], '<null>'),
        coalesce(r.exp_primary, '<null>'),
        coalesce(r.exp_secondary, '<null>');
    end if;
  end loop;

  -- LOGIC: bucket gating, masking, age boundaries.
  for r in
    select * from (values
      ('admin bucket hidden from non-admin',
       now(), true, false, false, null::text),
      ('admin bucket visible to admin',
       now(), true, true, false, 'now'),
      ('masked (ghost/offline) bucket null even if fresh',
       now(), false, false, true, null::text),
      ('masked bucket null even for admin viewer flag',
       now(), false, true, true, null::text),
      ('fresh now',
       now() - interval '4 minutes',
       false, false, false, 'now'),
      ('hour',
       now() - interval '30 minutes',
       false, false, false, 'hour'),
      ('today',
       now() - interval '2 hours',
       false, false, false, 'today'),
      ('recent',
       now() - interval '2 days',
       false, false, false, 'recent'),
      ('older than 30 days null',
       now() - interval '31 days',
       false, false, false, null::text),
      ('no last_seen null',
       null::timestamptz, false, false, false, null::text)
    ) as t(case_name, seen, is_admin, viewer_admin, masked,
           expected)
  loop
    v_got := public._last_seen_bucket(
      r.seen, r.is_admin, r.viewer_admin, r.masked);
    if v_got is distinct from r.expected then
      raise exception 'verification: bucket logic case "%" '
        'got %, expected %', r.case_name,
        coalesce(v_got, '<null>'),
        coalesce(r.expected, '<null>');
    end if;
  end loop;

  -- LOGIC: salted hash properties (values never printed).
  v_h1 := public._feedback_ip_hash('ip', '203.0.113.9');
  v_h2 := public._feedback_ip_hash('ip', '203.0.113.9');
  v_h3 := public._feedback_ip_hash('ip', '203.0.113.10');
  v_hfp := public._feedback_ip_hash('fp', '203.0.113.9');
  if v_h1 is null or v_h1 !~ '^[0-9a-f]{64}$'
     or v_h1 <> v_h2 or v_h1 = v_h3 or v_h1 = v_hfp
     or v_h1 = md5('tirada-feedback-ip:203.0.113.9') then
    raise exception 'verification: _feedback_ip_hash '
      'properties failed (format/determinism/separation/'
      'old-md5)';
  end if;

  -- Salt storage: present, long, RLS on, no client access
  -- (report №9: salt is plaintext in the DB, so this table
  -- must stay unreachable and the dump is a secret).
  select char_length(value) into v_salt_len
    from public._server_secrets
   where key = 'feedback_ip_salt';
  if v_salt_len is null or v_salt_len < 64 then
    raise exception 'verification: feedback_ip_salt '
      'missing or shorter than 64 chars';
  end if;
  if not exists (select 1 from pg_class
                  where oid = 'public._server_secrets'::regclass
                    and relrowsecurity) then
    raise exception 'verification: _server_secrets RLS off';
  end if;
  if exists (select 1 from pg_policies
              where schemaname = 'public'
                and tablename = '_server_secrets') then
    raise exception 'verification: _server_secrets has a '
      'policy (must have none)';
  end if;
  if exists (select 1
               from information_schema.role_table_grants
              where table_schema = 'public'
                and table_name = '_server_secrets'
                and grantee in ('PUBLIC', 'anon',
                                'authenticated')) then
    raise exception 'verification: _server_secrets is '
      'granted to a client role';
  end if;

  -- No hashing oracle / resolver for clients; bucket helper
  -- is the one deliberate authenticated EXECUTE (view).
  if has_function_privilege('anon',
       'public._feedback_ip_hash(text, text)', 'execute')
     or has_function_privilege('authenticated',
       'public._feedback_ip_hash(text, text)', 'execute')
     or has_function_privilege('anon',
       'public._feedback_ip_identities(jsonb, text)',
       'execute')
     or has_function_privilege('authenticated',
       'public._feedback_ip_identities(jsonb, text)',
       'execute')
     or has_function_privilege('anon',
       'public._feedback_xff_last_ip(jsonb)', 'execute')
     or has_function_privilege('authenticated',
       'public._feedback_xff_last_ip(jsonb)', 'execute')
     or has_function_privilege('anon',
       'public._feedback_ip_from_headers(jsonb, text)',
       'execute')
     or has_function_privilege('authenticated',
       'public._feedback_ip_from_headers(jsonb, text)',
       'execute')
     or has_function_privilege('anon',
       'public._last_seen_bucket(timestamptz,boolean,boolean,boolean)', 'execute')
     or not has_function_privilege('authenticated',
       'public._last_seen_bucket(timestamptz,boolean,boolean,boolean)', 'execute') then
    raise exception 'verification: helper EXECUTE '
      'privileges wrong';
  end if;

  -- Trigger/view really use the dual-identity logic and
  -- the ghost/offline mask; old in-code salt is gone.
  if not exists (select 1 from pg_trigger
                  where tgname = 'feedback_rate'
                    and tgrelid = 'public.feedback'::regclass
                    and not tgisinternal
                    and tgenabled <> 'D') then
    raise exception 'verification: feedback_rate trigger '
      'missing or disabled on public.feedback';
  end if;
  if pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       not ilike '%_feedback_ip_identities%'
     or pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       not ilike '%ip_hash_alt%'
     or pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       ilike '%md5%'
     or pg_get_functiondef(
       'public._feedback_ip_identities(jsonb, text)'
         ::regprocedure) not ilike '%cf-connecting-ip%'
     or pg_get_functiondef(
       'public._feedback_xff_last_ip(jsonb)'::regprocedure)
       not ilike '%x-forwarded-for%' then
    raise exception 'verification: feedback dual-identity '
      'logic not wired as expected (or old md5 salt still '
      'present)';
  end if;
  if pg_get_viewdef('public.public_profiles'::regclass)
       not ilike '%_last_seen_bucket%'
     or pg_get_viewdef('public.public_profiles'::regclass)
       not ilike '%ghost%'
     or pg_get_viewdef('public.public_profiles'::regclass)
       not ilike '%offline%' then
    raise exception 'verification: public_profiles lost '
      'the bucket gate or the ghost/offline mask';
  end if;

  -- View shape + grants (as in 2.0.54/2.0.55).
  if pg_temp.has_col('public_profiles', 'last_seen') then
    raise exception 'verification: public_profiles exposes '
      'last_seen (must stay server-side; bucket only)';
  end if;
  foreach c in array array['id', 'name', 'avatar',
      'avatar_url', 'mode', 'city', 'online', 'is_admin',
      'last_seen_bucket']
  loop
    if not pg_temp.has_col('public_profiles', c) then
      raise exception 'verification: public_profiles is '
        'missing column %', c;
    end if;
  end loop;
  if not pg_temp.has_col('feedback', 'ip_hash_alt') then
    raise exception 'verification: feedback.ip_hash_alt '
      'missing';
  end if;
  if has_table_privilege('anon', 'public.public_profiles',
                         'select')
     or not has_table_privilege('authenticated',
          'public.public_profiles', 'select') then
    raise exception 'verification: public_profiles grants '
      'wrong (anon must not read, authenticated must)';
  end if;
  if has_column_privilege('anon', 'public.feedback',
                          'ip_hash', 'insert')
     or has_column_privilege('authenticated',
          'public.feedback', 'ip_hash', 'insert')
     or has_column_privilege('authenticated',
          'public.feedback', 'ip_hash', 'update')
     or has_column_privilege('anon', 'public.feedback',
                          'ip_hash_alt', 'insert')
     or has_column_privilege('authenticated',
          'public.feedback', 'ip_hash_alt', 'insert')
     or has_column_privilege('authenticated',
          'public.feedback', 'ip_hash_alt', 'update') then
    raise exception 'verification: feedback ip_hash / '
      'ip_hash_alt is client-writable';
  end if;

  raise notice 'verification: 2.0.56 logic checks passed '
    '(chain 49..56, admins=1, dual IP identities '
    'primary cf/xff-last + secondary xff-last, ghost/'
    'offline mask + admin bucket hidden, salted sha256 '
    'with salt in _server_secrets, helper privileges)';
end $$;

-- ------------------------------------------------------------
-- 7. Verification: trigger INTEGRATION test by real
-- inserts (report №9). Synthetic headers: cf-connecting-ip
-- ROTATES every attempt (the forged-cf flood), the last
-- x-forwarded-for entry is one fixed documentation address
-- (the unforgeable secondary identity). Fingerprint and
-- text are unique per attempt, so only the secondary cap
-- can stop the flood. Everything runs in a subtransaction
-- that is deliberately rolled back; afterwards we assert
-- no self-test row remains. Pre-existing rows under the
-- test secondary identity are counted first and the cap
-- point adjusted — existing prod caps must neither fail
-- this migration falsely nor let a missing trigger pass:
--   * insert succeeds but ip_hash/ip_hash_alt are not the
--     expected identity hashes -> RAISE (trigger absent
--     or not wired);
--   * flood never caps within 70 attempts -> RAISE
--     (dual cap not working);
--   * cap already exhausted before attempt 1 (counted
--     beforehand) -> notice "cap path verified, insert
--     path not", migration proceeds — the rate-limit
--     error itself proves the trigger fired.
-- ------------------------------------------------------------
do $$
declare
  v_marker text := 'tirada-2.0.56-selftest-'
    || gen_random_uuid()::text;
  v_old_headers text := current_setting('request.headers', true);
  v_cand text;
  v_xff text;
  v_existing int := 0;
  v_attempt int;
  v_capped_at int;
  v_row record;
  v_outcome text;
begin
  -- Pick a documentation secondary identity with room
  -- under the 60/hour cap (normally all counts are 0:
  -- TEST-NET addresses are not real senders).
  foreach v_cand in array array[
      '203.0.113.202', '198.51.100.202', '192.0.2.202']
  loop
    v_xff := v_cand;
    select count(*) into v_existing
      from public.feedback
     where user_id is null
       and (ip_hash = public._feedback_ip_hash('ip', v_xff)
            or ip_hash_alt
               = public._feedback_ip_hash('ip', v_xff))
       and created_at > now() - interval '1 hour';
    exit when v_existing < 50;
  end loop;

  begin
    for v_attempt in 1..70 loop
      perform set_config('request.headers',
        json_build_object(
          'cf-connecting-ip', '203.0.113.' || v_attempt,
          'x-forwarded-for', '198.51.100.1, ' || v_xff)::text,
        true);
      begin
        insert into public.feedback
          (user_id, type, text, lang, fingerprint)
        values
          (null, 'bug', v_marker || '-' || v_attempt, 'en',
           'selftest-' || v_marker || '-' || v_attempt)
        returning ip_hash, ip_hash_alt into v_row;
      exception when others then
        if sqlerrm like 'rate limit:%' then
          v_capped_at := v_attempt;
          exit;
        end if;
        raise;
      end;
      if v_attempt = 1 then
        if v_row.ip_hash is distinct from
             public._feedback_ip_hash('ip', '203.0.113.1')
           or v_row.ip_hash_alt is distinct from
             public._feedback_ip_hash('ip', v_xff) then
          raise exception 'verification: trigger integration '
            'test: first insert did not fill ip_hash/'
            'ip_hash_alt for the cf + xff-last identities '
            '(trigger missing, disabled, or not wired)';
        end if;
      end if;
    end loop;

    if v_capped_at is null then
      raise exception 'verification: trigger integration '
        'test: rotating cf-connecting-ip never hit the '
        'secondary cap within 70 attempts (dual cap not '
        'working)';
    elsif v_capped_at = 1 and v_existing >= 60 then
      v_outcome := 'cap already exhausted before the test '
        '(pre-existing ' || v_existing || ' rows under the '
        'test identity): cap path verified, insert path '
        'NOT verified';
    elsif v_capped_at < 2
          or v_capped_at > 61 - v_existing
          or v_capped_at <= 50 - v_existing then
      raise exception 'verification: trigger integration '
        'test: flood capped at attempt % with % pre-'
        'existing rows; expected the 60/hour secondary cap '
        'at attempt % (something else limited the flood, '
        'or the secondary cap value is wrong)',
        v_capped_at, v_existing, 61 - v_existing;
    else
      v_outcome := 'insert path + dual cap verified: '
        'rotating cf capped at attempt ' || v_capped_at
        || ' (pre-existing ' || v_existing
        || ', expected ' || (61 - v_existing) || ')';
    end if;

    -- Roll back every self-test insert.
    raise exception 'tirada56_selftest_rollback';
  exception when others then
    if sqlerrm <> 'tirada56_selftest_rollback' then
      raise;
    end if;
  end;

  perform set_config('request.headers',
    coalesce(v_old_headers, ''), true);
  if exists (select 1 from public.feedback
              where text like v_marker || '%') then
    raise exception 'verification: trigger integration '
      'test rows remain in feedback after rollback';
  end if;
  raise notice 'verification: feedback trigger integration '
    'test passed (%); no self-test rows remain', v_outcome;
end $$;

commit;

-- ============================================================
-- Evidence (read-only, after commit — save the output).
-- Expect: migrations ..2.0.56; admin_count=1 and
-- admin_is_owner=true (no admin name/id printed);
-- public_profiles columns with last_seen_bucket and NO
-- last_seen; salt present with length >= 64 (value NOT
-- printed); identity spot-checks all true; admin bucket
-- null under a synthetic non-admin claim; self-test rows
-- remaining = 0; retention cron state as the owner left
-- it (this file does not touch it).
-- ============================================================
select version, applied_at from public.schema_migrations
 order by applied_at, version;

select count(*) filter (where p.is_admin) as admin_count,
       bool_or(p.is_admin
               and lower(u.email) = 'prydmn7@gmail.com')
         as admin_is_owner
  from public.profiles p join auth.users u on u.id = p.id;

select column_name, data_type
  from information_schema.columns
 where table_schema = 'public'
   and table_name = 'public_profiles'
 order by ordinal_position;

select key, char_length(value) as value_length, created_at
  from public._server_secrets
 where key = 'feedback_ip_salt';

select
  public._feedback_ip_identities(
    '{"cf-connecting-ip":"203.0.113.9",'
    '"x-forwarded-for":"198.51.100.1, 198.51.100.2"}'::jsonb,
    '192.0.2.1')
    = array['203.0.113.9', '198.51.100.2']
    as dual_identity_cf_plus_xff_last,
  public._feedback_ip_identities(
    '{"cf-connecting-ip":"203.0.113.9",'
    '"x-forwarded-for":"198.51.100.1, 203.0.113.9"}'::jsonb,
    '192.0.2.1')
    = array['203.0.113.9', null]::text[]
    as honest_cf_single_identity,
  public._feedback_ip_from_headers(
    '{"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
    '192.0.2.1') = '203.0.113.7' as xff_last_not_first,
  public._last_seen_bucket(now(), true, false, false)
    is null as admin_bucket_hidden_from_non_admin,
  public._last_seen_bucket(now(), false, false, true)
    is null as masked_ghost_bucket_null;

select count(*) as selftest_rows_remaining
  from public.feedback
 where text like 'tirada-2.0.56-selftest-%';

-- Live view check under a synthetic NON-admin claim
-- (notice only: if auth.uid() parsing differs on this
-- project, verify by hand with account B instead).
do $$
declare r record; v_found boolean := false;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', gen_random_uuid(),
                      'role', 'authenticated')::text, true);
  for r in
    select last_seen_bucket from public.public_profiles
     where is_admin
  loop
    v_found := true;
    raise notice 'evidence: admin last_seen_bucket as '
      'synthetic non-admin = % (must be <null>)',
      coalesce(r.last_seen_bucket, '<null>');
  end loop;
  if not v_found then
    raise notice 'evidence: no admin row in '
      'public_profiles under synthetic claim — check by '
      'hand with a non-admin account';
  end if;
exception when others then
  raise notice 'evidence: synthetic-claim check not '
    'possible (%); verify admin bucket by hand with '
    'account B', sqlerrm;
end $$;

-- ip_hash generations on file: 64-hex = salted sha256
-- (2.0.55+ primary, 2.0.56+ secondary in ip_hash_alt);
-- 32-hex = pre-2.0.55 md5 rows (age out via the 1-hour
-- cap window and 365-day feedback retention).
select count(*) filter (
         where ip_hash ~ '^[0-9a-f]{64}$') as ip_hash_sha256,
       count(*) filter (
         where ip_hash_alt ~ '^[0-9a-f]{64}$')
         as ip_hash_alt_sha256,
       count(*) filter (
         where ip_hash ~ '^[0-9a-f]{32}$') as ip_hash_legacy_md5,
       count(*) filter (where ip_hash is null) as ip_hash_null
  from public.feedback
 where user_id is null;

-- Retention cron state (notice only; 2.0.56 never changes
-- it — enable/disable stays the owner's dry-run decision).
do $$
declare r record; v_found boolean := false;
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    for r in execute
      'select jobname, schedule, active from cron.job '
      'where jobname = ''tirada-cleanup-old-data'''
    loop
      v_found := true;
      raise notice 'evidence: cron job % schedule=% '
        'active=% (owner-controlled after dry-run review)',
        r.jobname, r.schedule, r.active;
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
