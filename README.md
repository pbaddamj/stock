# Shepherd & Dog – Drinks Stock

Drinks ordering, stock and daily sales app for The Shepherd and Dog, Langham.
Installable web app (Android, iPhone, Windows) hosted on GitHub Pages, with data in Supabase.

- `index.html` – the whole app (screens, logic, Supabase connection)
- `manifest.webmanifest`, `sw.js`, `icon-*.png` – make it installable as an app
- `setup.sql` – database tables and security rules (run once in Supabase SQL Editor)

Staff logins are managed in Supabase → Authentication → Users. Public sign-up is switched off.
