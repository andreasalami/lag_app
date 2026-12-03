import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { FULFILLMENT_QUEUE_TIMING, watchVisibleQueue } from "./queueRefresh";

function setup(refresh: () => Promise<boolean | void> = vi.fn(async () => {})) {
  const doc = Object.assign(new EventTarget(), { visibilityState: "visible" });
  const browser = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
  vi.stubGlobal("document", doc);
  vi.stubGlobal("window", browser);
  let notification: () => void;
  let connection: (value: boolean) => void;
  const disconnect = vi.fn();
  const subscribe = vi.fn((notify: () => void, setConnected: (connected: boolean) => void) => {
    notification = notify;
    connection = setConnected;
    return disconnect;
  });
  const stop = watchVisibleQueue(refresh, subscribe, FULFILLMENT_QUEUE_TIMING);
  return {
    refresh,
    subscribe,
    disconnect,
    stop,
    notify: () => notification(),
    connected: (value: boolean) => connection(value),
    visibility: (state: string) => {
      doc.visibilityState = state;
      doc.dispatchEvent(new Event("visibilitychange"));
    },
  };
}

describe("visible queue updates", () => {
  beforeEach(() => vi.useFakeTimers().setSystemTime(0));
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it("makes three idle RPCs in a minute with Realtime, versus eight in the old kitchen polling", async () => {
    const queue = setup();
    await vi.advanceTimersByTimeAsync(0);
    queue.connected(true);
    await vi.advanceTimersByTimeAsync(60_000);
    expect(queue.refresh).toHaveBeenCalledTimes(3);
    queue.stop();
  });

  it("limits a burst to one trailing read and never overlaps a slow read", async () => {
    let finish: () => void;
    const refresh = vi.fn(async () => {});
    refresh.mockImplementationOnce(
      () =>
        new Promise<void>((resolve) => {
          finish = resolve;
        }),
    );
    const queue = setup(refresh);
    await vi.advanceTimersByTimeAsync(0);
    queue.connected(true);
    for (let n = 0; n < 200; n++) queue.notify();
    await vi.advanceTimersByTimeAsync(12_000);
    expect(refresh).toHaveBeenCalledTimes(1);
    finish!();
    await vi.advanceTimersByTimeAsync(1);
    expect(refresh).toHaveBeenCalledTimes(2);
    queue.stop();
  });

  it("falls back to polling and catches up after hiding, reconnecting and returning", async () => {
    const queue = setup();
    await vi.advanceTimersByTimeAsync(8_000);
    expect(queue.refresh).toHaveBeenCalledTimes(2);
    queue.connected(true);
    await vi.advanceTimersByTimeAsync(8_000);
    queue.connected(false);
    await vi.advanceTimersByTimeAsync(8_000);
    expect(queue.refresh).toHaveBeenCalledTimes(4);
    queue.visibility("hidden");
    for (let n = 0; n < 20; n++) queue.notify();
    await vi.advanceTimersByTimeAsync(60_000);
    expect(queue.disconnect).toHaveBeenCalledOnce();
    expect(queue.refresh).toHaveBeenCalledTimes(4);
    queue.visibility("visible");
    await vi.advanceTimersByTimeAsync(0);
    expect(queue.subscribe).toHaveBeenCalledTimes(2);
    expect(queue.refresh).toHaveBeenCalledTimes(5);
    queue.stop();
  });

  it("uses the short fallback interval after a failed read, even if Realtime stays connected", async () => {
    const refresh = vi.fn(async () => false);
    const queue = setup(refresh);
    queue.connected(true);
    await vi.advanceTimersByTimeAsync(16_000);
    expect(refresh).toHaveBeenCalledTimes(3);
    queue.stop();
  });
});
