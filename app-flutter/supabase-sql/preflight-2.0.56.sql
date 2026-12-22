-- ============================================================
-- TiradA anon — PRE-FLIGHT for the 49 -> 56 window.
-- READ-ONLY: only SELECTs and DO blocks that SELECT and
-- RAISE NOTICE. No DDL, no DML, nothing is changed.
-- Run on prod BEFORE the maintenance window (SQL editor,
-- whole file), save the full output (result grids AND the
-- Messages/notices tab) with the window log. It is safe to
-- re-run any time; it is also the shape dump the audits
-- asked for (friendships statuses, user_stickers shape,
-- stored lat/lng, buckets, admins).
--
-- How to read it / STOP conditions:
--   * friendships status values: every value must be either
--     an accepted synonym report_2.0.53.sql migrates
--     (accepted/approved/confirmed/active/friends/friend,
--     or boolean true) or a pending/rejected value the
--     owner decided NOT to migrate (pending requests
--     disappear — OWNER-CHECKLIST-2.0.56.md). Any other
--     value = STOP: extend the accepted list in 2.0.53
--     section 2 first, or the window stops at 53 with a
--     rollback (safe, but the window is wasted).
--   * friendships / user_stickers party/owner columns must
--     be recognised by the candidate lists in 2.0.53
--     sections 2/3a/3e; the notices below say so. Not
--     recognised = STOP, dump the shape, extend the lists.
--   * admins: exactly 1 row, prydmn7@gmail.com, with a
--     profiles row. Otherwise 2.0.53-2.0.56 verification
--     RAISES and rolls back — fix before the window. This
--     is checked even on the old schema where
--     profiles.is_admin does not exist yet (report №8 К3):
--     the auth account and its profile row are verified
--     regardless of the is_admin column.
--   * profiles lat/lng non-null count is recorded here;
--     2.0.54 zeroes it and RAISES if any remain.
--   * buckets: note ALL of them — public (avatars,
--     stickers, place-photos) and private (chat-media,
--     place-photos-private) — and object counts. Files of
--     every bucket must be copied before the window with a
--     sha256 manifest (pg_dump has no Storage files);
--     private buckets are mandatory too, not optional.
--   * schema_migrations may not exist yet on the old prod
--     schema — that is expected before 2.0.49, not an error.
--   * feedback/header state (section 9, report №9): anon
--     feedback volume and ip_hash shape are recorded.
--     Whether the edge strips a client-supplied
--     cf-connecting-ip CANNOT be read from the SQL editor
--     (request.headers here is not a client request); the
--     owner's forged-header anon feedback test is in
--     OWNER-CHECKLIST-2.0.56.md §0 (before the window) and
--     §5 (after 2.0.56, comparing ip_hash/ip_hash_alt).
--     A forgeable cf is not a STOP for the window:
--     2.0.56 caps the unforgeable XFF-last identity too.
--     Record the result either way.
-- ============================================================

-- ------------------------------------------------------------
-- 1. Migration state (absent table = old prod schema)
-- ------------------------------------------------------------
select to_regclass('public.schema_migrations') is not null
         as schema_migrations_exists;

do $$
declare r record;
begin
  if to_regclass('public.schema_migrations') is null then
    raise notice 'preflight: schema_migrations absent — prod '
      'is on the pre-2.0.49 schema; the window runs the '
      'whole chain 49 -> 56.';
  else
    for r in execute
      'select version, applied_at from public.schema_migrations '
      'order by applied_at, version'
    loop
      raise notice 'preflight: migration % applied at %',
        r.version, r.applied_at;
    end loop;
  end if;
end $$;

-- ------------------------------------------------------------
-- 2. Legacy table shapes (columns) — friendships,
-- user_stickers and friends. Absent table = no rows here.
-- ------------------------------------------------------------
select table_name, column_name, data_type, is_nullable
  from information_schema.columns
 where table_schema = 'public'
   and table_name in ('friendships', 'events', 'votes',
                      'push_subscriptions', 'user_stickers')
 order by table_name, ordinal_position;

-- Legacy row counts + recognised party/owner columns.
do $$
declare
  t text; n bigint;
  v_req text; v_addr text; v_status text; v_owner text;
