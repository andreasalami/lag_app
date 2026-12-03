import { describe, expect, it, vi } from "vitest";
import {
  ORDER_HISTORY_KEY,
  addOrderToHistory,
  applyStatusUpdates,
  fetchOrderStatusUpdates,
  openEventId,
  ordersForEvent,
  ordersToPoll,
  pruneOrderHistory,
  readOrderHistory,
  saveOrderHistory,
  type StoredOrder,
} from "./orderHistory";

const { rpc } = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("../../lib/supabaseClient", () => ({ supabase: { rpc } }));

function order(id: string, eventId = "event-1"): StoredOrder {
  return {
    event_id: eventId,
    event_name: "LAG",
    order_id: id,
    display_number: Number(id.replace(/\D/g, "")) || 1,
    alias: "Girasole",
    notes: null,
    items: [],
    total: 0,
    qr_token: "123e4567-e89b-42d3-a456-426614174000",
    status: "in_attesa_pagamento",
    saved_at: "2026-08-24T12:00:00.000Z",
  };
}

function memoryStorage(initial: Record<string, string> = {}) {
  const values = new Map(Object.entries(initial));
  return {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => {
      values.set(key, value);
    },
    removeItem: (key: string) => {
      values.delete(key);
    },
  };
}

describe("orderHistory", () => {
  it("migra il vecchio ultimo ordine nello storico", () => {
    const legacy = order("order-1");
    const { status: _status, saved_at: _savedAt, ...oldShape } = legacy;
    const storage = memoryStorage({ "lag:last-submitted-order": JSON.stringify(oldShape) });

    const history = readOrderHistory(storage);

    expect(history).toHaveLength(1);
    expect(history[0].order_id).toBe("order-1");
    expect(history[0].status).toBe("in_attesa_pagamento");
  });

  it("aggiunge il nuovo ordine in testa senza duplicati", () => {
    const first = order("order-1");
    const second = order("order-2");

    expect(addOrderToHistory([first], second).map((item) => item.order_id)).toEqual(["order-2", "order-1"]);
    expect(addOrderToHistory([first], { ...first, status: "pagato" })).toEqual([{ ...first, status: "pagato" }]);
  });

  it("conserva soltanto gli ordini dell'evento corrente", () => {
    expect(ordersForEvent([order("order-1"), order("order-2", "event-2")], "event-2")).toEqual([
      order("order-2", "event-2"),
    ]);
  });

  it("interroga gli ordini recuperabili quando sono attivi o quando si guarda il ritiro", () => {
    const open = order("order-1");
    const done = { ...order("order-2"), status: "consegnato" as const };
    const closed = { ...order("order-3"), event_closed_at: "2026-08-24T13:00:00.000Z" };
    const cancelled = { ...order("order-4"), status: "annullato" as const };
    const history = [open, done, closed, cancelled];
    expect(ordersToPoll(history, undefined)).toEqual([open]);
    expect(ordersToPoll(history, done.order_id)).toEqual([open, done]);
  });

  it("riusa lo storico quando l’avanzamento è identico", () => {
    const saved = { ...order("order-1"), progress: [{ station: "secondi" as const, quantity: 2, delivered: 1 }] };
    const history = [saved];
    const updates = new Map([[saved.order_id, { status: saved.status, progress: [...saved.progress] }]]);
    expect(applyStatusUpdates(history, updates)).toBe(history);
  });

  it("aggiorna un ordine con ritiro parziale quando la cucina mette da parte il residuo", async () => {
    const saved = order("order-1");
    rpc.mockResolvedValueOnce({
      data: [
        {
          order_id: saved.order_id,
          status: "ritiro_parziale",
          kitchen_state: "parked",
          preparation_mode: "immediate",
          progress: [{ station: "secondi", quantity: 2, delivered: 1 }],
        },
      ],
      error: null,
    });

    const updates = await fetchOrderStatusUpdates([saved]);

    expect(rpc).toHaveBeenCalledWith("get_public_order_statuses", { p_qr_tokens: [saved.qr_token] });
    expect(updates.get(saved.order_id)).toMatchObject({
      status: "ritiro_parziale",
      kitchen_state: "parked",
      progress: [{ quantity: 2, delivered: 1 }],
    });
  });

  it("salva lo storico e rimuove la chiave precedente", () => {
    const storage = memoryStorage({ "lag:last-submitted-order": "legacy" });
    saveOrderHistory([order("order-1")], storage);

    expect(storage.getItem(ORDER_HISTORY_KEY)).toContain("order-1");
    expect(storage.getItem("lag:last-submitted-order")).toBeNull();
  });

  it("dopo la chiusura dell'evento non lascia ordini in sospeso sul telefono", () => {
    const storage = memoryStorage();
    saveOrderHistory([order("order-1"), order("order-2", "event-2")], storage);

    expect(openEventId({ event_id: "event-1", reason: "event_closed" })).toBeNull();
    expect(openEventId({ event_id: "event-2", reason: "ordering_paused" })).toBe("event-2");
    expect(pruneOrderHistory("event-2", storage).map((item) => item.order_id)).toEqual(["order-2"]);
    expect(pruneOrderHistory(null, storage)).toEqual([]);
    expect(readOrderHistory(storage)).toEqual([]);
  });
});
