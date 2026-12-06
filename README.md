# S&D – The Shepherd and Dog staff apps

One installable web app (Android, iPhone, Windows) hosted on GitHub Pages, with data in Supabase.
Opening it shows the **S&D** home screen with two apps:

- **Stock** – drinks ordering, stock and daily sales
- **AIs** – action items: scan handwritten or printed task lists, Word, Excel, CSV or PDF files and track them with owners and due dates

One sign-in covers both. Long-press the S&D icon on Android to jump straight to Stock or AIs.

## Files
- `admin.html` – S&D Admin (admins only): team, Stock/AIs access per person, create/reset/remove logins
- `index.html` – S&D home screen (sign-in, install, the two app icons)
- `stock.html` – the Stock app
- `tasks.html` – the AIs (action items) app
- `manifest.webmanifest`, `sw.js`, `*.png` – make it installable as one app
- `setup.sql` – Stock tables (already run)
- `setup-tasks.sql` – AIs table (run once)
- `setup-events.sql` – AIs event categories, General as default (run once)
- `setup-subtasks.sql` – AIs sub-tasks (run once)
- `setup-costs.sql` – locks Stock cost prices to admins / people with "Cost prices" (run once, after setup-admin.sql; backs up first)
- `setup-features.sql` – features belong to their app (Cost prices needs Stock) (run once, after setup-costs.sql)
- `setup-purchases.sql` – AIs Purchases stages: ordered / delivery / received dates (run once)
- `setup-notify.sql` – AIs 🔔 updates + phone push: notifications, settings, devices, task triggers (run once, after deploying `notify`)
- `supabase/functions/notify/index.ts` – sends phone/browser push (no secrets needed; turn OFF "Verify JWT")
- `setup-admin.sql` – admin mode: roles + per-app access enforced by database rules (run once, last)
- `supabase/functions/admin-users/index.ts` – lets admins create/reset/remove logins (turn OFF "Verify JWT")
- `setup-team.sql` – AIs team members + daily WhatsApp reminder schedule (run once, after deploying `reminders`)
- `supabase/functions/reminders/index.ts` – sends WhatsApp reminders via CallMeBot (turn OFF "Verify JWT" for this function)
- `supabase/functions/scan-tasks/index.ts` – reads photos/PDFs of task lists with AI (key kept on the server)

## One-time setup for AIs
1. **Database** – Supabase → SQL Editor → New query → paste `setup-tasks.sql` → Run. Then do the same with `setup-events.sql` (events) and `setup-subtasks.sql` (sub-tasks).
2. **Handwriting reading** (optional, but needed for handwritten photos and PDFs):
   1. Get an AI key – either
      - Google AI Studio (aistudio.google.com) → *Get API key* (free tier; Google may use free-tier data to improve its products), or
      - Claude API (console.anthropic.com) → API keys (pay as you go, roughly 1p per page; data not used for training).
   2. Supabase → Edge Functions → *Deploy a new function* → *Via editor* → name it `scan-tasks` → paste `supabase/functions/scan-tasks/index.ts` → Deploy.
   3. Supabase → Edge Functions → Secrets → add `GEMINI_API_KEY` (or `ANTHROPIC_API_KEY`) with your key.

Without step 2, Word, Excel, CSV and typed/pasted lists still work fully, and photos of clearly printed pages are read with basic on-device text recognition.

Staff logins and app access are managed in the app: S&D home → ⚙ Admin (admins only). Public sign-up is switched off.

All apps share one Supabase database (items, orders, stock, usage, tasks, task_categories, team_members), so any app can use another's data when its user has access.
