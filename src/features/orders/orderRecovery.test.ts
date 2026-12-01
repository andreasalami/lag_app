import { afterEach, describe, expect, it, vi } from "vitest";
import { getOrCreateRecoveryToken, recoveryTokenForOrder, validRecoveryToken } from "./orderRecovery";

describe("order recovery", () => {
  afterEach(() => vi.unstubAllGlobals());

  it("uses a separate key for new orders even when a legacy recovery link was imported", () => {
    const eventId = "event-1";
    const legacy = "L".repeat(43);
    const imported = "I".repeat(43);
    const storage = new Map([[`lag:recovery:${eventId}`, legacy]]);
    vi.stubGlobal("localStorage", {
      getItem: (key: string) => storage.get(key) ?? null,
      setItem: (key: string, value: string) => storage.set(key, value),
    });

    const current = getOrCreateRecoveryToken(eventId);
    expect(validRecoveryToken(current)).toBe(true);
    expect(current).not.toBe(legacy);
    expect(recoveryTokenForOrder({ event_id: eventId })).toBe(legacy);
    expect(recoveryTokenForOrder({ event_id: eventId, recovery_token: imported })).toBe(imported);
    expect(recoveryTokenForOrder({ event_id: eventId, recovery_token: current })).toBe(current);
    expect(getOrCreateRecoveryToken(eventId)).toBe(current);
  });
});
