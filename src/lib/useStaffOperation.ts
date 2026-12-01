import { useEffect, useRef, useState } from "react";
import {
  confirmStaffOperation,
  readStaffOperation,
  reserveStaffOperation,
  type StaffOperation,
  type StaffOperationReceipt,
} from "./staffOperationStore";
import { supabase } from "./supabaseClient";

type Attempt<Payload, Result> =
  | {
      status: "confirmed";
      receipt: StaffOperationReceipt<Result>;
      operation: StaffOperation<Payload>;
      startedHere: boolean;
    }
  | { status: "pending" | "unavailable" | "busy" };

type Journal<Payload> = {
  key: string;
  pending: StaffOperation<Payload> | null;
  ready: boolean;
};

export function useStaffOperation<Payload extends object, Result>(
  userId: string | undefined,
  scope: string,
  rpc: string,
  isResult: (data: unknown) => data is Result,
) {
  const key = userId ? `${userId}:${scope}` : null;
  const [journal, setJournal] = useState<Journal<Payload> | null>(null);
  const [busy, setBusy] = useState(false);
  const inFlight = useRef(false);
  const localOperation = useRef<string | null>(null);

  useEffect(() => {
    if (!key) return;
    let active = true;
    void readStaffOperation<Payload>(key).then(
      (pending) => {
        if (active) setJournal({ key, pending, ready: true });
      },
      () => {
        if (active) setJournal({ key, pending: null, ready: false });
      },
    );
    return () => {
      active = false;
    };
  }, [key]);

  const current = journal?.key === key ? journal : null;

  async function send(payload?: Payload): Promise<Attempt<Payload, Result>> {
    if (!key) return { status: "unavailable" };
    if (inFlight.current) return { status: "busy" };
    inFlight.current = true;
    setBusy(true);
    let operation = payload === undefined ? current?.pending : null;
    try {
      if (payload !== undefined) {
        const reserved = await reserveStaffOperation(key, { id: crypto.randomUUID(), payload });
        operation = reserved.operation;
        setJournal({ key, pending: operation, ready: true });
        if (!reserved.reserved) return { status: "pending" };
        localOperation.current = operation.id;
      }
      if (!operation) return { status: "unavailable" };
      const confirmed = await confirmStaffOperation(
        key,
        operation,
        async ({ id, payload }) => {
          const { data, error } = await supabase.rpc(rpc, { ...payload, p_operation_id: id });
          return error ? null : data;
        },
        isResult,
      );
      if (!confirmed) return { status: "pending" };
      setJournal({ key, pending: confirmed.pending, ready: true });
      const startedHere = localOperation.current === operation.id;
      if (startedHere) localOperation.current = null;
      return { status: "confirmed", receipt: confirmed.receipt, operation, startedHere };
    } catch {
      return { status: operation ? "pending" : "unavailable" };
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  }

  return {
    pending: current?.pending ?? null,
    ready: current?.ready ?? false,
    storageUnavailable: current?.ready === false,
    busy,
    send,
  };
}
