// ---- Minimal Web Push sender (RFC 8291 aes128gcm encryption + RFC 8292 VAPID), Web Crypto only.
// Works in Deno / Supabase Edge Functions without any npm package.

const _te = new TextEncoder();
const enc = { encode: (s: string) => _te.encode(s) as Uint8Array<ArrayBuffer> };
const b64u = (b: ArrayBuffer | Uint8Array) => {
  const u = b instanceof Uint8Array ? b : new Uint8Array(b);
  let s = ""; for (const c of u) s += String.fromCharCode(c);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const unb64u = (s: string) => {
  const b = atob(s.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((s.length + 3) % 4));
  return Uint8Array.from(b, (c) => c.charCodeAt(0)) as Uint8Array<ArrayBuffer>;
};
const concat = (...a: Uint8Array[]): Uint8Array<ArrayBuffer> => { const o = new Uint8Array(a.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of a) { o.set(x, i); i += x.length; } return o; };

async function hkdf(salt: Uint8Array<ArrayBuffer>, ikm: Uint8Array<ArrayBuffer>, info: Uint8Array<ArrayBuffer>, len: number) {
  const key = await crypto.subtle.importKey("raw", ikm, "HKDF", false, ["deriveBits"]);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt, info }, key, len * 8));
}

type VapidKeys = { publicKey: string; privateJwk: JsonWebKey };

async function generateVapidKeys(): Promise<VapidKeys> {
  const kp = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]) as CryptoKeyPair;
  const pub = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  return { publicKey: b64u(pub), privateJwk: await crypto.subtle.exportKey("jwk", kp.privateKey) };
}

/** Encrypt a payload for one subscription (aes128gcm, single record). */
async function encryptPayload(p256dh: string, auth: string, payload: Uint8Array<ArrayBuffer>, fixed?: { as: CryptoKeyPair; salt: Uint8Array<ArrayBuffer> }) {
  const uaPublic = unb64u(p256dh);
  const authSecret = unb64u(auth);
  const as = fixed ? fixed.as : await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]) as CryptoKeyPair;
  const asPublic = new Uint8Array(await crypto.subtle.exportKey("raw", as.publicKey));
  const uaKey = await crypto.subtle.importKey("raw", uaPublic, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: uaKey }, as.privateKey, 256));
  const ikm = await hkdf(authSecret, shared, concat(enc.encode("WebPush: info\0"), uaPublic, asPublic), 32);
  const salt = fixed ? fixed.salt : crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode("Content-Encoding: aes128gcm\0"), 16);
  const nonce = await hkdf(salt, ikm, enc.encode("Content-Encoding: nonce\0"), 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, concat(payload, new Uint8Array([2]))));
  const rs = new Uint8Array([0, 0, 0x10, 0]); // record size 4096
  return concat(salt, rs, new Uint8Array([asPublic.length]), asPublic, ct);
}

/** VAPID Authorization header value for an endpoint. */
async function vapidAuth(endpoint: string, keys: VapidKeys, subject: string) {
  const aud = new URL(endpoint).origin;
  const header = b64u(enc.encode(JSON.stringify({ typ: "JWT", alg: "ES256" })));
  const claims = b64u(enc.encode(JSON.stringify({ aud, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: subject })));
  const pk = await crypto.subtle.importKey("jwk", keys.privateJwk, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pk, enc.encode(header + "." + claims)));
  return `vapid t=${header}.${claims}.${b64u(sig)}, k=${keys.publicKey}`;
}

type Sub = { endpoint: string; p256dh: string; auth: string };

/** Send one push. Returns the HTTP status (201/200 = sent, 404/410 = subscription gone). */
async function sendPush(sub: Sub, payload: unknown, keys: VapidKeys, subject: string) {
  const body = await encryptPayload(sub.p256dh, sub.auth, enc.encode(JSON.stringify(payload)));
  const r = await fetch(sub.endpoint, {
    method: "POST",
    headers: {
      Authorization: await vapidAuth(sub.endpoint, keys, subject),
      "Content-Encoding": "aes128gcm",
      "Content-Type": "application/octet-stream",
      TTL: "86400",
      Urgency: "normal",
    },
    body,
  });
  await r.body?.cancel();
  return r.status;
}

// ---------------------------------------------------------------------------------------
// Supabase Edge Function: notify
// Sends phone/browser push notifications for AIs updates (the database calls it after a task
// is added, reassigned or changes status). Turn OFF "Verify JWT" for this function.
//   {mode:"key"}         -> the public push key the app needs to subscribe a device
//   {mode:"test"}        -> (signed in) send a test notification to my devices
//   {mode:"send", ids}   -> (from the database) push these new notifications, once each
//                           (AIs updates open the task; Rota updates carry their own url, e.g. rota.html?tab=today)
// Push keys are created automatically on first use and kept in the locked push_config table.

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
// shown to the app so it can tell when this function in Supabase is out of date
const VERSION = "2026-12-08-rota";
const json = (b: Record<string, unknown>, status = 200) => new Response(JSON.stringify({ ...b, v: VERSION }), { status, headers: { ...CORS, "Content-Type": "application/json" } });
const URL_ = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY") || SERVICE;
const APP = Deno.env.get("APP_URL") || "https://pbaddamj.github.io/stock/tasks.html";
const SUBJECT = Deno.env.get("PUSH_SUBJECT") || "https://pbaddamj.github.io/stock/";
const db = (path: string, init: RequestInit = {}) => fetch(`${URL_}/rest/v1/${path}`, {
  ...init, headers: { apikey: SERVICE, authorization: `Bearer ${SERVICE}`, "content-type": "application/json", ...(init.headers || {}) },
});

