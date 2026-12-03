import { afterEach, beforeEach, expect, it, vi } from "vitest";

const { rpc } = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("../../lib/supabaseClient", () => ({ supabase: { rpc } }));

beforeEach(() => {
  vi.resetModules();
  rpc.mockReset();
  vi.useFakeTimers().setSystemTime(new Date("2026-12-03T12:00:00Z"));
});
afterEach(() => vi.useRealTimers());

const catalog = { accepting: true, event_id: "evento", closes_at: "2026-12-03T13:00:00Z", items: [] };
const response = (data: unknown) => ({ data, error: null });

it("deduplicates parallel public reads and refreshes after 10 seconds", async () => {
  rpc.mockResolvedValue(response(catalog));
  const { readOrderingCatalog } = await import("./publicCatalog");
  await Promise.all(Array.from({ length: 20 }, () => readOrderingCatalog()));
  expect(rpc).toHaveBeenCalledOnce();
  vi.advanceTimersByTime(9_999);
  expect(await readOrderingCatalog()).toBe(catalog);
  expect(rpc).toHaveBeenCalledOnce();
  vi.advanceTimersByTime(1);
  await readOrderingCatalog();
  expect(rpc).toHaveBeenCalledTimes(2);
});

it("forces a fresh request after checkout, even while an older read is in flight", async () => {
  let finish: (value: unknown) => void;
  rpc.mockImplementationOnce(
    () =>
      new Promise((resolve) => {
        finish = resolve;
      }),
  );
  const fresh = { ...catalog, items: [{ id: "panino", available_portions: 0 }] };
  rpc.mockResolvedValueOnce(response(fresh));
  const { readOrderingCatalog } = await import("./publicCatalog");
  const old = readOrderingCatalog();
  await Promise.resolve();
  expect(await readOrderingCatalog(true)).toBe(fresh);
  finish!(response(catalog));
  await old;
  expect(await readOrderingCatalog()).toBe(fresh);
  expect(rpc).toHaveBeenCalledTimes(2);
});

it("does not cache a failed or paused catalog and expires a catalog at closing time", async () => {
  const closing = { ...catalog, closes_at: new Date(Date.now() + 2_000).toISOString() };
  rpc
    .mockRejectedValueOnce(new Error("offline"))
    .mockResolvedValueOnce(response({ accepting: false }))
    .mockResolvedValueOnce(response(closing))
    .mockResolvedValueOnce(response(catalog));
  const { readOrderingCatalog } = await import("./publicCatalog");
  expect(await readOrderingCatalog()).toBeNull();
  expect(await readOrderingCatalog()).toMatchObject({ accepting: false });
  expect(await readOrderingCatalog()).toBe(closing);
  vi.advanceTimersByTime(2_000);
  expect(await readOrderingCatalog()).toBe(catalog);
  expect(rpc).toHaveBeenCalledTimes(4);
});
