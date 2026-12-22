# TiradA anon — Supabase SQL

## Current migration

**`report_2.0.56.sql`** (audit report №9 on 2.0.55, SQL
items: trust in `cf-connecting-ip` was unverified — if the
edge does not overwrite a client-supplied header it can be
forged and rotated to dodge the per-IP feedback cap, so
2.0.56 caps **both** identities at once: primary
(`cf-connecting-ip`, else last `x-forwarded-for` entry,
else peer; 20/hour as before) and secondary (the
proxy-appended last XFF entry when it differs from cf;
60/hour, because behind real Cloudflare it may be a shared
edge egress — a 20/hour cap there would throttle all anon
feedback). Both salted hashes are stored
(`feedback.ip_hash` + new server-written `ip_hash_alt`) and
each identity is counted in either column. Verification
now also **integration-tests the trigger by real inserts**
inside the transaction — rotating forged cf against one
fixed XFF-last must hit the secondary cap, the first row
must carry both identity hashes — then rolls the
subtransaction back and asserts no self-test row remains;
a pre-exhausted cap is reported honestly instead of
failing or silently passing. Ghost/offline masking and
the admin-bucket gate are re-asserted unchanged;
`_server_secrets` (salt plaintext in the DB — the dump is
a secret) is re-verified client-inaccessible). One
transaction, idempotent: re-running **this** file is safe
and preserves the salt and the retention cron state. It
aborts unless the whole chain 2.0.49–2.0.55 is recorded in
`public.schema_migrations`, and its verification RAISES
(whole file rolls back) if admins ≠ 1 or any
logic/storage/privilege/integration check fails. Admin is
only **prydmn7@gmail.com** (`is_admin` flag + that auth
email; nickname never grants admin). Compatible with the
2.0.55 and 2.0.56 clients (`ip_hash_alt` is server-written
only, no client reads it).

`preflight-2.0.56.sql` is the read-only pre-window dump
(friendships status values grouped, `user_stickers` shape,
stored lat/lng count, buckets + object counts, admins,
legacy grants/policies, pg_cron state, feedback/header
state per report №9). It replaces `preflight-2.0.54.sql`,
whose name lagged the window version (report №9) — the old
file was removed so the delivery carries exactly one
preflight. Run it on prod before the window and save the
output; STOP conditions are in its header and checklist
§0. On the old schema without `profiles.is_admin` it still
checks the admin auth account and profile row (report №8
К3 fix, kept). Whether the edge overwrites a forged
`cf-connecting-ip` cannot be read from SQL — the owner's
forged-header anon feedback test is checklist §0/§5.

Owner decisions recorded 2026-12-20 (checklist): pending
friend requests are **not** migrated; `events` are **not**
public; `mode`/`is_admin` stay visible in `public_profiles`
for the admin badge; the song stays in the client contrary
to the audit. **Open conflict (report №9 К1):** the orange
gradient `#E8301E → #FF6A1A` stayed in the client a fourth
release running, but the owner charter says «без
оранжевого». The gradient is **not changed in 2.0.56** and
the decision is **still open, not closed**: the owner must
either change it to `#7A0C12 → #E11D1D` or amend the
charter in writing. Until then it stays an open item in
every report.

## The one maintenance plan (no other order)

Prod was on the old schema at the 2026-12-20 audit
(migrations 49–53 not applied), and the current client has
no fallbacks — it breaks on the old schema, and the SQL
chain breaks old clients' direct reads. So there is exactly
one order, in one maintenance window
(full steps: `OWNER-CHECKLIST-2.0.56.md`):

```
1. preflight-2.0.56.sql on prod (read-only, save output;
   friendships statuses recognised, admins — checked even
   on the old schema — buckets, feedback state)
   + owner's forged-header anon feedback test
   (checklist §0; record the result — a forgeable
   cf-connecting-ip is not a STOP, 2.0.56 caps the
   unforgeable XFF-last identity too)
2. Backup + verified restore (sha256 of the dump recorded)
   + copy of the files of ALL buckets, public AND private
   (avatars, stickers, place-photos, chat-media,
   place-photos-private), with a sha256 manifest verified
   against the preflight object counts — private buckets
   are mandatory, not optional
3. Chain, in order, stop on any error:
   report_2.0.49.sql → report_2.0.50.sql →
   report_2.0.51.sql → report_2.0.52.sql →
   report_2.0.53.sql →
   *** MANDATORY immediately after 53 (report №8 К2):
       select cron.unschedule('tirada-cleanup-old-data');
       and verify the job is gone, BEFORE 54 ***
   → report_2.0.54.sql → report_2.0.55.sql →
   report_2.0.56.sql
   (53 schedules retention cron ACTIVE at 04:23 UTC; the
   unschedule above is what makes crossing that time or a
   54 rollback safe; 54 recreates the job disabled, 55 and
   56 do not touch it)
4. Retention dry-run reviewed, only then cron enabled
5. Verification/evidence dump saved (54 + 55 + 56 post-commit
   queries + pg_policies / grants / storage.buckets);
   privacy policy updated re anonymised reports
   (checklist §4) before the client ships
6. Two-account test (checklist §5)
7. ONLY THEN the window's client to everyone
8. After the client is published: min_version = the
   published client version (admin_set_setting — not
   automatically the SQL version), maintenance off
```

