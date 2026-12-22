// TiradA anon — send-fcm: real FCM pushes via HTTP v1 API.
// =====================================================================
// v2.0.61 (audit 2.0.60, findings K3/K4/K5 + V1/V2/V4/V5): privacy
// rewrite of the client-event path. What changed and why:
//
//  * Check-in push goes ONLY to mutual follows (follows.active both
//    ways) plus accepted legacy friendships, minus blocks in either
//    direction. It no longer goes to every registered user.
//  * Ghost and offline senders never announce a check-in place.
//    (Before: ghost name was masked but the place was broadcast.)
//  * Client-supplied place_name is IGNORED. There is no server-side
//    places table (places live in the client asset places.json), so
//    the function cannot verify a place name and must not relay
//    free client text as a location. It validates the place_id
//    shape, puts place_id in data (the client resolves the name
//    from its own asset), and uses a neutral body. A server places
//    table / bundled lookup is the follow-up if the place name must
//    return to the lock screen.
//  * Ping push: kind is whitelisted server-side. Kind 'system'
//    from a client is refused (also via the k:<kind> sticker
//    encoding). DM/chat text, invite place text, reaction text and
//    answer text from the ping row are NEVER copied into the push;
//    every kind has a fixed neutral body. Unknown kinds are
//    refused instead of defaulting to «привет».
//  * Blocks (either direction), recipient notification prefs and
//    quiet hours are checked before delivery; sender rate limits
//    apply to ping and check-in events. Prefs/quiet contract:
//    profiles.notif_prefs jsonb, either nested
//    {push:{<category>:bool}, quiet:{on,from,to,tz_offset_min}}
//    or flat client-style keys {notif_<category>, quiet_on,
//    quiet_from, quiet_to, tz_offset_min}. NOTE: that column does
//    not exist in migrations 49-56 yet and client prefs are local
//    SharedPreferences, so until a migration adds the column and
//    the client syncs it, server-side prefs/quiet cannot be
//    enforced; the function logs that fact once per request and
//    still enforces blocks/mode. Recipient mode 'dnd' suppresses.
//  * Dedupe uses the REAL push_log schema (user_id, dedupe_key,
//    sent_at). The old code selected/wrote title/body/created_at,
//    which do not exist, and swallowed the error, so dedupe never
//    worked. Now: check window -> insert claim row -> send ->
//    delete claim on FCM failure. Errors are logged and fail
//    closed (no send) instead of being swallowed. There is no
//    unique constraint on push_log, so the claim is not atomic
//    under concurrent duplicate calls; adding a unique index is
//    a SQL follow-up.
//  * Webhook path: caps on user_ids/tokens, UUID validation,
//    token dedupe, title/body length caps, data-key whitelist,
//    service fields win over client data, constant-time secret
//    comparison. Responses carry counts only — no diagnostics,
//    recipient ids or database error text leave the function.
//  * A device token is deleted only on UNREGISTERED.
//    INVALID_ARGUMENT (often a bad payload) is logged, not fatal
//    to the token.
//
// DEPLOY (owner/developer, manual — not done by this change):
//   supabase functions deploy send-fcm
// Secrets stay as they are: WEBHOOK_SECRET, FCM_SERVICE_ACCOUNT_JSON;
// SUPABASE_URL / SUPABASE_ANON_KEY / SUPABASE_SERVICE_ROLE_KEY are
// auto-injected. No secret values in this file.
// =====================================================================

const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET") ?? "";
const SA_RAW = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON") ?? "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") ?? SERVICE_KEY;

