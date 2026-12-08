// Keeps the S&D app shell (home, Stock, AIs, Rota) available so it opens quickly and installs as an app.
// Data always comes live from Supabase and is never cached here.
const CACHE = 'sd-v37';
const SHELL = ['./', 'index.html', 'stock.html', 'tasks.html', 'rota.html', 'admin.html', 'manifest.webmanifest', 'icon-192.png', 'icon-512.png', 'stock-192.png', 'tasks-192.png', 'rota-192.png'];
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

// Phone / computer notifications for AIs updates
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { title: 'S&D update', body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.getNotifications().then(ns => { try { if (self.navigator.setAppBadge) self.navigator.setAppBadge(ns.length + 1); } catch (_) {} }).catch(() => {}));
  e.waitUntil(self.registration.showNotification(d.title || 'S&D update', {
    body: d.body || '', icon: d.icon || 'tasks-192.png', badge: 'icon-192.png', tag: d.tag || 'sd', renotify: true,
    data: { url: d.url || 'tasks.html' }
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  // a button on the notification (e.g. Rota's Break / Resume) can have its own link
  const d = e.notification.data || {};
  const url = new URL((e.action && d.actions && d.actions[e.action]) || d.url || 'tasks.html', self.registration.scope).href;
  e.waitUntil(clients.matchAll({ type: 'window', includeUncontrolled: true }).then(ws => {
    for (const w of ws) { if ('focus' in w) { return w.focus().then(() => w.navigate ? w.navigate(url) : null).catch(() => clients.openWindow(url)); } }
    return clients.openWindow(url);
  }));
});
