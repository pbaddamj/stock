// Supabase Edge Function: reminders
// Sends WhatsApp reminders through CallMeBot (free).
//   mode "daily" – run every morning by the database schedule: one message per owner listing
//                  their tasks due tomorrow. Safe to call more than once a day: each task is only
//                  reminded once per due date.
//   mode "task"  – a signed-in team member presses Remind on a task.
//   mode "test"  – a signed-in team member sends a test message to a team member.
// IMPORTANT: in this function's settings turn OFF "Verify JWT" (the daily schedule calls it
// without a login). The code below checks the login itself for "task" and "test".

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
const APP = Deno.env.get("APP_URL") || "https://pbaddamj.github.io/stock/tasks.html";

// userAuth: the signed-in person's "Bearer …" token. With it, the database is read with that
// person's normal staff access (same as the app). Without it (daily job) the server key is used.
const db = (path: string, init: RequestInit = {}, userAuth = "") =>
  fetch(`${URL_}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: userAuth ? ANON : SERVICE,
      authorization: userAuth || `Bearer ${SERVICE}`,
      "content-type": "application/json",
      ...(init.headers || {}),
    },
  });
const norm = (s: string) => String(s || "").toLowerCase().replace(/[^a-z0-9]/g, "");
const londonDate = (offsetDays = 0) =>
  new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/London" }).format(new Date(Date.now() + offsetDays * 864e5));
const niceDate = (iso: string) =>
  new Date(iso + "T12:00:00Z").toLocaleDateString("en-GB", { weekday: "short", day: "numeric", month: "short", timeZone: "UTC" });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

type Member = { id: string; name: string; phone: string; callmebot_key: string };
type Sub = { title: string; done: boolean };
type Task = { id: string; title: string; owner: string; due_date: string; list_name: string; subtasks: Sub[]; reminded_due: string | null; priority: string };

async function sendWhatsApp(m: Member, text: string) {
  const phone = String(m.phone || "").replace(/[^\d+]/g, "");
  const u = `https://api.callmebot.com/whatsapp.php?phone=${encodeURIComponent(phone)}&apikey=${encodeURIComponent(m.callmebot_key)}&text=${encodeURIComponent(text)}`;
  const r = await fetch(u);
  const body = await r.text();
  if (!r.ok || /APIKey is invalid|invalid apikey|Error[: ]|blocked|not allowed|paused/i.test(body.replace(/<[^>]+>/g, " ").slice(0, 600)))
    throw new Error("CallMeBot: " + body.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim().slice(0, 160));
}

async function members(userAuth = ""): Promise<Member[]> {
  const r = await db("team_members?select=id,name,phone,callmebot_key", {}, userAuth);
  if (!r.ok) throw new Error("team_members: " + (await r.text()));
  return await r.json();
}
const findMember = (ms: Member[], owner: string) => ms.find((m) => norm(m.name) === norm(owner));

async function signedInEmail(req: Request) {
  const auth = req.headers.get("authorization") || "";
  if (!auth) return null;
  const u = await fetch(`${URL_}/auth/v1/user`, { headers: { apikey: ANON, authorization: auth } });
  if (!u.ok) return null;
  return ((await u.json()).email as string) || "a team member";
}

const stars = (p: string) => (p === "high" ? " ⭐⭐⭐" : "");

function taskLines(t: Task) {
  let s = `• ${t.title}${stars(t.priority)}${t.list_name && !/^(general|regular)$/i.test(t.list_name) ? ` _(${t.list_name})_` : ""}\n`;
  (t.subtasks || []).filter((x) => !x.done).forEach((x) => (s += `   ◦ ${x.title}\n`));
  return s;
}

async function daily() {
  const tomorrow = londonDate(1);
  const r = await db(`tasks?select=id,title,owner,due_date,list_name,subtasks,reminded_due,priority&status=neq.done&due_date=eq.${tomorrow}`);
  if (!r.ok) throw new Error("tasks: " + (await r.text()));
  const tasks: Task[] = (await r.json()).filter((t: Task) => t.owner && t.reminded_due !== t.due_date);
  const ms = await members();
  const groups = new Map<string, Task[]>();
  tasks.forEach((t) => { const k = norm(t.owner); groups.set(k, [...(groups.get(k) || []), t]); });
  const report: Record<string, string> = {};
  for (const ts of groups.values()) {
    const m = findMember(ms, ts[0].owner);
    if (!m || !m.phone || !m.callmebot_key) { report[ts[0].owner] = "skipped – no WhatsApp number or CallMeBot key in Team"; continue; }
    const text = `🔔 *Reminder – The Shepherd and Dog*\nHi ${m.name}, ${ts.length === 1 ? "this is" : "these are"} due *tomorrow (${niceDate(tomorrow)})*:\n\n` +
      ts.map(taskLines).join("") + `\nOpen AIs: ${APP}`;
    try {
      await sendWhatsApp(m, text);
      await db(`tasks?id=in.(${ts.map((t) => `"${t.id}"`).join(",")})`, {
        method: "PATCH", body: JSON.stringify({ reminded_due: tomorrow, last_reminded_at: new Date().toISOString() }),
      });
      report[m.name] = `sent (${ts.length} task${ts.length > 1 ? "s" : ""})`;
    } catch (e) { report[m.name] = "failed – " + (e as Error).message; }
    await sleep(1500);
  }
  return { date: tomorrow, report };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const body = await req.json().catch(() => ({}));
  try {
    if (!body.mode || body.mode === "daily") return json(await daily());

    const who = await signedInEmail(req);
    if (!who) return json({ error: "not_signed_in" }, 401);
    const ua = req.headers.get("authorization") || "";
    const ms = await members(ua);

    if (body.mode === "test") {
      const m = ms.find((x) => x.id === body.memberId);
      if (!m) return json({ error: "not_found" }, 404);
      if (!m.phone) return json({ error: "no_phone" }, 400);
      if (!m.callmebot_key) return json({ error: "no_key" }, 400);
      await sendWhatsApp(m, `✅ Test from The Shepherd and Dog AIs app – WhatsApp reminders are working for ${m.name}.`);
      return json({ ok: true });
    }

    if (body.mode === "task") {
      const r = await db(`tasks?select=id,title,owner,due_date,list_name,subtasks,reminded_due,priority&id=eq.${encodeURIComponent(body.taskId)}`, {}, ua);
      if (!r.ok) throw new Error("tasks: " + (await r.text()));
      const t: Task | undefined = (await r.json())[0];
      if (!t) return json({ error: "not_found" }, 404);
      const m = findMember(ms, t.owner);
      if (!m || !m.phone) return json({ error: "no_phone" }, 400);
      if (!m.callmebot_key) return json({ error: "no_key" }, 400);
      const text = String(body.text || "").slice(0, 1500) ||
        `🔔 *Reminder – The Shepherd and Dog*\nHi ${m.name}, a reminder about:\n\n${taskLines(t)}${t.due_date ? `\nDue: ${niceDate(t.due_date)}` : ""}\n\nOpen AIs: ${APP}`;
      await sendWhatsApp(m, text);
      await db(`tasks?id=eq.${encodeURIComponent(t.id)}`, { method: "PATCH", body: JSON.stringify({ last_reminded_at: new Date().toISOString() }) }, ua);
      return json({ ok: true, to: m.name });
    }
    return json({ error: "unknown mode" }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 502);
  }
});