const EVENT_WINDOW_MS = 15 * 60 * 1000; // ping / check-in row freshness
const PRESENCE_WINDOW_MS = 20 * 60 * 1000; // live-presence proof
const MAX_RECIPIENTS = 500;
const MAX_WEBHOOK_TARGETS = 500;
const PING_RATE_PER_MIN = 30; // ping pushes per sender, all recipients
const PING_RATE_PER_RECIPIENT_MIN = 10;
const CHECKIN_RATE_PER_10MIN = 3;
const CHECKIN_DEDUPE_WINDOW_MS = 30 * 60 * 1000;
const PING_DEDUPE_WINDOW_MS = 24 * 60 * 60 * 1000; // one push per ping row
const WEBHOOK_DEDUPE_WINDOW_MS = 2 * 60 * 1000;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// Place ids come from the client asset: "<city>-<n>" or
// "osm-<city>-<n>". Anything else is not a place we announce.
const PLACE_ID_RE = /^(osm-)?[a-z]{2,24}-\d{1,6}$/;

let tokenCache: { token: string; exp: number } | null = null;

function b64url(data: ArrayBuffer | Uint8Array | string): string {
  let bytes: Uint8Array;
  if (typeof data === "string") bytes = new TextEncoder().encode(data);
  else if (data instanceof Uint8Array) bytes = data;
  else bytes = new Uint8Array(data);
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function constantTimeEqual(a: string, b: string): boolean {
  const ea = new TextEncoder().encode(a);
  const eb = new TextEncoder().encode(b);
  let diff = ea.length ^ eb.length;
  const len = Math.max(ea.length, eb.length);
  for (let i = 0; i < len; i++) diff |= (ea[i] ?? 0) ^ (eb[i] ?? 0);
  return diff === 0;
}

async function getAccessToken(sa: { client_email: string; private_key: string }): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  if (tokenCache && tokenCache.exp > now + 60) return tokenCache.token;
  const pem = sa.private_key.replace(/-----BEGIN PRIVATE KEY-----/, "").replace(/-----END PRIVATE KEY-----/, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64url(JSON.stringify({
    iss: sa.client_email,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: "https://oauth2.googleapis.com/token",
    iat: now, exp: now + 3600,
  }));
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${header}.${claims}`));
  const jwt = `${header}.${claims}.${b64url(sig)}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=${jwt}`,
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok || !json.access_token) {
    console.error("send-fcm: oauth failed, status", res.status);
    throw new Error("oauth failed");
  }
  tokenCache = { token: json.access_token, exp: now + (json.expires_in ?? 3600) };
  return tokenCache.token;
}

class RestError extends Error {
  status: number;
  constructor(path: string, status: number) {
    super(`rest ${path.split("?")[0]} -> ${status}`);
    this.status = status;
  }
}

/* PostgREST call that CHECKS the status. The old version returned
   the error body as if it were data, which is how dedupe silently
   never worked. Throws RestError; callers decide fail-open/closed
   explicitly and log. */
async function rest(path: string, init: RequestInit = {}): Promise<any> {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: SERVICE_KEY,
      Authorization: `Bearer ${SERVICE_KEY}`,
      "Content-Type": "application/json",
      ...(init.headers ?? {}),
    },
  });
  const text = await res.text();
  if (!res.ok) {
    console.error("send-fcm: rest failed", path.split("?")[0], res.status, text.slice(0, 200));
    throw new RestError(path, res.status);
  }
  if (!text) return null;
  try { return JSON.parse(text); } catch { return text; }
}

async function callerFromJwt(req: Request): Promise<string | null> {
  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return null;
  try {
    const res = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
      headers: { apikey: ANON_KEY, Authorization: auth },
    });
    if (!res.ok) return null;
    const user = await res.json();
    return typeof user?.id === "string" && UUID_RE.test(user.id) ? user.id : null;
  } catch (e) {
    console.error("send-fcm: callerFromJwt failed", String(e).slice(0, 200));
    return null;
  }
}

type Target = { userId: string | null; token: string };
type DeliverResult = { sent: number; skipped: number; failed: number };

/* Dedupe claim on the real push_log schema. Returns the claim row
   id, "duplicate" if a row inside the window exists, or throws on
   a database error (caller fails closed). */
async function claimDedupe(userId: string, dedupeKey: string, windowMs: number): Promise<number | "duplicate"> {
  const since = new Date(Date.now() - windowMs).toISOString();
  const dup = await rest(
    `push_log?select=id&user_id=eq.${userId}&dedupe_key=eq.${encodeURIComponent(dedupeKey)}&sent_at=gte.${since}&limit=1`,
  );
  if (Array.isArray(dup) && dup.length) return "duplicate";
  const inserted = await rest("push_log", {
    method: "POST",
    headers: { Prefer: "return=representation" },
    body: JSON.stringify({ user_id: userId, dedupe_key: dedupeKey }),
  });
  const id = Array.isArray(inserted) ? inserted[0]?.id : null;
  if (typeof id !== "number") throw new Error("push_log claim returned no id");
  return id;
}

async function releaseDedupe(claimId: number): Promise<void> {
  try {
    await rest(`push_log?id=eq.${claimId}`, { method: "DELETE" });
  } catch (e) {
    // Logged, not swallowed: a stuck claim suppresses retries for
    // the dedupe window, which is the safe direction.
    console.error("send-fcm: push_log claim release failed", String(e).slice(0, 200));
  }
}

async function deliver(
  sa: { project_id: string; client_email: string; private_key: string },
  targets: Target[],
  title: string,
  body: string,
  type: string,
  data: Record<string, string>,
  dedupeKey: string,
  dedupeWindowMs: number,
): Promise<DeliverResult> {
  const result: DeliverResult = { sent: 0, skipped: 0, failed: 0 };
  if (!targets.length) return result;
  const access = await getAccessToken(sa);

  // Group tokens by user so dedupe is claimed once per recipient,
  // not once per device.
  const byUser = new Map<string, Target[]>();
  for (const tg of targets) {
    const key = tg.userId ?? `token:${tg.token}`;
    const list = byUser.get(key) ?? [];
    list.push(tg);
    byUser.set(key, list);
  }

  const sendOne = async (tg: Target): Promise<boolean> => {
    const res = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
      method: "POST",
      headers: { Authorization: `Bearer ${access}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        message: {
          token: tg.token,
          notification: { title, body },
          // Service fields AFTER data: client/webhook data can
          // never override type/title/body (finding V5).
          data: { ...data, type, title, body },
          android: { priority: "high", notification: { channel_id: "tirada_general_v2", sound: "default", default_vibrate_timings: true } },
        },
      }),
    });
    if (res.ok) return true;
    const json = await res.json().catch(() => ({}));
    const code = String(json?.error?.details?.[0]?.errorCode ?? json?.error?.status ?? "unknown");
    console.error("send-fcm: FCM send failed", res.status, code);
    if (code === "UNREGISTERED") {
      try {
        await rest(`device_tokens?token=eq.${encodeURIComponent(tg.token)}`, { method: "DELETE" });
      } catch (e) {
        console.error("send-fcm: dead token delete failed", String(e).slice(0, 200));
      }
    }
    return false;
  };

  const groups = [...byUser.values()];
  const CONCURRENCY = 10;
  for (let i = 0; i < groups.length; i += CONCURRENCY) {
    await Promise.all(groups.slice(i, i + CONCURRENCY).map(async (group) => {
      const userId = group[0].userId;
      let claimId: number | null = null;
      if (userId) {
        try {
          const claim = await claimDedupe(userId, dedupeKey, dedupeWindowMs);
          if (claim === "duplicate") { result.skipped += group.length; return; }
          claimId = claim;
        } catch (e) {
          // Fail closed: without a working dedupe store we do not
          // send, and the failure is visible in counts and logs.
          console.error("send-fcm: dedupe claim failed, not sending", String(e).slice(0, 200));
          result.failed += group.length;
          return;
        }
      }
      let anySent = false;
      for (const tg of group) {
        if (await sendOne(tg)) { result.sent++; anySent = true; }
        else result.failed++;
      }
      if (!anySent && claimId !== null) await releaseDedupe(claimId);
    }));
  }
  return result;
}

