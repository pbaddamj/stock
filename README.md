# S&D – The Shepherd and Dog staff apps

One installable web app (Android, iPhone, Windows) hosted on GitHub Pages, with data in Supabase.
Opening it shows the **S&D** home screen with three apps:

- **Stock** – drinks ordering, stock and daily sales
- **AIs** – action items: scan handwritten or printed task lists, Word, Excel, CSV or PDF files and track them with owners and due dates
- **Rota** – weekly (Mon–Sun) rota, clock in/out with a big Break button, hours approval and corrections, leave and unavailable days, daily routine duties, hours reports, and pay (admins only)

One sign-in covers all of them. Long-press the S&D icon on Android to jump straight to Stock, AIs or Rota.

## Files
- `admin.html` – S&D Admin (admins only): team, Stock/AIs access per person, create/reset/remove logins
- `index.html` – S&D home screen (sign-in, install, the two app icons)
- `stock.html` – the Stock app
- `tasks.html` – the AIs (action items) app
- `rota.html` – the Rota app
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
- `setup-rota.sql` – Rota tables, per-person Rota switches, admin-only pay tables and the clock/approve/correct functions (run once, after setup-admin.sql and setup-features.sql)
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

## One-time setup for Rota
1. **Database** – Supabase → SQL Editor → New query → paste `setup-rota.sql` → Run.
2. **Access** – S&D home → ⚙ Admin → switch **Rota** on for each person, then the Rota features a manager needs
   (Build rota, Daily duties, See all staff, Approve hours, Correct hours, Approve leave, Hours reports).
3. **Pub location** – an admin opens Rota → Today *while inside the pub* and taps **Set pub location = here**.
   Clock-ins further than 150 m away (or with location off) are flagged ⚠ for the manager; they are never blocked.
4. **Pay** – Rota → £ Pay → *Pay settings* for each person: hourly rate or annual salary, paid weekly, fortnightly or monthly.
   Pay is admins-only and has no switch: managers never receive rates, salaries, wage cost or payouts (blocked by the database).

Testing: an admin taps **🧪 Test** at the top of Rota to turn test mode on. Everything done while it's on (clock-ins,
breaks, shifts, leave, duties, payouts) is marked 🧪 TEST, test clock-ins can be undone or deleted any time, and
**Clear test data** removes all of it. Turn test mode off before using Rota for real. (Needs setup-rota.sql run again.)
Outside test mode, staff can **Undo clock-in** for 5 minutes after an accidental tap.

How Rota works:
- **Notifications** (staff turn them on from Rota → Today): the new week's rota when it's published, shift added/changed/cancelled in a published week,
  a reminder before each shift (default 2 h; Rota → ⏰ Reminders), leave approved/declined. Managers are told about leave requests and unavailable days.
  Uses the same `notify` function as AIs – redeploy it after this change. Reminders run every 10 minutes from the database schedule.
- Shifts on a day someone is unavailable or on leave are allowed but need an "Add anyway", show in red on the rota, and are listed before publishing.
- **Who's in** (managers and admins): live board of who is on shift, on break, clocked out, not clocked in yet (5 min after their rota'd start), due later, or on leave today.
- Staff clock in/out on their own phone. Breaks are unpaid and taken off. Clock times are set by the server, never typed by staff.
- On Android, a notification with a ☕ Break / ▶ Resume button stays while on shift (staff turn it on from the Today screen).
- Only **approved** hours count for pay. Any correction keeps the original clocked times, who changed them and the reason, and needs approving again.
- Daily duties come from the routine list (✎ Daily list on the Duties tab) and are given to whoever works that area on the rota:
  opening duties to the earliest start, closing duties to the latest finish. Managers can reassign; problems can be raised to AIs with one tap.