begin
  foreach t in array array['friendships', 'events', 'votes',
      'push_subscriptions', 'user_stickers']
  loop
    if to_regclass('public.' || t) is null then
      raise notice 'preflight: legacy % absent (ok).', t;
    else
      execute format('select count(*) from public.%I', t)
        into n;
      raise notice 'preflight: legacy % rows = %', t, n;
    end if;
  end loop;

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
    select column_name into v_status
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'friendships'
       and column_name = any (array[
         'status','state','friendship_status'])
     order by array_position(array[
         'status','state','friendship_status'], column_name)
     limit 1;
    raise notice 'preflight: friendships columns requester=% '
      'addressee=% status=% (null requester/addressee = STOP, '
      'extend 2.0.53 candidate lists before the window)',
      coalesce(v_req, '<none>'), coalesce(v_addr, '<none>'),
      coalesce(v_status, '<none: every row is a friendship>');
  end if;

  if to_regclass('public.user_stickers') is not null then
    select column_name into v_owner
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'user_stickers'
       and column_name = any (array[
         'owner_id','user_id','created_by'])
     order by array_position(array[
         'owner_id','user_id','created_by'], column_name)
     limit 1;
    raise notice 'preflight: user_stickers owner column = % '
      '(<none> = STOP, extend 2.0.53 section 3e first)',
      coalesce(v_owner, '<none>');
  end if;
end $$;

-- ------------------------------------------------------------
-- 3. friendships status values, grouped. THE audit query:
--   select status, count(*) from public.friendships
--    group by 1;
-- run dynamically because the column may be named
-- status/state/friendship_status (or be boolean, or absent).
-- ------------------------------------------------------------
do $$
declare
  v_status text; v_type text; r record; v_known boolean;
begin
  if to_regclass('public.friendships') is null then
    raise notice 'preflight: friendships absent — no status '
      'values to check.';
    return;
  end if;
  select column_name, data_type into v_status, v_type
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'friendships'
     and column_name = any (array[
       'status','state','friendship_status'])
   order by array_position(array[
     'status','state','friendship_status'], column_name)
   limit 1;
  if v_status is null then
    raise notice 'preflight: friendships has no status '
      'column; 2.0.53 treats every row as accepted.';
    return;
  end if;
  raise notice 'preflight: friendships status column % (%) '
    'values:', v_status, v_type;
  for r in execute format(
    'select %I::text as status_value, count(*) as n '
    'from public.friendships group by 1 order by 2 desc, 1',
    v_status)
  loop
    v_known := v_type = 'boolean'
      or lower(btrim(coalesce(r.status_value, ''))) in (
        'accepted','approved','confirmed','active','friends',
        'friend',
        'pending','requested','request','waiting','new',
        'rejected','declined','blocked','cancelled',
        'canceled','ignored','expired');
    raise notice 'preflight:   status % = % row(s)%',
      coalesce(r.status_value, '<null>'), r.n,
      case when v_known then ''
           else '  <-- UNKNOWN: STOP, decide before window'
      end;
  end loop;
  raise notice 'preflight: accepted synonyms migrate to '
    'mutual follows in 2.0.53; pending/rejected do NOT '
    'migrate (owner decision).';
end $$;

-- ------------------------------------------------------------
-- 4. profiles: relevant columns, stored exact lat/lng,
-- online/last_seen freshness inputs, mode mix.
-- ------------------------------------------------------------
select column_name, data_type
  from information_schema.columns
 where table_schema = 'public' and table_name = 'profiles'
   and column_name in ('lat', 'lng', 'online', 'last_seen',
                       'mode', 'is_admin', 'city')
 order by ordinal_position;

do $$
declare
  v_cols text[]; v_where text; n bigint; n_stale bigint;
  r record;