async function targetsForUsers(userIds: string[]): Promise<Target[]> {
  const ids = [...new Set(userIds.filter((id) => UUID_RE.test(id)))].slice(0, MAX_RECIPIENTS);
  if (!ids.length) return [];
  const rows = await rest(`device_tokens?select=user_id,token&user_id=in.(${ids.join(",")})`);
  if (!Array.isArray(rows)) throw new Error("device_tokens read returned non-array");
  const seen = new Set<string>();
  const targets: Target[] = [];
  for (const r of rows) {
    const token = String(r.token ?? "");
    if (!token || seen.has(token)) continue;
    seen.add(token);
    targets.push({ userId: String(r.user_id), token });
  }
  return targets;
}

function freshEnough(iso: unknown, windowMs: number): boolean {
  const t = typeof iso === "string" ? Date.parse(iso) : NaN;
  return Number.isFinite(t) && Date.now() - t <= windowMs && t <= Date.now() + 60 * 1000;
}

type Profile = { name: string; mode: string; bannedUntil: string | null };

async function senderProfile(userId: string): Promise<Profile | null> {
  const rows = await rest(`profiles?select=name,mode,banned_until&id=eq.${userId}&limit=1`);
  if (!Array.isArray(rows) || !rows.length) return null;
  return {
    name: String(rows[0].name ?? ""),
    mode: String(rows[0].mode ?? "visible"),
    bannedUntil: rows[0].banned_until ? String(rows[0].banned_until) : null,
  };
}

