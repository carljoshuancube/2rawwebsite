// 2Raw service worker: offline shell, notifications and (later) server push.
const CACHE = '2raw-v2';
const SHELL = ['./', './index.html', './data/content.js', './js/config.js', './js/sb.js', './img/logo.jpg', './img/icon-192.png'];
self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).catch(() => {})); self.skipWaiting(); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim())); });
const put = (r, res) => { if (res && res.ok) { const c = res.clone(); caches.open(CACHE).then(k => k.put(r, c)); } return res; };
self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET' || u.origin !== location.origin) return;          // database, uploads and fonts go straight to the network
  if (/\.(mp3|mp4|mov)$/i.test(u.pathname)) return;                       // stream media from the network
  // Pages, scripts and the manifest: newest version first, cached copy when offline.
  if (r.mode === 'navigate' || /\.(html|js|webmanifest)$/i.test(u.pathname) || u.pathname.endsWith('/')) {
    e.respondWith(fetch(r).then(res => put(r, res)).catch(() => caches.match(r).then(hit => hit || caches.match('./index.html'))));
    return;
  }
  // Pictures: cached copy first.
  e.respondWith(caches.match(r).then(hit => hit || fetch(r).then(res => put(r, res))));
});
// Server push (for a push service added later): payload {title, body, url}
self.addEventListener('push', e => {
  let d = {}; try { d = e.data ? e.data.json() : {}; } catch (err) { d = { body: e.data && e.data.text() }; }
  e.waitUntil(self.registration.showNotification(d.title || '2Raw', { body: d.body || 'You have a new message', icon: 'img/icon-192.png', badge: 'img/icon-192.png', data: { url: d.url || './index.html#you' } }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || './index.html#you';
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(list => {
    for (const c of list) { if ('focus' in c) { if (c.navigate) c.navigate(url).catch(() => {}); return c.focus(); } }
    return self.clients.openWindow(url);
  }));
});
