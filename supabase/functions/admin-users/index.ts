// Supabase Edge Function: admin-users
// Lets S&D admins manage logins from the Admin page: list, create, reset password,
// change login email, remove login. Only callers whose team entry has role "admin" may use it.
// In this function's settings turn OFF "Verify JWT" – the code checks the caller itself.

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const URL_ = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY") || SERVICE;

const adminApi = (path: string, init: RequestInit = {}) =>
  fetch(`${URL_}/auth/v1/admin/${path}`, {
    ...init,
    headers: { apikey: SERVICE, authorization: `Bearer ${SERVICE}`, "content-type": "application/json", ...(init.headers || {}) },
  });

type AuthUser = { id: string; email: string; created_at: string; last_sign_in_at: string | null };

async function allUsers(): Promise<AuthUser[]> {
  const out: AuthUser[] = [];
  for (let page = 1; page <= 20; page++) {
    const r = await adminApi(`users?page=${page}&per_page=200`);
    if (!r.ok) throw new Error("auth: " + (await r.text()).slice(0, 200));
    const b = await r.json();
    const us = (b.users || []) as AuthUser[];
    out.push(...us);
    if (us.length < 200) break;
  }
  return out;
}
const byEmail = async (email: string) => (await allUsers()).find((u) => (u.email || "").toLowerCase() === email.toLowerCase());
const errText = async (r: Response) => { try { const b = await r.json(); return b.msg || b.message || b.error_description || b.error || JSON.stringify(b); } catch { return String(r.status); } };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const auth = req.headers.get("authorization") || "";
  // who is calling, and are they an admin? (checked with the caller's own login)
  const me = await fetch(`${URL_}/auth/v1/user`, { headers: { apikey: ANON, authorization: auth } });
  if (!me.ok) return json({ error: "not_signed_in" }, 401);
  const myEmail = ((await me.json()).email || "").toLowerCase();
  const adm = await fetch(`${URL_}/rest/v1/rpc/is_admin`, { method: "POST", headers: { apikey: ANON, authorization: auth, "content-type": "application/json" }, body: "{}" });
  if (!adm.ok || (await adm.json()) !== true) return json({ error: "admins_only" }, 403);

  try {
    const b = await req.json().catch(() => ({}));
    const email = String(b.email || "").trim().toLowerCase();

    if (b.action === "list") {
      const us = await allUsers();
      return json({ users: us.map((u) => ({ email: (u.email || "").toLowerCase(), last_sign_in_at: u.last_sign_in_at, created_at: u.created_at })) });
    }
    if (!email) return json({ error: "Email is required" }, 400);

    if (b.action === "create") {
      if (String(b.password || "").length < 8) return json({ error: "Password must be at least 8 characters" }, 400);
      const r = await adminApi("users", { method: "POST", body: JSON.stringify({ email, password: b.password, email_confirm: true }) });
      if (!r.ok) return json({ error: await errText(r) }, 400);
      return json({ ok: true });
    }

    const u = await byEmail(email);
    if (!u) return json({ error: "No login exists for " + email }, 404);

    if (b.action === "set_password") {
      if (String(b.password || "").length < 8) return json({ error: "Password must be at least 8 characters" }, 400);
      const r = await adminApi(`users/${u.id}`, { method: "PUT", body: JSON.stringify({ password: b.password }) });
      if (!r.ok) return json({ error: await errText(r) }, 400);
      return json({ ok: true });
    }
    if (b.action === "change_email") {
      const ne = String(b.newEmail || "").trim().toLowerCase();
      if (!ne) return json({ error: "New email is required" }, 400);
      const r = await adminApi(`users/${u.id}`, { method: "PUT", body: JSON.stringify({ email: ne, email_confirm: true }) });
      if (!r.ok) return json({ error: await errText(r) }, 400);
      return json({ ok: true });
    }
    if (b.action === "delete") {
      if (email === myEmail) return json({ error: "You can't remove your own login" }, 400);
      const r = await adminApi(`users/${u.id}`, { method: "DELETE" });
      if (!r.ok) return json({ error: await errText(r) }, 400);
      return json({ ok: true });
    }
    return json({ error: "unknown action" }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 502);
  }
});