function isBanned(p: Profile): boolean {
  return !!p.bannedUntil && Date.parse(p.bannedUntil) > Date.now();
}

/* A ghost's name never leaks; check-in from a ghost is refused
   before this is even used for a place announcement. */
function displayName(p: Profile): string {
  return p.mode === "ghost" || !p.name ? "Призрак" : p.name.slice(0, 60);
}

/* Mutual follows (active both ways) UNION accepted legacy
   friendships. Each source is optional pre/post migration: a
   missing table is logged and treated as empty, but if BOTH reads
   fail the caller gets an empty set and nothing is sent
   (fail closed — never fall back to "everyone"). */
async function friendsAndMutuals(senderId: string): Promise<Set<string>> {
  const out = new Set<string>();
  let anySourceOk = false;
  try {
    const [outgoing, incoming] = await Promise.all([
      rest(`follows?select=to_id&from_id=eq.${senderId}&active=eq.true&limit=1000`),
      rest(`follows?select=from_id&to_id=eq.${senderId}&active=eq.true&limit=1000`),
    ]);
    const followsMe = new Set<string>((incoming as any[]).map((r) => String(r.from_id)));
    for (const r of outgoing as any[]) {
      const id = String(r.to_id);
      if (followsMe.has(id) && id !== senderId && UUID_RE.test(id)) out.add(id);
    }
    anySourceOk = true;
  } catch (e) {
    console.error("send-fcm: follows read failed (pre-migration?)", String(e).slice(0, 200));
  }
  try {
    const [asRequester, asAddressee] = await Promise.all([
      rest(`friendships?select=addressee&requester=eq.${senderId}&status=eq.accepted&limit=1000`),
      rest(`friendships?select=requester&addressee=eq.${senderId}&status=eq.accepted&limit=1000`),
    ]);
    for (const r of asRequester as any[]) {
      const id = String(r.addressee);
      if (id !== senderId && UUID_RE.test(id)) out.add(id);
    }
    for (const r of asAddressee as any[]) {
      const id = String(r.requester);
      if (id !== senderId && UUID_RE.test(id)) out.add(id);
    }
    anySourceOk = true;
  } catch (e) {
    console.error("send-fcm: friendships read failed (legacy table absent?)", String(e).slice(0, 200));
  }
  if (!anySourceOk) console.error("send-fcm: no friendship source readable; check-in recipients empty");
  return out;
}

/* Ids that must not receive from senderId: they blocked the sender
   or the sender blocked them. A failed blocks read fails CLOSED
   for the whole event (throw) — privacy beats delivery. */
