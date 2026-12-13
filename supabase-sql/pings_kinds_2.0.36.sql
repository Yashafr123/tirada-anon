-- TiradA anon 2.0.36: allow all ping kinds used by the app.
-- Run once in Supabase Dashboard -> SQL Editor (project tirada-anon).
-- Until this runs, the app encodes the real kind in the sticker
-- column (k:<kind>) on kind='hi' rows, so chat/DM/invites/follow
-- already work; after this migration the app automatically goes
-- back to clean rows on next launch. Safe to run more than once.
alter table public.pings drop constraint if exists pings_kind_check;
alter table public.pings add constraint pings_kind_check
  check (kind in (
    'hi', 'sticker',
    'invite', 'invite_route', 'invite_friend',
    'invite_accepted', 'invite_declined',
    'msg', 'chat', 'react', 'follow', 'system'
  ));
