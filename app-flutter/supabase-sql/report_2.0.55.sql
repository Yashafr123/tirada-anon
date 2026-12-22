-- ============================================================
-- TiradA anon 2.0.55 — OWNER SQL (Supabase SQL editor).
-- Audit: TiradA-2.0.54-report-8-ru (2026-12-20), SQL items:
-- feedback IP spoofing via x-forwarded-for, admin
-- last_seen_bucket visible to everyone, ip_hash salt in code,
-- order guard checking only the previous version, and
-- verification that checked shape, not logic. Client items
-- are NOT in this file. In particular the orange gradient
-- is NOT changed here or anywhere in 2.0.55: report №8 (К1)
-- records it as an OPEN conflict with the owner charter
-- («без оранжевого») versus the earlier owner decision
-- recorded in the 2.0.54 docs — the owner must either amend
-- the charter in writing or schedule the gradient change
-- (#7A0C12 -> #E11D1D). See OWNER-CHECKLIST-2.0.55.md,
-- "Открытый конфликт: оранжевый градиент".
--
-- RUN ORDER (strict, ONE maintenance window, see README.md
-- and OWNER-CHECKLIST-2.0.55.md — the single plan):
--   preflight-2.0.54.sql (read-only, save the output)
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
--   -> report_2.0.54.sql -> THIS FILE
--   -> retention dry-run review -> evidence dump
--   -> two-account test
--   -> only then the window's client to everyone
--   -> min_version.
-- Do NOT ship the client before the chain, and do NOT raise
-- min_version before the client is published. This SQL is
-- compatible with the 2.0.54 client (the admin bucket simply
-- becomes null for non-admins, which the client already
-- renders as no bucket).
--
-- One transaction, idempotent: re-running THIS file is safe
-- (helpers/trigger/view are re-asserted; the ip_hash salt
-- row is KEPT, never rotated by a re-run, so caps do not
-- reset). Unlike 2.0.54, a re-run does NOT touch the
-- retention cron job: if the owner enabled it after the
-- dry-run review, it stays enabled. Re-running any OLDER
-- file after this one is NOT safe (README table): 2.0.54
-- alone would restore first-entry x-forwarded-for, the
-- in-code md5 salt and the admin bucket for everyone, and
-- would disable the retention cron again. The guard aborts
-- unless the WHOLE chain 2.0.49..2.0.54 is recorded in
-- schema_migrations. Run the WHOLE file in one go (it uses
-- pg_temp helpers); do not run it in pieces.
--
-- ADMIN: only prydmn7@gmail.com (is_admin flag AND that auth
-- email; nickname never grants admin). Verification RAISES
-- (whole file rolls back) if admins <> 1 or the one admin
-- is not that email.
--
-- What this file does:
--   1. Feedback IP resolution (_feedback_ip_from_headers):
--      cf-connecting-ip is preferred (Cloudflare overwrites
--      it, the client cannot forge it through the edge);
--      otherwise the LAST non-empty x-forwarded-for entry
--      is used — the one appended by the nearest proxy.
--      The first entry is client-supplied and spoofable
--      (2.0.54 took it: an attacker could put a victim's IP
--      under the cap). If the last entry is not a valid IP
--      we do NOT fall back to earlier entries (that would
--      re-open the spoof); inet_client_addr() is the last
--      resort, as before. Caps are unchanged: fingerprint
--      5/hour, IP 20/hour, duplicates 3 / 5, auth 10/hour.
--   2. ip_hash salt out of the code and strengthened: a
--      random 64-hex salt is generated once into
--      public._server_secrets (RLS on, no policies, no
--      grants to public/anon/authenticated — PostgREST
--      cannot read it; service_role/SQL editor only) and
--      the hash is sha256(salt || purpose || ip), hex,
--      domain-separated for ip_hash vs the derived
--      fingerprint. The old in-code md5 salt is gone from
--      every function. Side effect, once: ip_hash values
--      written by 2.0.54 (md5) no longer match new hashes,
--      so the per-IP cap effectively restarts at migration
--      time; the fingerprint cap is unaffected. Rotating
--      the salt by hand (update the row) has the same
--      one-hour effect and is the owner's lever if the
--      salt ever leaks; a re-run never rotates it. If the
--      salt row is deleted/shortened, anonymous feedback
--      fails closed with an explicit error (authenticated
--      feedback keeps working) until this file is re-run.
--      The salt is inside the DB backup — treat the dump
--      as a secret, as it already contains auth data.
--   3. public_profiles: the ADMIN's last_seen_bucket is
--      null for non-admin viewers (report №8: bucket
--      админа виден всем). The admin still sees their own
--      bucket; mode/is_admin stay visible (owner decision,
--      admin badge) and online freshness/masking are
--      exactly as in 2.0.54. Bucket logic lives in the pure
--      helper _last_seen_bucket() so verification can test
--      it without touching prod rows.
--   4. Order guard checks the whole chain 2.0.49..2.0.54
--      (2.0.50/2.0.51 are recorded by 2.0.52), not just
--      2.0.54, and names every missing version.
--   5. Verification inside the transaction tests LOGIC,
--      not only shape: synthetic header sets through the
--      IP resolver (cf preferred, XFF last, garbage last
--      entry never falls back to the spoofable first,
--      IPv6/port forms), bucket cases (admin hidden from
--      non-admins, masked null, age boundaries), hash
--      properties (deterministic, purpose-separated, not
--      the old md5), salt storage (present, >= 64 chars,
--      RLS on, zero client grants/policies), function
--      EXECUTE privileges, admins = 1, chain recorded.
--      Any RAISE rolls the WHOLE file back. Post-commit
--      evidence follows and prints no admin name/id and
--      no salt/hash values.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- 0. Order guard: the WHOLE chain, not just 2.0.54.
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
      'cron, mandatory) -> 2.0.54.sql first (one maintenance '
      'window, see OWNER-CHECKLIST-2.0.55.md).';
  end if;
  select array_agg(v order by v) into v_missing
    from unnest(array['2.0.49', '2.0.50', '2.0.51', '2.0.52',
                      '2.0.53', '2.0.54']) as v
   where not exists (select 1 from public.schema_migrations sm
                      where sm.version = v);
  if v_missing is not null then
    raise exception
      'order guard: migration chain incomplete, missing: %. '
      'Run the missing files in order first (49 -> 50 -> 51 '
      '-> 52 -> 53 -> unschedule retention cron -> 54), one '
      'maintenance window, see OWNER-CHECKLIST-2.0.55.md.',
      array_to_string(v_missing, ', ');
  end if;
  foreach t in array array['profiles', 'feedback', 'reports']
  loop
    if to_regclass('public.' || t) is null then
      raise exception 'order guard: table public.% missing; '
        'base schema (2.0.49-2.0.54) not applied', t;
    end if;
  end loop;
  if to_regclass('public.public_profiles') is null
     or to_regprocedure('public._is_admin()') is null then
    raise exception 'order guard: public_profiles view or '
      '_is_admin() missing; 2.0.54 not really applied';
  end if;
end $$;

-- Migration-time helpers (pg_temp: gone at session end, never
-- part of the app schema), as in 2.0.53/2.0.54.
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
        '2.0.49-2.0.54 not really applied', c;
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------
-- 1. IP resolution helpers (pure, unit-tested in section 6).
-- _ip_normalise: trim, strip zone id / brackets / port,
-- validate as inet, return the canonical host form or null.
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

-- cf-connecting-ip first; else LAST non-empty
-- x-forwarded-for entry; else the TCP peer fallback.
-- A garbage last XFF entry yields the fallback, never an
-- earlier (client-controlled) entry.
create or replace function public._feedback_ip_from_headers(
  p_headers jsonb, p_fallback text)
returns text language plpgsql immutable
set search_path = public as $$
declare
  v_ip text;
  v_parts text[];
  v_last text;
  i int;
begin
  v_ip := public._ip_normalise(
    p_headers ->> 'cf-connecting-ip');
  if v_ip is not null then
    return v_ip;
  end if;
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
  v_ip := public._ip_normalise(v_last);
  if v_ip is not null then
    return v_ip;
  end if;
  return public._ip_normalise(p_fallback);
end $$;
revoke all on function
  public._feedback_ip_from_headers(jsonb, text)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 2. Salt storage: generated once, kept across re-runs.
-- No policies and no client grants: only the table owner
-- (SQL editor / service_role) and SECURITY DEFINER
-- functions owned by it can read the value.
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
    -- Existing salt: keep it (caps must not reset on a
    -- re-run), unless it is somehow short — then strengthen
    -- it by rotating once, which resets the IP cap window.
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

-- Salted, purpose-separated sha256. SECURITY DEFINER so the
-- trigger can read the salt; EXECUTE is revoked from every
-- client role, so nobody can use it as a hashing oracle
-- for candidate IPs through the API.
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
      're-run report_2.0.55.sql to restore it';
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
-- 3. Feedback trigger: 2.0.54 caps, new IP source + hash.
-- ------------------------------------------------------------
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
    -- Authenticated: unchanged cap; no IP hash kept.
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
  -- Anonymous: resolve the sender IP. cf-connecting-ip is
  -- preferred; from x-forwarded-for only the LAST entry
  -- (appended by the nearest proxy) is trusted — the first
  -- entry is whatever the client sent and could frame a
  -- victim IP under the cap (report №8).
  begin
    v_headers := nullif(
      current_setting('request.headers', true), '')::jsonb;
  exception when others then
    v_headers := null;
  end;
  v_ip := public._feedback_ip_from_headers(
    v_headers, host(inet_client_addr()));
  if v_ip is not null then
    v_ip_hash := public._feedback_ip_hash('ip', v_ip);
  end if;
  new.ip_hash := v_ip_hash;
  -- No client fingerprint: derive one from the IP, as in
  -- 2.0.53/2.0.54, so old clients keep a per-sender cap.
  -- Purpose-separated from ip_hash, so the two stored
  -- values never coincide.
  if v_fp is null and v_ip is not null then
    v_fp := 'ip:' || public._feedback_ip_hash('fp', v_ip);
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
-- ip_hash stays server-written only (re-asserted).
revoke insert (ip_hash), update (ip_hash)
  on public.feedback from public, anon, authenticated;

-- ------------------------------------------------------------
-- 4. public_profiles: admin bucket hidden from non-admins.
-- Masking/online/mode/is_admin exactly as in 2.0.54; the
-- only change is the bucket gate for admin rows. The pure
-- helper keeps the logic testable (section 6); EXECUTE for
-- authenticated is required because the view calls it as
-- the querying role — it is pure, it leaks nothing.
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
-- 5. Record 2.0.55, then VERIFY LOGIC inside the
-- transaction. Any RAISE below rolls the WHOLE file back.
-- ------------------------------------------------------------
insert into public.schema_migrations (version) values ('2.0.55')
on conflict (version) do nothing;

do $$
declare
  n int;
  c text;
  r record;
  v_got text;
  v_h1 text; v_h2 text; v_h3 text; v_hfp text;
  v_salt_len int;
begin
  -- Admins: exactly 1, and it is Yasha (as in 2.0.53/54).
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
                      '2.0.53', '2.0.54', '2.0.55']) as v
   where exists (select 1 from public.schema_migrations sm
                  where sm.version = v);
  if n <> 7 then
    raise exception 'verification: schema_migrations chain '
      '49..55 incomplete (% of 7 recorded)', n;
  end if;

  -- LOGIC: IP resolution. Documentation-range IPs only.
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
      ('xff single entry',
       '{"x-forwarded-for":"203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('xff trailing empties skipped',
       '{"x-forwarded-for":"198.51.100.1, 203.0.113.7, , "}'
         ::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('cf empty falls to xff last',
       '{"cf-connecting-ip":"  ",'
       '"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('cf garbage falls to xff last',
       '{"cf-connecting-ip":"not-an-ip",'
       '"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('xff garbage last: fallback, never spoofable first',
       '{"x-forwarded-for":"198.51.100.1, garbage"}'::jsonb,
       '192.0.2.55', '192.0.2.55'),
      ('no headers: fallback',
       '{}'::jsonb, '192.0.2.55', '192.0.2.55'),
      ('null headers: fallback',
       null::jsonb, '192.0.2.55', '192.0.2.55'),
      ('nothing at all: null',
       '{}'::jsonb, null, null),
      ('ipv6 cf canonicalised',
       '{"cf-connecting-ip":'
       '"2001:0db8:0000:0000:0000:0000:0000:0001"}'::jsonb,
       '192.0.2.1', '2001:db8::1'),
      ('ipv4 with port in xff last',
       '{"x-forwarded-for":"198.51.100.1, 203.0.113.7:8443"}'
         ::jsonb,
       '192.0.2.1', '203.0.113.7'),
      ('bracketed ipv6 with port in xff last',
       '{"x-forwarded-for":"198.51.100.1, [2001:db8::2]:443"}'
         ::jsonb,
       '192.0.2.1', '2001:db8::2')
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

  -- LOGIC: bucket gating and age boundaries.
  for r in
    select * from (values
      ('admin bucket hidden from non-admin',
       now(), true, false, false, null::text),
      ('admin bucket visible to admin',
       now(), true, true, false, 'now'),
      ('masked bucket null',
       now(), false, false, true, null::text),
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

  -- Salt storage: present, long, RLS on, no client access.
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

  -- Trigger/view really use the new logic; old in-code
  -- salt and first-entry parsing are gone.
  if not exists (select 1 from pg_trigger
                  where tgname = 'feedback_rate'
                    and tgrelid = 'public.feedback'::regclass
                    and not tgisinternal) then
    raise exception 'verification: feedback_rate trigger '
      'missing on public.feedback';
  end if;
  if pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       not ilike '%_feedback_ip_from_headers%'
     or pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       not ilike '%_feedback_ip_hash%'
     or pg_get_functiondef(
       'public.feedback_rate_limit()'::regprocedure)
       ilike '%md5%'
     or pg_get_functiondef(
       'public._feedback_ip_from_headers(jsonb, text)'
         ::regprocedure) not ilike '%cf-connecting-ip%'
     or pg_get_functiondef(
       'public._feedback_ip_from_headers(jsonb, text)'
         ::regprocedure) not ilike '%x-forwarded-for%' then
    raise exception 'verification: feedback IP logic not '
      'wired as expected (or old md5 salt still present)';
  end if;
  if pg_get_viewdef('public.public_profiles'::regclass)
       not ilike '%_last_seen_bucket%' then
    raise exception 'verification: public_profiles does '
      'not use _last_seen_bucket (admin gate missing)';
  end if;

  -- View shape + grants (as in 2.0.54).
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
          'public.feedback', 'ip_hash', 'update') then
    raise exception 'verification: feedback.ip_hash is '
      'client-writable';
  end if;

  raise notice 'verification: 2.0.55 checks passed '
    '(chain 49..55, admins=1, IP logic cf>xff-last, admin '
    'bucket hidden from non-admins, salted sha256 ip_hash '
    'with salt in _server_secrets, helper privileges)';
end $$;

commit;

-- ============================================================
-- Evidence (read-only, after commit — save the output).
-- Expect: migrations ..2.0.55; admin_count=1 and
-- admin_is_owner=true (no admin name/id printed);
-- public_profiles columns with last_seen_bucket and NO
-- last_seen; salt present with length >= 64 (value NOT
-- printed); logic spot-checks all true; admin bucket null
-- under a synthetic non-admin claim; retention cron state
-- as the owner left it (this file does not touch it).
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
  public._feedback_ip_from_headers(
    '{"cf-connecting-ip":"203.0.113.9",'
    '"x-forwarded-for":"198.51.100.1"}'::jsonb,
    '192.0.2.1') = '203.0.113.9' as cf_preferred,
  public._feedback_ip_from_headers(
    '{"x-forwarded-for":"198.51.100.1, 203.0.113.7"}'::jsonb,
    '192.0.2.1') = '203.0.113.7' as xff_last_not_first,
  public._last_seen_bucket(now(), true, false, false)
    is null as admin_bucket_hidden_from_non_admin,
  public._last_seen_bucket(now(), true, true, false)
    = 'now' as admin_bucket_visible_to_admin;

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

-- ip_hash generations on file: 64-hex = 2.0.55 salted
-- sha256; 32-hex = pre-2.0.55 md5 rows (age out via the
-- 1-hour cap window and 365-day feedback retention).
select count(*) filter (
         where ip_hash ~ '^[0-9a-f]{64}$') as ip_hash_sha256,
       count(*) filter (
         where ip_hash ~ '^[0-9a-f]{32}$') as ip_hash_legacy_md5,
       count(*) filter (where ip_hash is null) as ip_hash_null
  from public.feedback
 where user_id is null;

-- Retention cron state (notice only; 2.0.55 never changes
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