async function blockedCounterparties(senderId: string, candidateIds: string[]): Promise<Set<string>> {
  const blocked = new Set<string>();
  if (!candidateIds.length) return blocked;
  const ids = candidateIds.filter((id) => UUID_RE.test(id));
  const [theyBlockedMe, iBlockedThem] = await Promise.all([
    rest(`blocks?select=blocker_id&blocked_id=eq.${senderId}&blocker_id=in.(${ids.join(",")})`),
    rest(`blocks?select=blocked_id&blocker_id=eq.${senderId}&blocked_id=in.(${ids.join(",")})`),
  ]);
  for (const r of theyBlockedMe as any[]) blocked.add(String(r.blocker_id));
  for (const r of iBlockedThem as any[]) blocked.add(String(r.blocked_id));
  return blocked;
}

type RecipientGate = { mode: string; prefs: Record<string, any> | null; prefsKnown: boolean };

/* Recipient mode + notification prefs. profiles.notif_prefs does
   not exist in migrations 49-56 (client prefs are local), so the
   prefs select is attempted separately: if the column is absent
   we log it and mark prefsKnown=false instead of pretending the
   check happened. Mode is always read. */
async function recipientGates(userIds: string[]): Promise<Map<string, RecipientGate>> {
  const gates = new Map<string, RecipientGate>();
  const ids = [...new Set(userIds.filter((id) => UUID_RE.test(id)))];
  if (!ids.length) return gates;
  const rows = await rest(`profiles?select=id,mode&id=in.(${ids.join(",")})`);
  for (const r of rows as any[]) {
    gates.set(String(r.id), { mode: String(r.mode ?? "visible"), prefs: null, prefsKnown: false });
  }
  try {
    const prefRows = await rest(`profiles?select=id,notif_prefs&id=in.(${ids.join(",")})`);
    for (const r of prefRows as any[]) {
      const gate = gates.get(String(r.id));
      if (gate) {
        gate.prefs = (r.notif_prefs && typeof r.notif_prefs === "object") ? r.notif_prefs : {};
        gate.prefsKnown = true;
      }
    }
  } catch (e) {
    console.error(
      "send-fcm: profiles.notif_prefs unreadable — server-side prefs/quiet NOT enforced until migration adds the column",
      String(e).slice(0, 200),
    );
  }
  return gates;
}

function prefEnabled(prefs: Record<string, any>, category: string): boolean {
  const nested = prefs.push && typeof prefs.push === "object" ? prefs.push[category] : undefined;
  if (typeof nested === "boolean") return nested;
  const flat = prefs[`notif_${category}`];
  if (typeof flat === "boolean") return flat;
  return true; // default ON, same as the client toggles
}

function inQuietHours(prefs: Record<string, any>): boolean {
  const quiet = prefs.quiet && typeof prefs.quiet === "object" ? prefs.quiet : null;
  const on = quiet ? quiet.on === true : prefs.quiet_on === true;
  if (!on) return false;
  const from = Number(quiet?.from ?? prefs.quiet_from ?? 23);
  const to = Number(quiet?.to ?? prefs.quiet_to ?? 8);
  if (!Number.isFinite(from) || !Number.isFinite(to) || from === to) return false;
  const offsetMin = Number(quiet?.tz_offset_min ?? prefs.tz_offset_min);
  let hour: number;
  if (Number.isFinite(offsetMin)) {
    hour = new Date(Date.now() + offsetMin * 60 * 1000).getUTCHours();
  } else {
    // No recipient timezone on file: the product's home timezone.
    hour = Number(new Intl.DateTimeFormat("en-GB", {
      hour: "numeric", hour12: false, timeZone: "Asia/Jerusalem",
    }).format(new Date())) % 24;
  }
  return from < to ? (hour >= from && hour < to) : (hour >= from || hour < to);
}

/* Apply blocks + mode + prefs + quiet to a candidate recipient
   list for one notification category. Throws if the blocks read
   fails (fail closed). */
