'use strict';
// Service worker: shows push notifications and opens the app when one is tapped.
// It does not cache anything, so the app always loads fresh from the server.

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));

self.addEventListener('push', (event) => {
  let data = {};
  try { data = event.data ? event.data.json() : {}; } catch { /* show a generic notification */ }
  const title = data.title || 'New message';
  // A notification must be shown for every push, or the phone may stop delivering them.
  event.waitUntil(self.registration.showNotification(title, {
    body: data.body || 'You have a new message.',
    icon: '/icons/icon-192.png',
    badge: '/icons/icon-192.png',
    tag: data.channelId || undefined,
    renotify: !!data.channelId,
    data: { url: data.url || '/' },
  }));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const url = new URL(event.notification.data?.url || '/', self.location.origin).href;
  event.waitUntil((async () => {
    const all = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const c of all) {
      if (new URL(c.url).origin === self.location.origin) {
        await c.focus();
        return c.navigate ? c.navigate(url) : undefined;
      }
    }
    return self.clients.openWindow(url);
  })());
});
