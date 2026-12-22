// TiradA anon — send-push: DISABLED in 2.0.61.
// =====================================================================
// Audit 2.0.60 finding K6: this Web Push fan-out lived on the
// legacy model and leaked private data:
//   * profile name was sent with no mode check (ghost/offline
//     senders were named);
//   * "online" / "appeared on the map" pushes announced presence
//     to legacy friendships with no blocks/prefs/quiet-hours;
//   * place-photo pushes ignored photo visibility;
//   * arbitrary client-composed events.text was relayed verbatim
//     to friends;
//   * responses returned recipient UUIDs.
// The tables it read (friendships, events, push_subscriptions)
// are legacy: migrations 49-56 move the product to follows /
// blocks / device_tokens, and notification prefs + quiet hours
// have no server-side columns yet (client prefs are local), so
// this function cannot be brought to the send-fcm privacy model
// until those migrations land. Per the 2.0.61 fix prompt it is
// therefore honestly disabled instead of silently continuing on
// stale relations.
//
// Behaviour now: every POST gets 410 with a machine-readable
// reason. Nothing is read from the database, nothing is sent, no
// recipient data is returned. Database webhooks pointing here
// will record the 410 — that is intentional and visible, not a
// silent drop. Remove/disable those webhooks in the dashboard
// when convenient; they are harmless while this stub is deployed.
//
// Re-enabling requires, in one change: follows/blocks-based
// recipients (no legacy friendships/events), mode-aware names
// (ghost never named, ghost/offline presence never announced),
// photo visibility check, fixed server-composed texts (never
// events.text or any client text), prefs + quiet hours from a
// server column, dedupe on push_log (user_id, dedupe_key,
// sent_at), and count-only responses. Until then FCM via
// send-fcm is the only push path.
//
// DEPLOY (owner/developer, manual — not done by this change):
//   supabase functions deploy send-push
// No secrets are read by this stub. Old VAPID/WEBHOOK secrets can
// stay in the project; removing them is the owner's call.
// =====================================================================

Deno.serve((req) => {
  if (req.method !== "POST") {
    return new Response("method not allowed", { status: 405 });
  }
  console.error("send-push: called while disabled (2.0.61); nothing sent");
  return Response.json(
    {
      ok: false,
      disabled: true,
      sent: 0,
      reason: "send-push disabled in 2.0.61 until migrations land; use send-fcm",
    },
    { status: 410 },
  );
});