async function filterRecipients(
  senderId: string,
  candidateIds: string[],
  category: string,
): Promise<string[]> {
  const unique = [...new Set(candidateIds)].filter((id) => id !== senderId && UUID_RE.test(id));
  if (!unique.length) return [];
  const blocked = await blockedCounterparties(senderId, unique);
  const gates = await recipientGates(unique);
  return unique.filter((id) => {
    if (blocked.has(id)) return false;
    const gate = gates.get(id);
    if (!gate) return false; // no profile row: do not push blind
    if (gate.mode === "dnd") return false;
    if (gate.prefsKnown && gate.prefs) {
      if (!prefEnabled(gate.prefs, category)) return false;
      if (inQuietHours(gate.prefs)) return false;
    }
    return true;
  }).slice(0, MAX_RECIPIENTS);
}

/* Sender rate limit for check-ins, recorded in push_log under the
   sender's own user_id (push_log has no sender column). Returns
   false when the cap is hit. Throws on DB error (fail closed). */
async function checkinRateOk(senderId: string): Promise<boolean> {
  const since = new Date(Date.now() - 10 * 60 * 1000).toISOString();
  const rows = await rest(
    `push_log?select=id&user_id=eq.${senderId}&dedupe_key=like.rate:checkin:*&sent_at=gte.${since}&limit=${CHECKIN_RATE_PER_10MIN}`,
  );
  if (Array.isArray(rows) && rows.length >= CHECKIN_RATE_PER_10MIN) return false;
  await rest("push_log", {
    method: "POST",
    headers: { Prefer: "return=minimal" },
    body: JSON.stringify({ user_id: senderId, dedupe_key: `rate:checkin:${Date.now()}` }),
  });
  return true;
}

/* Fixed neutral push text per ping kind. NO client text is copied:
   msg/chat bodies, invite place names, reactions and answers all
   stay inside the app. 'system' is deliberately absent — a client
   can never mint a system push. Silent kinds map to null. */