Never ship the client before the chain (report №9 К2);
never raise
`min_version` before the client is published (old clients
would be told to update to a version that does not exist).
During the window the app may be down or fail closed —
that is expected and announced, not a reason to reorder.
In the same window, outside SQL: send-fcm with real call
authorization + redeploy, Auth settings, old public DM
objects cleaned via the Storage API with old URLs verified
dead, Telegram invite rotated (checklist §4).

## Layout

- Delivery folder `app-flutter/supabase-sql/` contains
  exactly one level, no nesting, no duplicates:
  `report_2.0.49.sql`, `report_2.0.50.sql`,
  `report_2.0.51.sql`, `report_2.0.52.sql`,
  `report_2.0.53.sql`, `report_2.0.54.sql`,
  `report_2.0.55.sql`, `report_2.0.56.sql`,
  `preflight-2.0.56.sql`, `README.md`,
  `OWNER-CHECKLIST-2.0.56.md` (the only checklist and the
  only preflight — the 2.0.55 checklist and
  `preflight-2.0.54.sql` were removed per report №9).
  There is no
  `supabase-sql/supabase-sql/` inside the delivery.
- Archive folder `tirada-anon/supabase-sql/` keeps every
  older SQL file as history; mirror the current files there
  when packaging a release. Old files are not deleted and
  must not be re-run (table below).

Check before the window (from the delivery folder):

```bash
ls -1
find . -name 'report_2.0.56.sql'   # exactly one result
test ! -d supabase-sql && echo OK  # no nested folder
sha256sum report_2.0.56.sql report_2.0.55.sql \
  preflight-2.0.56.sql
```

## ⚠️ DO NOT RE-RUN old SQL files

Every file below is **archival / do-not-rerun** once the
chain has passed it. Re-running any of them after 2.0.56
rolls back protections. They stay only as history of what
was applied, in this order:

| File | Status |
|---|---|
| `daily_drops.sql` | ⛔ do-not-rerun — hardcoded write account, removed by 2.0.53 |
| `feedback.sql` | ⛔ do-not-rerun (historical) |
| `push_log.sql` | ⛔ do-not-rerun (historical) |
| `pings_kinds_2.0.36.sql` | ⛔ do-not-rerun — narrows the pings kind constraint |
| `privacy_and_delete_2.0.41.sql` | ⛔ do-not-rerun (historical) |
| `urgent_2.0.42.sql` | ⛔ do-not-rerun — reopens broad chat-media read |
| `report_2.0.44.sql` | ⛔ do-not-rerun (superseded by 2.0.49+) |
| `report_2.0.45.sql` | ⛔ do-not-rerun — rolls back locations/delete |
| `report_2.0.46.sql` | ⛔ do-not-rerun — resets is_admin by old rule |
| `report_2.0.47.sql` | ⛔ do-not-rerun — resets is_admin by old rule |
| `report_2.0.48.sql` | ⛔ do-not-rerun (superseded by 2.0.49+) |
| `report_2.0.49.sql` | ⛔ do-not-rerun after 2.0.50+ — restores unmasked view + anon app_settings |
| `report_2.0.50.sql` | ⛔ do-not-rerun after 2.0.51+ — restores last_seen in the view |
| `report_2.0.51.sql` | ⛔ do-not-rerun after 2.0.52+ — its objects are re-asserted later |
| `report_2.0.52.sql` | ⛔ do-not-rerun after 2.0.53 — reopens legacy/app_settings/locations, loosens buckets |
| `report_2.0.53.sql` | ⛔ do-not-rerun after 2.0.54 — re-activates retention cron, drops the IP feedback cap, restores deleting target reports |
| `report_2.0.54.sql` | ⛔ do-not-rerun after 2.0.55 — restores first-entry x-forwarded-for, in-code md5 salt and admin bucket for everyone; re-disables retention cron |
| `report_2.0.55.sql` | ⛔ do-not-rerun after 2.0.56 — restores cf-connecting-ip-only trust and silently drops the dual-identity cap (ip_hash_alt stops being written) |
| `preflight-2.0.56.sql` | ✅ read-only, safe to re-run any time |
| `report_2.0.56.sql` | ✅ current; idempotent, safe to re-run (keeps the ip_hash salt, does not touch retention cron) |