begin
  if to_regclass('public.profiles') is null then
    raise notice 'preflight: profiles absent — STOP, base '
      'schema is not what the chain expects.';
    return;
  end if;
  execute 'select count(*) from public.profiles' into n;
  raise notice 'preflight: profiles rows = %', n;

  select array_agg(column_name order by column_name)
    into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'profiles'
     and column_name in ('lat', 'lng');
  if v_cols is null then
    raise notice 'preflight: profiles.lat/lng columns '
      'absent — no exact coordinates stored on profiles.';
  else
    select string_agg(format('%I is not null', x), ' or ')
      into v_where from unnest(v_cols) as x;
    execute format(
      'select count(*) from public.profiles where %s',
      v_where) into n;
    raise notice 'preflight: profiles rows storing exact '
      'lat/lng = % (2.0.54 zeroes these and RAISES if any '
      'remain)', n;
  end if;

  if exists (select 1 from information_schema.columns
              where table_schema = 'public'
                and table_name = 'profiles'
                and column_name = 'mode') then
    for r in execute
      'select coalesce(mode, ''<null>'') as mode_value, '
      'count(*) as n from public.profiles '
      'group by 1 order by 2 desc, 1'
    loop
      raise notice 'preflight:   mode % = % profile(s)',
        r.mode_value, r.n;
    end loop;
  end if;

  if exists (select 1 from information_schema.columns
              where table_schema = 'public'
                and table_name = 'profiles'
                and column_name in ('online', 'last_seen'))
     and (select count(*) from information_schema.columns
           where table_schema = 'public'
             and table_name = 'profiles'
             and column_name in ('online', 'last_seen')) = 2 then
    execute
      'select count(*) filter (where coalesce(online, false)), '
      'count(*) filter (where coalesce(online, false) and '
      '(last_seen is null or last_seen <= now() - interval '
      '''5 minutes'')) from public.profiles'
      into n, n_stale;
    raise notice 'preflight: online=true rows = %, of which '
      'stale (no fresh last_seen, will show offline after '
      '2.0.54) = %', n, n_stale;
  end if;
end $$;

-- ------------------------------------------------------------
-- 5. Admins: exactly 1, prydmn7@gmail.com, profile present.
-- Report №8 К3: on the old schema profiles.is_admin does
-- not exist yet — that must NOT skip the account/profile
-- check below (it is the main STOP on the real prod).
-- is_admin only gates the count/list of current admins;
-- the prydmn7@gmail.com account + profile row are checked
-- unconditionally.
-- ------------------------------------------------------------
do $$
declare n int; r record; v_has_is_admin boolean;
begin
  v_has_is_admin :=
    to_regclass('public.profiles') is not null
    and exists (select 1 from information_schema.columns
                 where table_schema = 'public'
                   and table_name = 'profiles'
                   and column_name = 'is_admin');
  if to_regclass('public.profiles') is null then
    raise notice 'preflight: profiles absent — STOP, base '
      'schema is not what the chain expects. Still checking '
      'the admin auth account below.';
  elsif not v_has_is_admin then
    raise notice 'preflight: profiles.is_admin absent (old '
      'schema); 2.0.49 adds it, 2.0.53 sets the one admin. '
      'Checking the prydmn7@gmail.com account and its '
      'profile row anyway (report №8 К3).';
  else
    execute 'select count(*) from public.profiles '
            'where is_admin'
      into n;
    raise notice 'preflight: admins (is_admin) = % '
      '(must be exactly 1 after 2.0.53)', n;
    for r in execute
      'select u.email from public.profiles p '
      'join auth.users u on u.id = p.id where p.is_admin'
    loop
      raise notice 'preflight:   admin email=%', r.email;
    end loop;
  end if;
  -- Unconditional: the one admin account and its profile
  -- row must exist before the window, old schema or not.
  if not exists (select 1 from auth.users
                  where lower(email) = 'prydmn7@gmail.com') then
    raise notice 'preflight: STOP — no auth user '
      'prydmn7@gmail.com; 2.0.53-2.0.56 will RAISE.';
  elsif to_regclass('public.profiles') is null then
    raise notice 'preflight: STOP — prydmn7@gmail.com '
      'account exists but profiles table is absent; the '
      'chain cannot set the admin.';
  elsif not exists (
      select 1 from public.profiles p
        join auth.users u on u.id = p.id
       where lower(u.email) = 'prydmn7@gmail.com') then
    raise notice 'preflight: STOP — prydmn7@gmail.com has no '
      'profiles row yet; create it before the window.';
  else
    raise notice 'preflight: admin account '
      'prydmn7@gmail.com exists with a profile row.';
  end if;
end $$;

-- ------------------------------------------------------------
-- 6. Storage buckets + object counts. ALL buckets — public
-- (avatars, stickers, place-photos) AND private
-- (chat-media, place-photos-private) — must have their
-- FILES copied before the window, with a sha256 manifest
-- reconciled against these counts; pg_dump does not
-- contain Storage files. Private buckets are mandatory.
-- ------------------------------------------------------------
select id, public, file_size_limit, allowed_mime_types
  from storage.buckets
 order by id;

select bucket_id, count(*) as objects,
       coalesce(sum(case
         when metadata->>'size' ~ '^[0-9]+$'
         then (metadata->>'size')::bigint else 0 end), 0)
         as total_bytes
  from storage.objects
 group by bucket_id
 order by bucket_id;

-- ------------------------------------------------------------
-- 7. feedback / reports shape (2.0.54 adds ip_hash and
-- target_deleted, 2.0.56 adds ip_hash_alt; absence here
-- is expected pre-window).
-- ------------------------------------------------------------
select table_name, column_name, data_type
  from information_schema.columns
 where table_schema = 'public'
   and table_name in ('feedback', 'reports')
 order by table_name, ordinal_position;

do $$
declare t text; n bigint;
begin
  foreach t in array array['feedback', 'reports', 'follows']
  loop
    if to_regclass('public.' || t) is null then
      raise notice 'preflight: % absent (created by the '
        'chain if it is a base table).', t;
    else
      execute format('select count(*) from public.%I', t)
        into n;
      raise notice 'preflight: % rows = %', t, n;
    end if;
  end loop;
end $$;

-- ------------------------------------------------------------
-- 8. Legacy grants/policies snapshot + pg_cron state.
-- ------------------------------------------------------------
select table_name, grantee, privilege_type
  from information_schema.role_table_grants
 where table_schema = 'public'
   and table_name in ('friendships', 'events', 'votes',
                      'push_subscriptions', 'user_stickers')
   and grantee in ('anon', 'authenticated', 'PUBLIC')
 order by table_name, grantee, privilege_type;

select tablename, policyname, cmd, roles
  from pg_policies
 where schemaname = 'public'
   and tablename in ('friendships', 'events', 'votes',
                     'push_subscriptions', 'user_stickers')
 order by tablename, policyname;

select extname, extversion from pg_extension
 where extname in ('pg_cron', 'pgcrypto')
 order by extname;

do $$
declare r record; v_found boolean := false;
begin
  if exists (select 1 from pg_extension
              where extname = 'pg_cron') then
    for r in execute
      'select jobname, schedule, command, active '
      'from cron.job order by jobname'
    loop
      v_found := true;
      raise notice 'preflight: cron job % schedule=% '
        'active=% command=%', r.jobname, r.schedule,
        r.active, r.command;
    end loop;
    if not v_found then
      raise notice 'preflight: pg_cron enabled, no jobs. '
        '2.0.53 will schedule retention ACTIVE (04:23 UTC); '
        'MANDATORY (report №8 К2): immediately after 2.0.53, '
        'before 2.0.54, run select cron.unschedule('
        '''tirada-cleanup-old-data''); and verify the job is '
        'gone. 2.0.54 recreates it DISABLED.';
    end if;
  else
    raise notice 'preflight: pg_cron not enabled; retention '
      'stays manual, no job is created by the chain.';
  end if;