async function keys(): Promise<VapidKeys> {
  const r = await db("push_config?id=eq.vapid&select=value");
  if (!r.ok) throw new Error("push_config: " + (await r.text()));
  const rows = await r.json();
  if (rows[0]) return rows[0].value;
  const k = await generateVapidKeys();
  await db("push_config", { method: "POST", headers: { Prefer: "resolution=ignore-duplicates" }, body: JSON.stringify({ id: "vapid", value: k }) });
  const again = await (await db("push_config?id=eq.vapid&select=value")).json();
  return again[0]?.value || k;
}

async function pushTo(email: string, payload: Record<string, unknown>, k: VapidKeys) {
  const subs: Sub[] = await (await db(`push_subs?email=eq.${encodeURIComponent(email)}&select=endpoint,p256dh,auth`)).json();
  let sent = 0;
  for (const s of subs) {
    try {
      const st = await sendPush(s, payload, k, SUBJECT);
      if (st === 404 || st === 410) await db(`push_subs?endpoint=eq.${encodeURIComponent(s.endpoint)}`, { method: "DELETE" });
      else if (st < 300) sent++;
    } catch (_) { /* one bad device must not stop the others */ }
  }
  return { devices: subs.length, sent };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const b = await req.json().catch(() => ({}));
    if (b.mode === "key") return json({ publicKey: (await keys()).publicKey });

    if (b.mode === "test") {
      const auth = req.headers.get("authorization") || "";
      const u = await fetch(`${URL_}/auth/v1/user`, { headers: { apikey: ANON, authorization: auth } });
      if (!u.ok) return json({ error: "not_signed_in" }, 401);
      const me = String((await u.json()).email || "").toLowerCase();
      const target = String(b.email || me).trim().toLowerCase();
      // the page that asked for the test (e.g. Rota) is where tapping it goes – only pages of this app
      let link = APP, icon: string | undefined;
      try { const u = new URL(String(b.url || ""), APP); if (b.url && u.origin === new URL(APP).origin) link = u.href; } catch (_) { /* keep AIs */ }
      if (/\/rota\.html/.test(link)) icon = "rota-192.png";
      let payload: Record<string, unknown> = { title: "✅ Notifications are on", body: "You'll get S&D updates on this device.", url: link, tag: "sd-test", icon };
      if (target !== me) { // testing someone else: admins only
        const adm = await fetch(`${URL_}/rest/v1/rpc/is_admin`, { method: "POST", headers: { apikey: ANON, authorization: auth, "content-type": "application/json" }, body: "{}" });
        if (!adm.ok || (await adm.json()) !== true) return json({ error: "admins_only" }, 403);
        const by = String(b.from || me.split("@")[0]).slice(0, 40);
        payload = { title: "✅ Test from " + by, body: "S&D notifications are working on this device.", url: link, tag: "sd-test", icon };
      }
      const res = await pushTo(target, payload, await keys());
      return json({ ok: true, ...res });
    }

    // mode "send": only notifications not yet pushed and made in the last 15 minutes
    const ids = (Array.isArray(b.ids) ? b.ids : []).map(Number).filter(Number.isFinite).slice(0, 500);
    if (!ids.length) return json({ ok: true, sent: 0 });
    const since = new Date(Date.now() - 15 * 60e3).toISOString();
    const rows = await (await db(`notifications?id=in.(${ids.join(",")})&pushed_at=is.null&created_at=gte.${since}&select=*&order=id`)).json();
    if (!Array.isArray(rows) || !rows.length) return json({ ok: true, sent: 0 });
    await db(`notifications?id=in.(${rows.map((r: { id: number }) => r.id).join(",")})`, { method: "PATCH", body: JSON.stringify({ pushed_at: new Date().toISOString() }) });
    const k = await keys();
    type N = { id: number; user_email: string; task_id: string; title: string; body: string; url?: string | null };
    const byUser = new Map<string, N[]>();
    for (const r of rows) byUser.set(r.user_email, [...(byUser.get(r.user_email) || []), r]);
    const ROTA = new URL("rota.html", APP).href;
    let sent = 0;
    for (const [email, all] of byUser) {
      const rota = all.filter((n) => n.url), ais = all.filter((n) => !n.url);
      if (rota.length) {
        const payload = rota.length === 1
          ? { title: rota[0].title, body: rota[0].body, url: new URL(rota[0].url!, APP).href, tag: "rota-" + rota[0].id, icon: "rota-192.png" }
          : { title: `📅 ${rota.length} rota updates`, body: rota.slice(0, 4).map((n) => `${n.title} – ${n.body.split("\n")[0]}`).join("\n") + (rota.length > 4 ? `\n+${rota.length - 4} more` : ""), url: ROTA, tag: "rota-batch", icon: "rota-192.png" };
        sent += (await pushTo(email, payload, k)).sent;
      }
      if (!ais.length) continue;
      const ns = ais;
      const payload = ns.length === 1
        ? { title: ns[0].title, body: ns[0].body, url: `${APP}?task=${encodeURIComponent(ns[0].task_id || "")}`, tag: "sd-" + (ns[0].task_id || ns[0].id) }
        : { title: `🔔 ${ns.length} updates`, body: ns.slice(0, 4).map((n) => `${n.title} – ${n.body}`).join("\n") + (ns.length > 4 ? `\n+${ns.length - 4} more` : ""), url: `${APP}?updates=1`, tag: "sd-batch" };
      sent += (await pushTo(email, payload, k)).sent;
    }
    return json({ ok: true, sent });
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 502);
  }
});