New server changes go in a **new** `report_2.0.57.sql`
(next version), never by editing or re-running an old
file. Each new file: one transaction, idempotent, order
guard on the whole `schema_migrations` chain, records its
own version, verification that raises instead of noticing
and tests logic where it can, not only shape.

## Notes that bite if forgotten

- `cleanup_old_data()` with no argument is a **dry-run**
  (counts only). Deletion is `cleanup_old_data(false)`,
  capped at 10 000 rows per table per run. 2.0.53 schedules
  the pg_cron job **active** — unschedule it immediately
  after 53, before 54 (mandatory, report №8 К2; checklist
  §2). After 2.0.54 the job exists **disabled**; enable it
  only after reviewing a dry-run:
  `select cron.alter_job(jobid, active := true) from
  cron.job where jobname = 'tirada-cleanup-old-data';`
  Re-running 2.0.55/2.0.56 does not touch the job;
  re-running 2.0.54 after 55 or 2.0.55 after 56 is
  forbidden (table above).
- `public_profiles.online` is server-computed:
  `online=true AND last_seen > now() - 5 minutes`, ghost/
  offline masked as before. `last_seen` is never exposed;
  `last_seen_bucket` is `now` ≤5 min, `hour` ≤1 h,
  `today` ≤24 h, `recent` ≤30 days, else null (masked
  rows: null; **the admin's bucket is null for non-admin
  viewers since 2.0.55**). `mode`/`is_admin` are visible
  to every authenticated user by owner decision (admin
  badge).
- Exact coordinates live only in `profile_locations`
  (mutual-only `locations_approx()`, audited admin
  emergency lookup). `profiles.lat/lng`, where the legacy
  columns exist, are zeroed by 2.0.54 and not
  client-readable/writable; verification RAISES if any
  non-null value remains stored.
- Anon feedback is capped by fingerprint (5/hour) **and**
  IP simultaneously; duplicate text 3/hour per fingerprint.
  Since 2.0.56 there are **two** IP identities (report №9):
  primary = `cf-connecting-ip` first, else the **last**
  `x-forwarded-for` entry (the first is client-supplied and
  spoofable), else `inet_client_addr()` — cap 20/hour
  (shared-NAT aware), duplicates 5/hour; secondary = the
  last XFF entry when a valid cf differs from it — cap
  60/hour, duplicates 15/hour. The secondary identity is
  the proxy-appended one a client cannot forge, so
  rotating a forged `cf-connecting-ip` (if the edge passes
  it through) still hits the secondary cap; 60 not 20
  because behind real Cloudflare that entry may be a
  shared edge egress. Each identity is counted in either
  hash column (`feedback.ip_hash` / `ip_hash_alt`, both
  server-written only); raw IPs are never stored. If the
  owner's header test shows XFF-last **is** the real client
  address here, a future file can tighten 60 → 20. The
  salt is a random 64-hex value generated once (2.0.55)
  into `public._server_secrets` (RLS on, no policies, no
  client grants — never grant it, never print it; it is
  plaintext in the DB, so the dump is a secret). Hash is
  purpose-separated sha256. Re-running 2.0.56 keeps the
  salt; rotating it by hand restarts the per-IP cap
  window. If the salt row is deleted, anon feedback fails
  closed until 2.0.56 is re-run (authenticated feedback is
  unaffected; re-running 2.0.55 for this is forbidden —
  it would drop the dual cap).
- Deleting an account anonymises reports where the user
  was the target (`target_id` null, `target_deleted`
  flag) and keeps the moderation evidence — including the
  reporter's free text (`ref`/`reason`/`admin_note`);
  reports the user filed are deleted with the account.
  The privacy policy must say so honestly (exact RU/HE/EN
  wording: checklist §4); handled reports are deleted by
  retention 365 days after handling.
- Storage backup covers **all** buckets, private included
  (`chat-media`, `place-photos-private`), with a sha256
  manifest reconciled against preflight counts (checklist
  §1). A pg_dump alone restores no Storage files.
- `daily_drops` writes are admin-only after 2.0.53. A
  pipeline on `service_role` is unaffected; a pipeline
  logged in as the old hardcoded user must switch to
  `service_role` or the admin account **before** the window.
- `app_settings`: non-admins read only `telegram_link`,
  `min_version`, `maintenance`, `terms_version`,
  `feature_*`. Never store secrets there anyway.
- `locations_approx()` returns self + mutual follows only;
  Ghost/offline never appear. Exact admin lookup is
  `admin_emergency_location()`, capped at 5/day, logged.
- Rollback is **fix-forward or restore-the-backup**, never
  re-running an older file (checklist §7).