exception when others then
  raise notice 'preflight: cron.job unreadable (%); check '
    'select jobname, active from cron.job; by hand', sqlerrm;
end $$;

-- ------------------------------------------------------------
-- 9. feedback / header-trust state (report №9). Read-only.
-- Anon volume in the cap windows, ip_hash generations,
-- trigger and _server_secrets presence (NEVER the salt
-- value). On the old prod schema most of this is absent —
-- that is expected, not a STOP. The forged-header test
-- itself is manual (checklist §0/§5): the SQL editor
-- cannot see a client's cf-connecting-ip/x-forwarded-for.
-- ------------------------------------------------------------
do $$
declare
  n bigint; n1 bigint; n2 bigint;
  v_has_ip boolean; v_has_alt boolean;
begin
  if to_regclass('public.feedback') is null then
    raise notice 'preflight: feedback absent — created by '
      'the chain; header test after 2.0.56 only '
      '(checklist §5).';
    return;
  end if;
  select exists (select 1 from information_schema.columns
                  where table_schema = 'public'
                    and table_name = 'feedback'
                    and column_name = 'ip_hash'),
         exists (select 1 from information_schema.columns
                  where table_schema = 'public'
                    and table_name = 'feedback'
                    and column_name = 'ip_hash_alt')
    into v_has_ip, v_has_alt;
  raise notice 'preflight: feedback.ip_hash present=%, '
    'ip_hash_alt present=% (both absent = old schema, '
    'expected before the window)', v_has_ip, v_has_alt;

  if exists (select 1 from information_schema.columns
              where table_schema = 'public'
                and table_name = 'feedback'
                and column_name in ('user_id', 'created_at'))
     and (select count(*) from information_schema.columns
           where table_schema = 'public'
             and table_name = 'feedback'
             and column_name in ('user_id', 'created_at')) = 2 then
    execute
      'select count(*) filter (where user_id is null and '
      'created_at > now() - interval ''1 hour''), '
      'count(*) filter (where user_id is null and '
      'created_at > now() - interval ''24 hours''), '
      'count(*) filter (where user_id is not null and '
      'created_at > now() - interval ''24 hours'') '
      'from public.feedback'
      into n, n1, n2;
    raise notice 'preflight: anon feedback last 1h=%, '
      'last 24h=%; authenticated last 24h=% (a flood '
      'already in progress is worth knowing before the '
      'window, not a STOP by itself)', n, n1, n2;
  end if;

  if v_has_ip then
    execute
      'select count(*) filter (where ip_hash ~ '
      '''^[0-9a-f]{64}$''), '
      'count(*) filter (where ip_hash ~ ''^[0-9a-f]{32}$''), '
      'count(*) filter (where ip_hash is null) '
      'from public.feedback where user_id is null'
      into n, n1, n2;
    raise notice 'preflight: anon ip_hash sha256(64-hex)=%, '
      'legacy md5(32-hex)=%, null=%', n, n1, n2;
  end if;
  if v_has_alt then
    execute
      'select count(*) from public.feedback '
      'where user_id is null and ip_hash_alt is not null'
      into n;
    raise notice 'preflight: anon rows with ip_hash_alt '
      '(secondary identity, 2.0.56+) = %', n;
  end if;

  if exists (select 1 from pg_trigger
              where tgname = 'feedback_rate'
                and tgrelid = 'public.feedback'::regclass
                and not tgisinternal) then
    raise notice 'preflight: feedback_rate trigger present '
      '(2.0.54+ already applied; 2.0.56 re-asserts it with '
      'the dual cap and integration-tests it by inserts).';
  else
    raise notice 'preflight: feedback_rate trigger absent '
      '(expected on the old schema; the chain creates it).';
  end if;

  if to_regclass('public._server_secrets') is null then
    raise notice 'preflight: _server_secrets absent '
      '(expected before 2.0.55; the salt is generated '
      'there and kept by 2.0.56).';
  else
    raise notice 'preflight: _server_secrets present; '
      'client grants=% policies=% (both must be 0 after '
      '2.0.55/2.0.56; salt value is never printed here)',
      (select count(*) from
         information_schema.role_table_grants
        where table_schema = 'public'
          and table_name = '_server_secrets'
          and grantee in ('PUBLIC', 'anon', 'authenticated')),
      (select count(*) from pg_policies
        where schemaname = 'public'
          and tablename = '_server_secrets');
  end if;

  raise notice 'preflight: header trust is NOT decidable '
    'in SQL. Owner: forged-header anon feedback test '
    'before the window (checklist §0) and hash comparison '
    'after 2.0.56 (checklist §5); record whether '
    'cf-connecting-ip was overwritten by the edge.';
end $$;
