// Service worker de Gata Maula: solo para los avisos al celular (no guarda nada en caché).
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (err) { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'Gata Maula', {
    body: d.body || '',
    icon: '/icono-192.png',
    badge: '/icono-192.png',
    tag: d.tag,
    data: { url: d.url || '/' },
    actions: d.actions || []
  }));
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  if (e.action === 'despues') return; // queda en la lista de pendientes (Alertas)
  const url = (e.notification.data && e.notification.data.url) || '/';
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((ventanas) => {
    for (const v of ventanas) {
      if ('focus' in v) { v.postMessage({ tipo: 'ir', url }); return v.focus(); }
    }
    return self.clients.openWindow(url);
  }));
});
