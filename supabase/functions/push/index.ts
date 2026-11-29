// GetSponga — web push sender.
// GET  ?vapid=1  → { key } public VAPID key (keys are generated once and kept in app_keys; nothing secret leaves the server)
// POST {}        → sends every unsent row in push_outbox to that user's subscriptions. Safe to call from anywhere:
//                  it only drains the queue that the database fills.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" } });

async function keys() {
  const { data } = await db.from("app_keys").select("name, value").in("name", ["vapid_public", "vapid_private"]);
  let pub = data?.find((k) => k.name === "vapid_public")?.value, priv = data?.find((k) => k.name === "vapid_private")?.value;
  if (!pub || !priv) {
    const k = webpush.generateVAPIDKeys();
    await db.from("app_keys").upsert([{ name: "vapid_public", value: k.publicKey }, { name: "vapid_private", value: k.privateKey }], { onConflict: "name", ignoreDuplicates: true });
    const { data: again } = await db.from("app_keys").select("name, value").in("name", ["vapid_public", "vapid_private"]);
    pub = again!.find((x) => x.name === "vapid_public")!.value; priv = again!.find((x) => x.name === "vapid_private")!.value;
  }
  return { pub: pub!, priv: priv! };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const { pub, priv } = await keys();
  if (req.method === "GET") return json({ key: pub });
  if (req.method !== "POST") return json({ error: "method" }, 405);

  webpush.setVapidDetails("mailto:support@getsponga.com", pub, priv);
  const { data: rows } = await db.from("push_outbox").select("*").is("sent_at", null).order("id").limit(200);
  let sent = 0, gone = 0;
  for (const r of rows || []) {
    // claim the row first so parallel calls don't double-send
    const { data: claimed } = await db.from("push_outbox").update({ sent_at: new Date().toISOString() }).eq("id", r.id).is("sent_at", null).select("id");
    if (!claimed?.length) continue;
    const { data: subs } = await db.from("push_subs").select("*").eq("user_id", r.user_id);
    const results: string[] = [];
    for (const s of subs || []) {
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          JSON.stringify({ title: r.title, body: r.body, url: r.url, tag: r.tag }), { TTL: 600, urgency: "high" });
        results.push("ok"); sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode || 0;
        results.push(String(code || "err"));
        if (code === 404 || code === 410) { await db.from("push_subs").delete().eq("endpoint", s.endpoint); gone++; }
      }
    }
    await db.from("push_outbox").update({ result: results.join(",") || "no-subs" }).eq("id", r.id);
  }
  return json({ processed: rows?.length || 0, sent, gone });
});
