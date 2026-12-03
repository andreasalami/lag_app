type QueueSubscription = (notify: () => void, setConnected: (connected: boolean) => void) => () => void;

type QueueTiming = { minGap: number; fallback: number; reconciliation: number };

export const FULFILLMENT_QUEUE_TIMING = { minGap: 8_000, fallback: 8_000, reconciliation: 48_000 };
export const CASHIER_QUEUE_TIMING = { minGap: 2_000, fallback: 10_000, reconciliation: 30_000 };

/** One request at a time, with a trailing refresh for updates that arrived during the read. */
export function watchVisibleQueue(
  refresh: () => Promise<boolean | void>,
  subscribe: QueueSubscription,
  { minGap, fallback, reconciliation }: QueueTiming,
) {
  let lastStart = -Infinity;
  let connected = false;
  let dirty = true;
  let reading = false;
  let readFailed = false;
  let generation = 0;
  let timer: number | undefined;
  let unsubscribe: (() => void) | undefined;

  function schedule() {
    window.clearTimeout(timer);
    if (!unsubscribe || reading) return;
    const delay = dirty ? minGap : connected && !readFailed ? reconciliation : fallback;
    timer = window.setTimeout(
      () => {
        if (!unsubscribe) return;
        reading = true;
        dirty = false;
        lastStart = Date.now();
        void refresh()
          .then(
            (result) => {
              readFailed = result === false;
            },
            () => {
              readFailed = true;
            },
          )
          .finally(() => {
            reading = false;
            schedule();
          });
      },
      Math.max(0, lastStart + delay - Date.now()),
    );
  }

  function deactivate() {
    generation += 1;
    window.clearTimeout(timer);
    const stop = unsubscribe;
    unsubscribe = undefined;
    stop?.();
  }

  function visibilityChanged() {
    if (document.visibilityState !== "visible") {
      deactivate();
      return;
    }
    if (unsubscribe) return;
    const current = ++generation;
    lastStart = -Infinity;
    connected = false;
    dirty = true;
    unsubscribe = subscribe(
      () => {
        if (current !== generation) return;
        dirty = true;
        schedule();
      },
      (next) => {
        if (current !== generation || connected === next) return;
        connected = next;
        // A join or reconnect can race with the initial read. Reconcile after joining.
        if (connected) dirty = true;
        schedule();
      },
    );
    schedule();
  }

  function networkRestored() {
    if (!unsubscribe) return;
    dirty = true;
    schedule();
  }

  document.addEventListener("visibilitychange", visibilityChanged);
  window.addEventListener("online", networkRestored);
  visibilityChanged();
  return () => {
    deactivate();
    document.removeEventListener("visibilitychange", visibilityChanged);
    window.removeEventListener("online", networkRestored);
  };
}
