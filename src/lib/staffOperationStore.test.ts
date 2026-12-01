import { IDBFactory } from "fake-indexeddb";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const key = "staff-1:counter-order";
const first = { id: "request-1", payload: { qty: 2 } };
const second = { id: "request-2", payload: { qty: 5 } };

describe("staff operation journal", () => {
  beforeEach(() => {
    vi.resetModules();
    vi.stubGlobal("indexedDB", new IDBFactory());
  });

  afterEach(() => vi.unstubAllGlobals());

  it("preserves the original request when separate tabs reserve the same slot concurrently", async () => {
    const firstTab = await import("./staffOperationStore");
    vi.resetModules();
    const secondTab = await import("./staffOperationStore");
    const attempts = await Promise.all([
      firstTab.reserveStaffOperation(key, first),
      secondTab.reserveStaffOperation(key, second),
    ]);
    const winner = attempts.find((attempt) => attempt.reserved);
    expect(attempts.filter((attempt) => attempt.reserved)).toHaveLength(1);
    expect(attempts.map(({ operation }) => operation)).toEqual([winner?.operation, winner?.operation]);
    expect(await firstTab.readStaffOperation(key)).toEqual(winner?.operation);
    expect(await secondTab.readStaffOperation("staff-2:counter-order")).toBeNull();
  });

  it("replays the original payload after a reload if the server response was lost after commit", async () => {
    const initial = await import("./staffOperationStore");
    await initial.reserveStaffOperation(key, first);
    const receipts = new Map<string, { ok: true; data: { display_number: number } }>();
    let committed = 0;
    const commit = ({ id }: typeof first) => {
      if (!receipts.has(id)) receipts.set(id, { ok: true, data: { display_number: ++committed } });
      return receipts.get(id);
    };
    await expect(
      initial.confirmStaffOperation(
        key,
        first,
        async (operation) => {
          commit(operation);
          throw new Error("response_lost");
        },
        initial.isStaffOperationResult,
      ),
    ).rejects.toThrow("response_lost");

    vi.resetModules();
    const restarted = await import("./staffOperationStore");
    const pending = await restarted.readStaffOperation<typeof first.payload>(key);
    expect(pending).toEqual(first);
    expect(await restarted.reserveStaffOperation(key, second)).toEqual({ operation: first, reserved: false });
    expect(
      await restarted.confirmStaffOperation(
        key,
        pending!,
        async (operation) => commit(operation),
        restarted.isStaffOperationResult,
      ),
    ).toEqual({
      receipt: { ok: true, data: { display_number: 1 } },
      pending: null,
    });
    expect(committed).toBe(1);
    expect(await restarted.readStaffOperation(key)).toBeNull();
  });

  it("keeps an ambiguous response and clears a definitive rejection", async () => {
    const journal = await import("./staffOperationStore");
    await journal.reserveStaffOperation(key, first);
    const hasOrderNumber = (data: unknown): data is { display_number: number } =>
      journal.isStaffOperationResult(data) && Number.isSafeInteger(data.display_number);
    for (const invalid of [null, { data: {} }, { ok: true, data: [] }, { ok: true, data: {} }, { ok: false }]) {
      expect(await journal.confirmStaffOperation(key, first, async () => invalid, hasOrderNumber)).toBeNull();
      expect(await journal.readStaffOperation(key)).toEqual(first);
    }
    const rejection = { ok: false, error: "event_closed" };
    expect(await journal.confirmStaffOperation(key, first, async () => rejection, hasOrderNumber)).toEqual({
      receipt: rejection,
      pending: null,
    });
    expect(await journal.reserveStaffOperation(key, second)).toEqual({ operation: second, reserved: true });
  });

  it("cannot erase a newer pending operation when a receipt for the previous one arrives late", async () => {
    const journal = await import("./staffOperationStore");
    await journal.reserveStaffOperation(key, first);
    await journal.clearStaffOperation(key, first.id);
    await journal.reserveStaffOperation(key, second);
    expect(
      await journal.confirmStaffOperation(
        key,
        first,
        async () => ({ ok: true, data: {} }),
        journal.isStaffOperationResult,
      ),
    ).toEqual({
      receipt: { ok: true, data: {} },
      pending: second,
    });
    expect(await journal.readStaffOperation(key)).toEqual(second);
  });
});
