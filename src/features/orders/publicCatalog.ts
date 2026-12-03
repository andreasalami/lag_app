import { supabase } from "../../lib/supabaseClient";
import type { OrderingCatalog } from "./types";

const CATALOG_TTL_MS = 10_000;

let cached: { value: OrderingCatalog; validUntil: number } | undefined;
let pending: { fresh: boolean; result: Promise<OrderingCatalog | null> } | undefined;

/** Short per-tab reuse for browsing. Checkout and explicit retries read a fresh catalog. */
export function readOrderingCatalog(fresh = false): Promise<OrderingCatalog | null> {
  if (!fresh && cached && cached.validUntil > Date.now()) return Promise.resolve(cached.value);
  if (pending && (!fresh || pending.fresh)) return pending.result;

  cached = undefined;
  const request = { fresh, result: Promise.resolve().then(fetchCatalog) };
  pending = request;
  return request.result;

  async function fetchCatalog() {
    try {
      const { data, error } = await supabase.rpc("get_ordering_catalog");
      if (error || !data) return null;
      const value = data as OrderingCatalog;
      if (pending === request && value.accepting) {
        cached = { value, validUntil: Math.min(Date.now() + CATALOG_TTL_MS, Date.parse(value.closes_at ?? "")) };
      }
      return value;
    } catch {
      return null;
    } finally {
      if (pending === request) pending = undefined;
    }
  }
}
