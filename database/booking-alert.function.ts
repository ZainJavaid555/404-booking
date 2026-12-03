// 404 Gaming Zone — booking-alert (Supabase Edge Function)
// Deploy with "Verify JWT" OFF. It is safe to call by anyone:
//   GET   -> the public key phones need to subscribe
//   POST  -> sends a notification for every pending booking not alerted yet
//   POST {test:true} with an owner's sign-in -> test notification to that owner
//   POST {cleanup:true} -> deletes payment screenshots older than two days (run daily by cron)
// It keeps no secret in code: the signing keys live in gz_push_keys.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...cors, "Content-Type": "application/json" } });

function pkTime(ms: number) {
  const d = new Date(Number(ms) + 5 * 3600000);
  let h = d.getUTCHours(); const m = d.getUTCMinutes(), ap = h >= 12 ? "PM" : "AM";
  h = h % 12 || 12;
  const days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  return `${days[d.getUTCDay()]} ${d.getUTCDate()}, ${h}${m ? ":" + String(m).padStart(2, "0") : ""} ${ap}`;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

    let { data: k } = await db.from("gz_push_keys").select("*").eq("id", 1).maybeSingle();
    if (!k) {
      const v = webpush.generateVAPIDKeys();
      await db.from("gz_push_keys").insert({ id: 1, public_key: v.publicKey, private_key: v.privateKey });
      ({ data: k } = await db.from("gz_push_keys").select("*").eq("id", 1).maybeSingle());
    }
    if (!k) return json({ error: "keys not ready" }, 500);
    if (req.method === "GET") return json({ publicKey: k.public_key });

    const body = await req.json().catch(() => ({}));

    // POST {cleanup:true}: delete payment screenshots that are no longer needed.
    // Safe for anyone to call: it only ever removes pictures of bookings that
    // ended more than two days ago, and uploads that never became a booking.
    if (body && body.cleanup) {
      const cutoff = Date.now() - 2 * 86400000;
      const bucket = db.storage.from("payment-proofs");
      let removed = 0, orphans = 0; const notes: string[] = [];
      // 1. Screenshots of bookings that ended more than two days ago.
      const { data: oldB, error: e1 } = await db.from("gz_bookings").select("id").lt("end_time", cutoff).limit(5000);
      if (e1) notes.push("bookings:" + e1.message);
      const ids = (oldB || []).map((r: any) => r.id);
      for (let i = 0; i < ids.length; i += 100) {
        const { data: pays, error: e2 } = await db.from("gz_booking_payments").select("id,proof_path")
          .in("booking_id", ids.slice(i, i + 100)).not("proof_path", "is", null);
        if (e2) { notes.push("payments:" + e2.message); break; }
        if (!pays || !pays.length) continue;
        const { error: e3 } = await bucket.remove(pays.map((r: any) => r.proof_path));
        if (e3) { notes.push("remove:" + e3.message); break; }
        const { error: e4 } = await db.from("gz_booking_payments").update({ proof_path: null }).in("id", pays.map((r: any) => r.id));
        if (e4) { notes.push("clear:" + e4.message); break; }
        removed += pays.length;
      }
      // 2. Uploads older than two days that no booking points to.
      const { data: used } = await db.from("gz_booking_payments").select("proof_path").not("proof_path", "is", null);
      const keep = new Set((used || []).map((r: any) => r.proof_path));
      const { data: days, error: e5 } = await bucket.list("", { limit: 1000 });
      if (e5) notes.push("list:" + e5.message);
      const limitDay = new Date(cutoff).toISOString().slice(0, 10);
      for (const d of days || []) {
        if (!/^\d{4}-\d{2}-\d{2}$/.test(d.name) || d.name >= limitDay) continue;
        const { data: files } = await bucket.list(d.name, { limit: 1000 });
        const dead = (files || []).map((f: any) => d.name + "/" + f.name).filter((path: string) => !keep.has(path));
        if (dead.length) { const { error } = await bucket.remove(dead); if (error) notes.push("orphans:" + error.message); else orphans += dead.length; }
      }
      return json({ cleanup: true, removed, orphans, folders: (days || []).length, notes });

    }

    webpush.setVapidDetails("mailto:alerts@404gamingzone.pk", k.public_key, k.private_key);
    let subs: any[] = [];
    let notes: { title: string; body: string; tag: string }[] = [];

    if (body && body.test) {
      const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
      const { data: u } = await db.auth.getUser(token);
      if (!u?.user) return json({ error: "sign in first" }, 401);
      const { data: p } = await db.from("profiles").select("role").eq("id", u.user.id).maybeSingle();
      if (p?.role !== "owner") return json({ error: "owners only" }, 403);
      ({ data: subs } = await db.from("gz_push_subs").select("*").eq("user_id", u.user.id));
      notes = [{ title: "404 alerts are working", body: "New bookings will show up like this.", tag: "test" }];
    } else {
      // Claim the bookings first, so two calls can never alert twice.
      const { data: rows } = await db.from("gz_bookings")
        .update({ alerted_at: new Date().toISOString() })
        .is("alerted_at", null).eq("state", "pending")
        .select("id,booking_no,customer_name,machine_id,start_time,total");
      if (!rows || !rows.length) return json({ bookings: 0, sent: 0 });
      ({ data: subs } = await db.from("gz_push_subs").select("*"));
      // What the customer says they sent is in the payment rows, not on the booking.
      const { data: pays } = await db.from("gz_booking_payments").select("booking_id,amount")
        .in("booking_id", rows.map((r: any) => r.id)).eq("status", "pending");
      const sentFor = (id: string) => (pays || []).filter((p: any) => p.booking_id === id).reduce((n: number, p: any) => n + Number(p.amount), 0);
      const rs = (n: number) => "Rs " + Number(n).toLocaleString("en-PK");
      notes = rows.map((r: any) => ({
        title: `New booking #${r.booking_no} to check`,
        body: `${r.customer_name} · ${r.machine_id} · ${pkTime(r.start_time)} · says sent ${rs(sentFor(r.id))} of ${rs(r.total)}`,
        tag: "bk-" + r.id,
      }));
    }

    let sent = 0, failed = 0;
    for (const n of notes) {
      for (const s of subs || []) {
        try {
          await webpush.sendNotification(
            { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
            JSON.stringify(n), { TTL: 3600, urgency: "high" });
          sent++;
        } catch (e: any) {
          failed++;
          if (e?.statusCode === 404 || e?.statusCode === 410) await db.from("gz_push_subs").delete().eq("id", s.id);
        }
      }
    }
    return json({ bookings: body?.test ? 0 : notes.length, phones: (subs || []).length, sent, failed });
  } catch (e) {
    return json({ error: String((e as Error)?.message || e) }, 500);
  }
});
