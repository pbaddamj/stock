// Keeps the S&D app shell (home, Stock, AIs) available so it opens quickly and installs as an app.
// Data always comes live from Supabase and is never cached here.
const CACHE = 'sd-v16';
const SHELL = ['./', 'index.html', 'stock.html', 'tasks.html', 'admin.html', 'manifest.webmanifest', 'icon-192.png', 'icon-512.png', 'stock-192.png', 'tasks-192.png'];
self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL))); self.skipWaiting(); });
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))));
  self.clients.claim();
});
self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET') return;
  const u = new URL(e.request.url);
  const lib = /cdnjs\.cloudflare\.com|cdn\.jsdelivr\.net|fonts\.(googleapis|gstatic)\.com/.test(u.host);
  if (u.origin !== location.origin && !lib) return; // Supabase calls go straight to the network
  e.respondWith(fetch(e.request).then(r => {
    const copy = r.clone(); caches.open(CACHE).then(c => c.put(e.request, copy)); return r;
  }).catch(() => caches.match(e.request)));
});
