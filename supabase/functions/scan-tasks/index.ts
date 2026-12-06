// Supabase Edge Function: scan-tasks
// Reads task lists (handwritten or printed photos, PDFs, or plain text) with an AI model
// and returns structured action items. The AI key stays here on the server, never in the app.
//
// Secrets (Supabase -> Edge Functions -> Secrets), set ONE of:
//   GEMINI_API_KEY      – Google AI Studio key (has a free tier)
//   ANTHROPIC_API_KEY   – Claude API key (pay as you go, about 1p per page)
// Optional: GEMINI_MODEL (default gemini-3.8-flash), CLAUDE_MODEL (default claude-sonnet-5-5)

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });

function prompt(today: string, lists: string[], owners: string[], listHint: string) {
  return `You read task lists for a pub/restaurant team (The Shepherd and Dog, UK) and turn them into action items.
The input may be a photo of a HANDWRITTEN notebook page, a printed page, a PDF, or text taken from Word/Excel.
Handwriting can be messy, pages can be incomplete, cut off or partly crossed out – still extract whatever you can. Minimal data is fine: a task with only a title is valid.

Today is ${today} (UK). Dates are UK style (day before month). When a date has no year, use the next occurrence on or after roughly a month ago from today. A bare day like "1st" means that day in the month that fits the page context (e.g. a page about December), otherwise the current or next month.

Rules:
- One task per actionable line or bullet. Keep the wording short and clean (fix obvious spelling, keep names as written).
- "→ 1st Dec", "by 1st", "before 1st", "due …" give the due date. An arrow followed by nothing useful is just a bullet.
- A trailing name or initials after a dash, e.g. "Floor plan finalising – P.B" or "Stock drinks – Chintu", is the OWNER. Also "Owner: X", "(X)", "X to do …".
- Sub-points under a task:
  * If they are separate things to DO or GET to complete the parent (a checklist, e.g. items to ask a supplier for, things to buy, steps), put them in that task's "subtasks" list.
  * If they are just information (quantities like "Chef → 1+7", "FOH → 3+3+2", descriptions like "White shirt + Black trousers", "Black round or rectangle"), put them in "details".
  * A line like "Drop a mail to Marquee before 1st" followed by a list of items means those items are sub-tasks of that line.
- A note that qualifies the lines above it (e.g. "For All Festive orders") goes into the details of the tasks it refers to, not a task itself.
- Headings such as "25th December", "For 25th", "General", "Bar" are list or section names, not tasks. Put the event/page heading in "list" and a sub-heading in "section".
- Tasks that are about buying or ordering things the pub needs (supplies, equipment, decorations, glasses, crackers, "order …", "buy …", "get …") go in list "Purchases" unless the page clearly belongs to an event.
- A completely crossed-out line: include it with "done": true. Crossed-out single words inside a line: ignore those words.
- If a word is unclear, give your best reading and set "confidence": "low". Never invent owners or dates that are not on the page.
- Match owner and list spellings to these existing ones where they clearly mean the same person/list.
  Existing owners: ${owners.length ? owners.join(", ") : "(none yet)"}
  Existing lists: ${lists.length ? lists.join(", ") : "(none yet)"}
${listHint ? `- The user says these tasks belong to the list "${listHint}" unless the page clearly says otherwise.` : ""}

Reply with JSON only, no other text, in exactly this shape:
{"tasks":[{"title":"","details":"","subtasks":["",""],"owner":"","due":"YYYY-MM-DD or empty","list":"","section":"","done":false,"confidence":"high|medium|low"}]}`;
}

type FileIn = { name?: string; mime: string; data: string };

async function callClaude(key: string, sys: string, files: FileIn[], text: string) {
  const content: unknown[] = [];
  for (const f of files) {
    if (f.mime === "application/pdf") content.push({ type: "document", source: { type: "base64", media_type: f.mime, data: f.data } });
    else content.push({ type: "image", source: { type: "base64", media_type: f.mime, data: f.data } });
  }
  content.push({ type: "text", text: text ? `Text to read:\n"""\n${text}\n"""` : "Read the task list in the attached page(s)." });
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({
      model: Deno.env.get("CLAUDE_MODEL") || "claude-sonnet-5-5",
      max_tokens: 8000,
      system: sys,
      messages: [{ role: "user", content }],
    }),
  });
  const b = await r.json();
  if (!r.ok) throw new Error("Claude: " + (b?.error?.message || r.status));
  return (b.content || []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("");
}

async function callGemini(key: string, sys: string, files: FileIn[], text: string) {
  const parts: unknown[] = files.map((f) => ({ inline_data: { mime_type: f.mime, data: f.data } }));
  parts.push({ text: text ? `Text to read:\n"""\n${text}\n"""` : "Read the task list in the attached page(s)." });
  const model = Deno.env.get("GEMINI_MODEL") || "gemini-3.8-flash";
  const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
    method: "POST",
    headers: { "x-goog-api-key": key, "content-type": "application/json" },
    body: JSON.stringify({
      systemInstruction: { parts: [{ text: sys }] },
      contents: [{ role: "user", parts }],
      generationConfig: { responseMimeType: "application/json", temperature: 0.1 },
    }),
  });
  const b = await r.json();
  if (!r.ok) throw new Error("Gemini: " + (b?.error?.message || r.status));
  return (b.candidates?.[0]?.content?.parts || []).map((p: { text?: string }) => p.text || "").join("");
}

function parseOut(s: string) {
  const a = s.indexOf("{"), z = s.lastIndexOf("}");
  if (a < 0 || z < 0) return { tasks: [] };
  try { const o = JSON.parse(s.slice(a, z + 1)); return { tasks: Array.isArray(o.tasks) ? o.tasks : [] }; }
  catch { return { tasks: [] }; }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);

  // Only signed-in staff may use this (stops strangers spending the AI allowance)
  const auth = req.headers.get("authorization") || "";
  const url = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const u = await fetch(`${url}/auth/v1/user`, { headers: { apikey: anon, authorization: auth } });
  if (!u.ok) return json({ error: "not_signed_in" }, 401);

  const claude = Deno.env.get("ANTHROPIC_API_KEY");
  const gemini = Deno.env.get("GEMINI_API_KEY");
  if (!claude && !gemini) return json({ error: "no_key" }, 503);

  try {
    const { files = [], text = "", today = new Date().toISOString().slice(0, 10), lists = [], owners = [], listHint = "" } = await req.json();
    if (!files.length && !String(text).trim()) return json({ tasks: [] });
    const sys = prompt(today, lists.slice(0, 60), owners.slice(0, 60), listHint);
    const out = claude ? await callClaude(claude, sys, files, text) : await callGemini(gemini!, sys, files, text);
    return json({ ...parseOut(out), engine: claude ? "claude" : "gemini" });
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 502);
  }
});