const PING_PUSH: Record<string, [string, string, string] | null> = {
  // kind: [body, notification type, prefs category]
  hi: ["Прислал тебе привет", "friends", "ping"],
  sticker: ["Прислал тебе стикер", "friends", "ping"],
  invite: ["Приглашает тебя встретиться", "invite", "invite"],
  invite_route: ["Приглашает тебя в маршрут на вечер", "invite", "invite"],
  invite_friend: ["Приглашает тебя в друзья", "invite", "invite"],
  invite_accepted: ["Принял твоё приглашение", "invite_answer", "invite_answer"],
  invite_declined: ["Отклонил твоё приглашение", "invite_answer", "invite_answer"],
  msg: ["Новое сообщение", "msg", "msg"],
  chat: ["Новое сообщение в общем чате", "chat", "chat"],
  react: ["Реакция на твоё сообщение", "react", "react"],
  follow: ["Подписался на тебя", "follow", "follow"],
  deal: ["Сейчас в деле", "deal", "deal"],
  deal_off: null,
  unfollow: null,
};

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
  if (!SA_RAW) return Response.json({ error: "push not configured" }, { status: 500 });
  let sa: { project_id: string; client_email: string; private_key: string };
  try {
    sa = JSON.parse(SA_RAW);
  } catch {
    console.error("send-fcm: FCM_SERVICE_ACCOUNT_JSON is not valid JSON");
    return Response.json({ error: "push not configured" }, { status: 500 });
  }
  const payload = await req.json().catch(() => ({} as any));

  // ---- Path 1: webhook secret (server callers only) ----
  const presentedSecret = req.headers.get("x-webhook-secret") ?? "";
  if (WEBHOOK_SECRET && presentedSecret && constantTimeEqual(presentedSecret, WEBHOOK_SECRET)) {
    const userIds: unknown[] = Array.isArray(payload?.user_ids) ? payload.user_ids : [];
    const rawTokens: unknown[] = Array.isArray(payload?.tokens) ? payload.tokens : [];
    const title = typeof payload?.title === "string" ? payload.title.slice(0, 120) : "";
    const body = typeof payload?.body === "string" ? payload.body.slice(0, 300) : "";
    const type = typeof payload?.type === "string" ? payload.type.slice(0, 40) : "general";
    if (!title || !body) return Response.json({ error: "title and body required" }, { status: 400 });
    if (userIds.length > MAX_WEBHOOK_TARGETS || rawTokens.length > MAX_WEBHOOK_TARGETS) {
      return Response.json({ error: "too many targets" }, { status: 400 });
    }
    const validUserIds = userIds.map(String).filter((id) => UUID_RE.test(id));
    if (validUserIds.length !== userIds.length) {
      return Response.json({ error: "bad user_ids" }, { status: 400 });
    }
    const tokenSet = new Set<string>();
    for (const t of rawTokens) {
      const token = typeof t === "string" ? t.trim() : "";
      if (token && token.length <= 512) tokenSet.add(token);
    }
    // Data whitelist: only routing ids, never arbitrary keys.
    const data: Record<string, string> = {};
    if (payload?.data && typeof payload.data === "object") {
      for (const key of ["ping_id", "from_id", "place_id", "kind", "peer_id"]) {
        const v = payload.data[key];
        if (typeof v === "string" && v.length <= 128) data[key] = v;
      }
    }
    try {
      const targets: Target[] = [...tokenSet].map((t) => ({ userId: null, token: t }));
      targets.push(...await targetsForUsers(validUserIds));
      const dedupeKey = "webhook:" + await sha256Hex(`${type}|${title}|${body}`);
      const r = await deliver(sa, targets, title, body, type, data, dedupeKey, WEBHOOK_DEDUPE_WINDOW_MS);
      return Response.json(r);
    } catch (e) {
      console.error("send-fcm: webhook deliver failed", String(e).slice(0, 200));
      return Response.json({ error: "delivery failed" }, { status: 502 });
    }
  }

  // ---- Path 2: signed-in user's JWT (client event calls) ----
  const caller = await callerFromJwt(req);
  if (!caller) return new Response("unauthorized", { status: 401 });
  const event = String(payload?.event ?? "");

  try {
    if (event === "ping") {
      const pingId = String(payload?.ping_id ?? "");
      if (!UUID_RE.test(pingId)) return Response.json({ error: "bad ping_id" }, { status: 400 });
      const rows = await rest(`pings?select=id,from_id,to_id,kind,sticker,created_at&id=eq.${pingId}&limit=1`);
      const ping = Array.isArray(rows) ? rows[0] : null;
      if (!ping) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "ping not found" });
      if (ping.from_id !== caller) return new Response("forbidden", { status: 403 });
      if (!freshEnough(ping.created_at, EVENT_WINDOW_MS)) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "ping too old" });
      }
      const recipient = String(ping.to_id ?? "");
      if (!UUID_RE.test(recipient) || recipient === caller) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "bad recipient" });
      }
      // Real kind may ride in sticker as k:<kind>[|<groupId>] on a
      // kind='hi' row (pre-migration encoding). Whitelist applies
      // to the decoded kind exactly as to the column.
      let realKind = String(ping.kind ?? "");
      const stk = String(ping.sticker ?? "");
      if (stk.startsWith("k:")) realKind = stk.slice(2).split("|")[0];
      if (realKind === "system") {
        console.error("send-fcm: client attempted system ping push, refused");
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "system kind forbidden" }, { status: 403 });
      }
      if (!(realKind in PING_PUSH)) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "unknown kind" });
      }
      const spec = PING_PUSH[realKind];
      if (!spec) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "silent kind" });
      const [body, type, category] = spec;

      const sender = await senderProfile(caller);
      if (!sender) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "no sender profile" });
      if (isBanned(sender)) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "sender banned" });

      // Rate limit on ping pushes (counted on the pings table,
      // which the client cannot inflate without creating rows).
      const sinceMin = new Date(Date.now() - 60 * 1000).toISOString();
      const recent = await rest(
        `pings?select=id&from_id=eq.${caller}&created_at=gte.${sinceMin}&limit=${PING_RATE_PER_MIN + 1}`,
      );
      if (Array.isArray(recent) && recent.length > PING_RATE_PER_MIN) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "rate limited" });
      }
      const recentToRecipient = await rest(
        `pings?select=id&from_id=eq.${caller}&to_id=eq.${recipient}&created_at=gte.${sinceMin}&limit=${PING_RATE_PER_RECIPIENT_MIN + 1}`,
      );
      if (Array.isArray(recentToRecipient) && recentToRecipient.length > PING_RATE_PER_RECIPIENT_MIN) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "rate limited" });
      }

      const allowed = await filterRecipients(caller, [recipient], category);
      if (!allowed.length) {
        return Response.json({ sent: 0, skipped: 1, failed: 0, note: "recipient gated" });
      }
      const targets = await targetsForUsers(allowed);
      const r = await deliver(
        sa, targets, displayName(sender), body, type,
        { ping_id: pingId, from_id: caller, kind: realKind },
        `ping:${pingId}`, PING_DEDUPE_WINDOW_MS,
      );
      return Response.json(r);
    }

    if (event === "checkin_photo" || event === "checkin") {
      // payload.place_name is deliberately never read.
      const sender = await senderProfile(caller);
      if (!sender) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "no sender profile" });
      if (isBanned(sender)) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "sender banned" });
      if (sender.mode === "offline" || sender.mode === "ghost") {
        // Ghost/offline never announce a place — not even to
        // friends, not even with the name masked.
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "sender hidden" });
      }
      let placeId = "";
      if (event === "checkin_photo") {
        const photoId = String(payload?.photo_id ?? "");
        if (!UUID_RE.test(photoId)) return Response.json({ error: "bad photo_id" }, { status: 400 });
        const rows = await rest(
          `place_photos?select=id,user_id,place_id,visibility,created_at&id=eq.${photoId}&limit=1`);
        const photo = Array.isArray(rows) ? rows[0] : null;
        if (!photo) return Response.json({ sent: 0, skipped: 0, failed: 0, note: "photo not found" });
        if (photo.user_id !== caller) return new Response("forbidden", { status: 403 });
        if (!freshEnough(photo.created_at, EVENT_WINDOW_MS)) {
          return Response.json({ sent: 0, skipped: 0, failed: 0, note: "check-in too old" });
        }
        if (photo.visibility !== "public" && photo.visibility !== "friends") {
          return Response.json({ sent: 0, skipped: 0, failed: 0, note: "check-in not shared" });
        }
        placeId = String(photo.place_id ?? "");
      } else {
        placeId = String(payload?.place_id ?? "");
        const rows = await rest(
          `profile_locations?select=updated_at&user_id=eq.${caller}&limit=1`);
        const loc = Array.isArray(rows) ? rows[0] : null;
        if (!loc || !freshEnough(loc.updated_at, PRESENCE_WINDOW_MS)) {
          return Response.json({ sent: 0, skipped: 0, failed: 0, note: "no live presence" });
        }
      }
      if (!PLACE_ID_RE.test(placeId)) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "unknown place" });
      }
      if (!await checkinRateOk(caller)) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "rate limited" });
      }
      const friends = await friendsAndMutuals(caller);
      // Client maps check-in pushes to the 'event' prefs toggle.
      const recipients = await filterRecipients(caller, [...friends], "event");
      if (!recipients.length) {
        return Response.json({ sent: 0, skipped: 0, failed: 0, note: "no eligible recipients" });
      }
      const targets = await targetsForUsers(recipients);
      const r = await deliver(
        sa, targets, displayName(sender),
        "Новая отметка в месте чекина — открой карту", "checkin",
        { place_id: placeId, from_id: caller },
        `checkin:${caller}:${placeId}`, CHECKIN_DEDUPE_WINDOW_MS,
      );
      return Response.json(r);
    }
  } catch (e) {
    // Database/transport failure: logged with context, answered
    // with counts-free generic error. Nothing was sent past the
    // failing step; privacy checks fail closed by construction.
    console.error("send-fcm: event", event, "failed", String(e).slice(0, 300));
    return Response.json({ error: "delivery failed" }, { status: 502 });
  }

  return Response.json({ error: "unknown event" }, { status: 400 });
});
