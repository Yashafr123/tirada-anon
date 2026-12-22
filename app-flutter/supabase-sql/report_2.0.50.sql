-- ============================================================
-- TiradA anon 2.0.50 — OWNER SQL (Supabase SQL editor).
-- RUN ORDER: report_2.0.44 -> 45 -> 46 -> 47 -> 48 -> 49 ->
-- THIS FILE, then redeploy Edge Function send-fcm.
-- Idempotent, one transaction: on error nothing is applied.
-- Take a backup first. Admin stays ONLY the owner account
-- (is_admin set by email in 2.0.46/47; nothing here changes it).
--
-- What this file does (audit 2.0.49 client leftovers):
--   * public_profiles view now MASKS ghost/offline identity
--     server-side for everyone except self and the admin
--     (name/avatar/online/last_seen hidden), is_admin kept
--     for the badge/pin;
--   * my_profile() RPC: own full row (stats, favorites, ban,
--     consent) — the only way to read sensitive columns;
--   * leaderboard() RPC: xp number only, never raw stats;
--   * direct SELECT on profiles is cut to safe columns, so
--     ban_reason / accepted_terms_at / favorites / stats of
--     OTHER users are no longer readable via the API.
--     Client 2.0.50 already uses the view + RPCs (with
--     fallbacks), so run this only after 2.0.50 is out;
--   * app_settings 'telegram_link' seed (PUBLIC channel).
--     The private invite link is NOT in this file or the APK
--     anymore: rotate it in Telegram, then set the new link
--     as admin via admin_set_setting('telegram_link', '"https://t.me/+..."')
--     or edit the row in the dashboard. Until then the app
--     button opens the public channel.
-- ============================================================

begin;

-- ---- masked public projection ----
create or replace view public.public_profiles as
  select
    p.id,
    case when masked then null else p.name end as name,
    case when masked then null else p.avatar end as avatar,
    case when masked then null else p.avatar_url end as avatar_url,
    p.mode,
    p.city,
    case when masked then false else p.online end as online,
    case when masked then null else p.last_seen end as last_seen,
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

-- ---- own full row, own eyes only ----
create or replace function public.my_profile()
returns jsonb language sql security definer stable
set search_path = public as $$
  select to_jsonb(p) from public.profiles p where p.id = auth.uid();
$$;
revoke all on function public.my_profile() from public, anon;
grant execute on function public.my_profile() to authenticated;

-- ---- leaderboard: xp only (same formula as client xpOfStats) ----
create or replace function public.leaderboard(p_limit int default 80)
returns table (id uuid, name text, avatar text, avatar_url text,
               mode text, xp int)
language sql security definer stable
set search_path = public as $$
  select p.id,
         case when coalesce(p.mode,'visible') in ('ghost','offline')
                   and not coalesce(p.is_admin,false)
                   and p.id is distinct from auth.uid()
              then null else p.name end,
         case when coalesce(p.mode,'visible') in ('ghost','offline')
                   and not coalesce(p.is_admin,false)
                   and p.id is distinct from auth.uid()
              then null else p.avatar end,
         case when coalesce(p.mode,'visible') in ('ghost','offline')
                   and not coalesce(p.is_admin,false)
                   and p.id is distinct from auth.uid()
              then null else p.avatar_url end,
         p.mode,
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
   order by xp desc
   limit least(greatest(coalesce(p_limit, 80), 1), 200);
$$;
revoke all on function public.leaderboard(int) from public, anon;
grant execute on function public.leaderboard(int) to authenticated;

-- ---- cut direct SELECT on profiles to safe columns ----
-- (RLS policies from 2.0.49 stay; this is column privileges.
--  Insert/update column grants from 2.0.49 are re-asserted.)
revoke select on public.profiles from authenticated;
grant select (id, name, avatar, avatar_url, online, mode, city,
              last_seen, is_admin, app_version)
  on public.profiles to authenticated;

-- ---- telegram_link setting (public fallback seed) ----
insert into public.app_settings (key, value)
values ('telegram_link', '"https://t.me/anoncarmiel"'::jsonb)
on conflict (key) do nothing;

-- admin may rotate the link without a release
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
       or (p_value #>> '{}') !~ '^https://t\.me/[A-Za-z0-9_+/-]{1,100}$' then
      raise exception 'telegram_link must be an https://t.me/ URL';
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

-- ---- verification (read the output) ----
select count(*) as admins from public.profiles where is_admin;
select key, value from public.app_settings where key = 'telegram_link';

commit;
