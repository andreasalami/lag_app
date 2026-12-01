import { appHref, readStorage, writeStorage } from "../../lib/browser";

const DEVICE_KEY_PREFIX = "lag:order-recovery:";
const LEGACY_KEY_PREFIX = "lag:recovery:";

export function validRecoveryToken(token: unknown): token is string {
  return typeof token === "string" && /^[A-Za-z0-9_-]{43}$/.test(token);
}

export function recoveryTokenForOrder(order: { event_id: string; recovery_token?: string }): string | null {
  if (validRecoveryToken(order.recovery_token)) return order.recovery_token;
  const legacyToken = readStorage(LEGACY_KEY_PREFIX + order.event_id);
  return validRecoveryToken(legacyToken) ? legacyToken : null;
}

export function getOrCreateRecoveryToken(eventId: string): string {
  // La chiave precedente poteva provenire da una scheda di recupero importata.
  const key = DEVICE_KEY_PREFIX + eventId;
  const existing = readStorage(key);
  if (validRecoveryToken(existing)) return existing;
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  const token = btoa(String.fromCharCode(...bytes))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
  if (!writeStorage(key, token)) throw new Error("recovery_storage_unavailable");
  return token;
}

// Deve restare identico a public.recovery_order_qr: il server ricalcola il QR
// dal token di recupero e rifiuta la richiesta se non coincide.
export async function recoveryOrderQr(token: string, requestId: string) {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(token),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const bytes = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(requestId.toLowerCase())),
  );
  const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-8${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

export function recoveryLink(token: string) {
  return `${location.origin}${appHref()}#ordina?recupero=${encodeURIComponent(token)}`;
}
