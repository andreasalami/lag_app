const APP_SCOPE = self.registration.scope;
const DEFAULT_ICON = new URL("apple-touch-icon.png", APP_SCOPE).href;
const DEFAULT_BADGE = new URL("favicon-48.png", APP_SCOPE).href;
const TOURNAMENT_URL = new URL("#tornei", APP_SCOPE).href;

self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", (event) => event.waitUntil(self.clients.claim()));

self.addEventListener("push", (event) => {
  let payload = {};
  try {
    payload = event.data?.json() ?? {};
  } catch {
    payload = { body: event.data?.text() ?? "Nuovo aggiornamento disponibile." };
  }

  const title = typeof payload.title === "string" ? payload.title : "L'Agro ai Giovani";
  const body = typeof payload.body === "string" ? payload.body : "Nuovo aggiornamento disponibile.";
  const tag = typeof payload.tag === "string" ? payload.tag : "lag-tournament";

  event.waitUntil(
    self.registration.showNotification(title, {
      body,
      icon: DEFAULT_ICON,
      badge: DEFAULT_BADGE,
      tag,
      renotify: true,
    }),
  );
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil(
    (async () => {
      const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
      const tournamentWindow = windows.find((client) => client.url === TOURNAMENT_URL);
      return tournamentWindow ? tournamentWindow.focus() : self.clients.openWindow(TOURNAMENT_URL);
    })(),
  );
});
