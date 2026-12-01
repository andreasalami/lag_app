import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Button } from "../../components/ui/Button";
import { Modal } from "../../components/ui/Modal";
import { Notice } from "../../components/ui/Notice";
import { StaffPageHeading, StaffPanel } from "../../components/ui/StaffPanel";
import { supabase } from "../../lib/supabaseClient";
import { isStaffOperationResult } from "../../lib/staffOperationStore";
import { useStaffOperation } from "../../lib/useStaffOperation";
import { useAuth } from "../auth/AuthContext";
import { parseQrPayload } from "./orderUtils";
import { QrScanner } from "./QrScanner";
import {
  BAR_STATIONS,
  KITCHEN_STATIONS,
  STATION_STORAGE_KEYS,
  matchesOrderSearch,
  type FulfillmentStation,
} from "./workflow";
import { OrderNotes } from "./OrderNotes";
import { StationPicker } from "./StationPicker";
import { useEventStation } from "./stationMemory";
import { PickupSelection } from "./PickupSelection";
import { DishesPanel } from "./DishesPanel";
import { kitchenMessage } from "./PreparationChoice";
import type { KitchenState } from "./types";
import { isPickupSelectionValid, remainingToPickUp } from "./pickupQuantities";
import { appHref, pollWhileVisible, readStorage, writeStorage } from "../../lib/browser";

type FulfillmentItem = {
  id: string;
  name: string;
  subcategory: string;
  station: string;
  quantity: number;
  delivered_quantity: number;
};

type FulfillmentOrder = {
  kitchen_state?: KitchenState;
  id: string;
  display_number: number;
  alias: string | null;
  notes: string | null;
  paid_at: string;
  status: "pagato" | "ritiro_parziale";
  items: FulfillmentItem[];
};

type RecentDelivery = {
  id: string;
  display_number: number;
  alias: string | null;
  created_at: string;
  can_undo: boolean;
};

type DeliveryPayload = {
  p_order_id: string;
  p_station: FulfillmentStation;
  p_items: { id: string; qty: number; expected_delivered: number }[];
};
type DeliveryResult = { display_number: number; status: "ritiro_parziale" | "consegnato" };
type KitchenHoldAction = "park" | "resume";
type KitchenHoldPayload = { p_order_id: string; p_station: FulfillmentStation; p_action: KitchenHoldAction };
type KitchenHoldResult = { display_number: number; kitchen_state: "parked" | "waiting" | "active" };

const EMPTY_SELECTION = { quantities: {}, expected: {} } as {
  quantities: Record<string, number>;
  expected: Record<string, number>;
};
const SOUND_STORAGE_KEY = "lag:kitchen-sound";
const KITCHEN_ORDER_SOUND_URL = appHref("sounds/line-simple-bell.mp3");
let kitchenOrderAudio: HTMLAudioElement | null = null;

function playNewKitchenOrderSound() {
  kitchenOrderAudio ??= new Audio(KITCHEN_ORDER_SOUND_URL);
  kitchenOrderAudio.currentTime = 0;
  void kitchenOrderAudio.play().catch(() => {
    // Safari e Chrome richiedono un primo gesto dell’utente: il pulsante Suono lo abilita e lo prova.
  });
}

export function Fulfillment({ area }: { area: "cucina" | "bar" }) {
  // Il ruolo è già verificato da ProtectedOperationalPage (App.tsx) e dal database.
  const { role, session } = useAuth();
  const deliveryOperation = useStaffOperation<DeliveryPayload, DeliveryResult>(
    session?.user.id,
    `delivery:${area}`,
    "deliver_fulfillment_items_once",
    (data): data is DeliveryResult =>
      isStaffOperationResult(data) &&
      Number.isSafeInteger(data.display_number) &&
      (data.status === "ritiro_parziale" || data.status === "consegnato"),
  );
  const holdOperation = useStaffOperation<KitchenHoldPayload, KitchenHoldResult>(
    area === "cucina" ? session?.user.id : undefined,
    "kitchen-hold",
    "change_kitchen_hold_once",
    (data): data is KitchenHoldResult =>
      isStaffOperationResult(data) &&
      Number.isSafeInteger(data.display_number) &&
      (data.kitchen_state === "parked" || data.kitchen_state === "waiting" || data.kitchen_state === "active"),
  );
  const options = area === "cucina" ? KITCHEN_STATIONS : BAR_STATIONS;
  const areaLabel = area === "cucina" ? "Cucina" : "Bar";
  // Come in Cassa: la postazione resta sul dispositivo per l'evento in corso.
  const [station, saveStation, stationChecked] = useEventStation(STATION_STORAGE_KEYS[area], options);
  const [orders, setOrders] = useState<FulfillmentOrder[]>([]);
  const [activeOrder, setActiveOrder] = useState<FulfillmentOrder | null>(null);
  const [pickup, setPickup] = useState(EMPTY_SELECTION);
  const [recent, setRecent] = useState<RecentDelivery[]>([]);
  const [numberSearch, setNumberSearch] = useState("");
  const [aliasSearch, setAliasSearch] = useState("");
  const [scannerOpen, setScannerOpen] = useState(false);
  const [parkOrderId, setParkOrderId] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [loading, setLoading] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [soundEnabled, setSoundEnabled] = useState(() => readStorage(SOUND_STORAGE_KEY) === "on");
  const knownKitchenOrderIds = useRef<Set<string> | null>(null);
  const queueRequestId = useRef(0);

  const stationLabel = options.find((item) => item.key === station)?.label ?? areaLabel;

  const selectOrder = useCallback((order: FulfillmentOrder) => {
    setActiveOrder(order);
    setPickup(EMPTY_SELECTION);
    setMessage(null);
  }, []);

  const refetch = useCallback(async () => {
    if (!station) return;
    const requestId = ++queueRequestId.current;
    setLoading(true);
    const { data, error } = await supabase.rpc("get_fulfillment_queue", { p_station: station });
    if (requestId !== queueRequestId.current) return;
    setLoading(false);
    if (error) {
      setMessage("Coda non disponibile. Controlla la connessione e riprova.");
      return;
    }
    const next = (data ?? []) as FulfillmentOrder[];
    if (station === "cucina") {
      const nextIds = new Set(next.map((order) => order.id));
      if (
        knownKitchenOrderIds.current &&
        soundEnabled &&
        next.some((order) => !knownKitchenOrderIds.current?.has(order.id))
      ) {
        playNewKitchenOrderSound();
      }
      knownKitchenOrderIds.current = nextIds;
    }
    setOrders(next);
    setActiveOrder((current) =>
      current
        ? (next.find((order) => order.id === current.id) ??
          (current.kitchen_state === "dormant" ||
          current.kitchen_state === "waiting" ||
          current.kitchen_state === "parked"
            ? current
            : null))
        : null,
    );
    if (station !== "cucina") {
      const result = await supabase.rpc("get_recent_fulfillment_deliveries", { p_station: station });
      if (requestId !== queueRequestId.current) return;
      if (!result.error) setRecent((result.data ?? []) as RecentDelivery[]);
    } else {
      setRecent([]);
    }
  }, [soundEnabled, station]);

  // Solo polling: cucina e bar non hanno permessi di lettura diretta su ordini e righe di
  // evasione, quindi il realtime non consegnava loro nessun evento e pesava soltanto sul database.
  useEffect(() => {
    void refetch();
    if (!station) return;
    const stopPolling = pollWhileVisible(() => void refetch(), 8_000);
    return () => {
      queueRequestId.current += 1;
      stopPolling();
    };
  }, [refetch, station]);

  const filtered = useMemo(
    () => orders.filter((order) => matchesOrderSearch(order, numberSearch, aliasSearch)),
    [aliasSearch, numberSearch, orders],
  );

  function chooseStation(next: FulfillmentStation | null) {
    knownKitchenOrderIds.current = null;
    saveStation(next);
    setActiveOrder(null);
    setMessage(null);
  }

  function toggleKitchenSound() {
    const next = !soundEnabled;
    setSoundEnabled(next);
    writeStorage(SOUND_STORAGE_KEY, next ? "on" : "off");
    if (next) playNewKitchenOrderSound();
  }

  const handleQrDetected = useCallback(
    async (rawValue: string) => {
      setScannerOpen(false);
      const token = parseQrPayload(rawValue);
      if (!token || !station) {
        setMessage("QR non riconosciuto. Cerca l’ordine con numero o alias.");
        return;
      }
      setBusy(true);
      const { data, error } = await supabase.rpc("get_fulfillment_order_by_qr", {
        p_qr_token: token,
        p_station: station,
      });
      setBusy(false);
      if (error || !data) {
        setMessage("Questo ordine non ha articoli ancora da ritirare in questa postazione.");
        return;
      }
      selectOrder(data as FulfillmentOrder);
    },
    [selectOrder, station],
  );

  function selectQuantities(quantities: Record<string, number>) {
    if (!activeOrder) return;
    setPickup((current) => ({
      quantities,
      expected: Object.fromEntries(
        activeOrder.items
          .filter((item) => quantities[item.id] > 0)
          .map((item) => [item.id, current.expected[item.id] ?? item.delivered_quantity]),
      ),
    }));
  }

  async function sendDelivery(payload?: DeliveryPayload) {
    if (busy || deliveryOperation.busy) return;
    setBusy(true);
    setMessage(null);
    try {
      const result = await deliveryOperation.send(payload);
      if (result.status === "busy") return;
      if (result.status !== "confirmed") {
        setMessage(
          result.status === "pending"
            ? "Esito della consegna da verificare. Usa Recupera consegna."
            : "Non riesco a salvare la richiesta su questo dispositivo. L’invio non è partito.",
        );
        return;
      }
      const belongsToOpenOrder = activeOrder?.id === result.operation.payload.p_order_id;
      if (!result.receipt.ok) {
        setMessage(
          result.receipt.error === "delivery_quantities_changed"
            ? "Le quantità sono cambiate. Verifica ciò che resta da ritirare e seleziona di nuovo."
            : "Consegna rifiutata. Verifica lo stato dell’ordine e riprova dalla coda.",
        );
        if (belongsToOpenOrder) setPickup(EMPTY_SELECTION);
        await refetch();
        return;
      }

      const { display_number: number, status } = result.receipt.data;
      const count = result.operation.payload.p_items.reduce((total, item) => total + item.qty, 0);
      setMessage(
        `Ordine #${number}: ${count} ${count === 1 ? "articolo consegnato" : "articoli consegnati"}.${status === "ritiro_parziale" ? " Il QR resta valido per i prodotti ancora da ritirare." : ""}`,
      );
      if (belongsToOpenOrder) {
        setActiveOrder(null);
        setPickup(EMPTY_SELECTION);
      }
      await refetch();
    } finally {
      setBusy(false);
    }
  }

  function confirmDelivery() {
    if (busy || !activeOrder || !station || station === "cucina" || deliveryOperation.pending) return;
    const items = activeOrder.items.flatMap((item) =>
      pickup.quantities[item.id] > 0
        ? [{ id: item.id, qty: pickup.quantities[item.id], expected_delivered: pickup.expected[item.id] }]
        : [],
    );
    if (
      !isPickupSelectionValid(activeOrder.items, pickup.quantities) ||
      activeOrder.items.some(
        (item) => pickup.quantities[item.id] > 0 && pickup.expected[item.id] !== item.delivered_quantity,
      )
    ) {
      setPickup(EMPTY_SELECTION);
      setMessage("Le quantità disponibili sono cambiate. Controlla cosa resta da ritirare.");
      return;
    }
    if (items.length === 0) {
      setMessage("Seleziona almeno una quantità da consegnare.");
      return;
    }
    void sendDelivery({ p_order_id: activeOrder.id, p_station: station, p_items: items });
  }

  async function activateFood() {
    if (busy || !activeOrder || !station) return;
    setBusy(true);
    try {
      const { data, error } = await supabase.rpc("activate_kitchen_order", {
        p_order_id: activeOrder.id,
        p_station: station,
      });
      if (error || !data) {
        setMessage(
          error?.message.includes("event_closed")
            ? "Evento chiuso: non è possibile attivare la preparazione."
            : "Attivazione non confermata. Riprova: una doppia richiesta non duplica la preparazione.",
        );
        return;
      }
      setActiveOrder((current) => (current ? { ...current, kitchen_state: data.kitchen_state } : null));
      setMessage(
        data.kitchen_state === "parked"
          ? "L’ordine è stato messo da parte."
          : data.kitchen_state === "waiting"
            ? "Ordine attivato: entrerà in cucina appena si libera un posto."
            : "Preparazione avviata.",
      );
      await refetch();
    } finally {
      setBusy(false);
    }
  }

  async function changeKitchenHold(action?: KitchenHoldAction) {
    if (busy || holdOperation.busy) return;
    const payload =
      action && activeOrder && station
        ? { p_order_id: activeOrder.id, p_station: station, p_action: action }
        : undefined;
    if (action && !payload) return;
    setParkOrderId(null);
    setBusy(true);
    setMessage(null);
    try {
      const result = await holdOperation.send(payload);
      if (result.status === "busy") return;
      if (result.status !== "confirmed") {
        setMessage(
          result.status === "pending"
            ? "Esito da verificare. Usa Recupera aggiornamento."
            : "Il dispositivo non può salvare l’operazione. L’invio non è partito.",
        );
        return;
      }

      if (activeOrder?.id === result.operation.payload.p_order_id) {
        // A recovered receipt may be older than the order's current state.
        const { data, error } = await supabase.rpc("get_fulfillment_order_by_number", {
          p_display_number: activeOrder.display_number,
          p_station: result.operation.payload.p_station,
        });
        const current = data as FulfillmentOrder | null;
        setActiveOrder(
          !error && current?.id === activeOrder.id && result.operation.payload.p_station === station ? current : null,
        );
        setPickup(EMPTY_SELECTION);
      }

      if (!result.receipt.ok) {
        setMessage(
          result.receipt.error === "event_closed"
            ? "Evento chiuso."
            : "Lo stato dell’ordine è cambiato. Controlla la coda o riapri l’ordine.",
        );
      } else {
        const { display_number: number, kitchen_state: state } = result.receipt.data;
        setMessage(
          state === "parked"
            ? `Ordine #${number} messo da parte. Il QR resta valido.`
            : state === "waiting"
              ? `Ordine #${number} rimesso in coda. Entrerà in cucina appena si libera un posto.`
              : `Ordine #${number} riattivato in cucina.`,
        );
      }
      await refetch();
    } finally {
      setBusy(false);
    }
  }

  async function openOrderNumber() {
    if (busy || !station || !/^[1-9][0-9]*$/.test(numberSearch.trim())) return;
    setBusy(true);
    try {
      const { data, error } = await supabase.rpc("get_fulfillment_order_by_number", {
        p_display_number: Number(numberSearch),
        p_station: station,
      });
      if (error || !data) {
        setMessage("Ordine non trovato in questa postazione. Verifica numero ed evento.");
        return;
      }
      selectOrder(data as FulfillmentOrder);
    } finally {
      setBusy(false);
    }
  }

  async function undoDelivery(id: string) {
    if (!station) return;
    setBusy(true);
    const { error } = await supabase.rpc("undo_fulfillment_delivery", {
      p_delivery_id: id,
      p_station: station,
    });
    setBusy(false);
    setMessage(error ? "Ripristino non riuscito o finestra di 5 minuti scaduta." : "Consegna ripristinata nella coda.");
    await refetch();
  }

  const pendingNotices = (
    <>
      {deliveryOperation.pending && (
        <Notice tone="error" className="mb-4">
          <span className="block">C’è una consegna da verificare.</span>
          <Button
            className="mt-2"
            variant="staff-secondary"
            disabled={busy || deliveryOperation.busy}
            onClick={() => void sendDelivery()}
          >
            Recupera consegna
          </Button>
        </Notice>
      )}
      {holdOperation.pending && (
        <Notice tone="error" className="mb-4">
          <span className="block">C’è un aggiornamento della cucina da verificare.</span>
          <Button
            className="mt-2"
            variant="staff-secondary"
            disabled={busy || holdOperation.busy}
            onClick={() => void changeKitchenHold()}
          >
            Recupera aggiornamento
          </Button>
        </Notice>
      )}
    </>
  );

  if (!stationChecked) return <p className="py-16 text-center text-sm text-(--text-secondary)">Carico...</p>;

  if (!station) {
    return (
      <main className="mx-auto max-w-3xl px-4 py-8">
        <StaffPageHeading title={areaLabel} description="Configura la postazione di lavoro su questo dispositivo." />
        {pendingNotices}
        {message && <Notice className="mb-4">{message}</Notice>}
        <StaffPanel
          eyebrow="Configurazione dispositivo"
          title="Scegli la postazione"
          description="La scelta resta memorizzata fino alla chiusura dell’evento e può essere cambiata in seguito."
        >
          <StationPicker options={options} onPick={chooseStation} />
        </StaffPanel>
      </main>
    );
  }

  if (activeOrder) {
    const overview = station === "cucina";
    const foodPaused =
      area === "cucina" &&
      (activeOrder.kitchen_state === "dormant" ||
        activeOrder.kitchen_state === "waiting" ||
        activeOrder.kitchen_state === "parked");
    const canPark = overview && activeOrder.kitchen_state === "active";
    const holdDisabled = busy || !holdOperation.ready || holdOperation.pending !== null;
    return (
      <main className="mx-auto max-w-3xl px-4 py-8">
        <StaffPageHeading
          title="Ritiro ordine"
          description={`${areaLabel} · ${stationLabel}`}
          action={
            <Button variant="staff-secondary" disabled={busy} onClick={() => setActiveOrder(null)}>
              Torna alla coda
            </Button>
          }
        />
        {pendingNotices}
        {message && (
          <Notice tone="error" className="mb-4">
            {message}
          </Notice>
        )}
        <StaffPanel
          eyebrow={`Ordine #${activeOrder.display_number}`}
          title={activeOrder.alias ?? "Senza nome"}
          description={
            overview ? "Vista generale di preparazione" : "Puoi consegnare anche solo una parte dell’ordine."
          }
        >
          <OrderNotes notes={activeOrder.notes} />
          {(canPark || (foodPaused && activeOrder.kitchen_state === "parked")) && holdOperation.storageUnavailable && (
            <Notice tone="error" className="mb-4">
              Il dispositivo non può salvare gli aggiornamenti della cucina. Ricarica la pagina o usa un altro
              dispositivo.
            </Notice>
          )}
          {foodPaused && (
            <div className="mb-4 rounded-2xl border border-(--accent-primary) p-4">
              <p className="text-sm">
                {activeOrder.kitchen_state === "parked"
                  ? "Il cibo è stato messo da parte. Il residuo è già pagato."
                  : kitchenMessage(activeOrder.kitchen_state)}
              </p>
              {activeOrder.kitchen_state === "dormant" && (
                <Button
                  variant="staff-primary"
                  className="mt-3 w-full"
                  disabled={busy}
                  onClick={() => void activateFood()}
                >
                  Avvia preparazione del cibo
                </Button>
              )}
              {activeOrder.kitchen_state === "parked" && (
                <Button
                  variant="staff-primary"
                  className="mt-3 w-full"
                  disabled={holdDisabled}
                  onClick={() => void changeKitchenHold("resume")}
                >
                  Rimetti in coda
                </Button>
              )}
            </div>
          )}
          {overview || foodPaused ? (
            <div className="flex flex-col gap-3">
              {activeOrder.items.map((item) => {
                const remaining = remainingToPickUp(item);
                return (
                  <div
                    key={item.id}
                    className="flex items-center justify-between gap-3 border-b border-(--surface-border) pb-3 last:border-0 last:pb-0"
                  >
                    <div>
                      <strong>{item.name}</strong>
                      <span className="block text-xs text-(--text-secondary)">
                        Da ritirare: {remaining} su {item.quantity}
                      </span>
                    </div>
                  </div>
                );
              })}
            </div>
          ) : (
            <>
              {deliveryOperation.storageUnavailable && (
                <Notice tone="error" className="mb-4">
                  Il browser non può salvare la consegna in sicurezza. Ricarica la pagina o usa un altro dispositivo.
                </Notice>
              )}
              <PickupSelection
                items={activeOrder.items}
                selection={pickup.quantities}
                onChange={selectQuantities}
                onConfirm={confirmDelivery}
                busy={busy || deliveryOperation.pending !== null || !deliveryOperation.ready}
              />
            </>
          )}
          {overview ? (
            <p className="mt-4 border-t border-(--surface-border) pt-4 text-sm text-(--text-secondary)">
              La consegna viene registrata dalle singole postazioni.
            </p>
          ) : null}
          {canPark && (
            <Button
              variant="staff-secondary"
              className="mt-4 w-full"
              disabled={holdDisabled}
              onClick={() => setParkOrderId(activeOrder.id)}
            >
              Metti da parte
            </Button>
          )}
        </StaffPanel>
        <Modal
          open={canPark && parkOrderId === activeOrder.id}
          title={`Metti da parte l’ordine #${activeOrder.display_number}`}
          dismissible
          onClose={() => setParkOrderId(null)}
          actions={
            <>
              <Button variant="staff-secondary" onClick={() => setParkOrderId(null)}>
                Indietro
              </Button>
              <Button variant="staff-primary" disabled={holdDisabled} onClick={() => void changeKitchenHold("park")}>
                Conferma
              </Button>
            </>
          }
        >
          Liberi un posto in cucina. Il cibo residuo resta pagato e potrai rimetterlo in coda con lo stesso QR.
        </Modal>
      </main>
    );
  }

  return (
    <main className="mx-auto max-w-3xl px-4 py-8">
      <StaffPageHeading
        title={stationLabel}
        description={`${areaLabel} · cibo ordinato dall’attivazione, bevande dal pagamento`}
        action={
          <Button variant="staff-secondary" onClick={() => chooseStation(null)}>
            Cambia postazione
          </Button>
        }
      />
      {pendingNotices}
      {message && (
        <Notice className="mb-4" onDismiss={() => setMessage(null)}>
          {message}
        </Notice>
      )}
      <StaffPanel
        eyebrow="Ritiro ordini"
        title="Coda della postazione"
        description={loading ? "Aggiornamento in corso…" : `${filtered.length} ordini da gestire`}
        action={
          station === "cucina" ? (
            <Button
              type="button"
              variant={soundEnabled ? "staff-primary" : "staff-secondary"}
              className="px-4 py-2 text-xs"
              onClick={toggleKitchenSound}
              aria-pressed={soundEnabled}
            >
              {soundEnabled ? "Suono attivo" : "Attiva suono"}
            </Button>
          ) : undefined
        }
      >
        <div className="flex flex-wrap items-end gap-3">
          <Button variant="staff-primary" onClick={() => setScannerOpen(true)} disabled={busy}>
            Scansiona QR
          </Button>
          <Button
            variant="staff-secondary"
            onClick={() => void openOrderNumber()}
            disabled={busy || !/^[1-9][0-9]*$/.test(numberSearch.trim())}
          >
            Apri numero
          </Button>
          <label className="min-w-24 flex-1">
            <span className="mb-1 block text-xs">Numero</span>
            <input
              type="number"
              value={numberSearch}
              onChange={(event) => setNumberSearch(event.target.value)}
              className="field w-full py-2"
            />
          </label>
          <label className="min-w-36 flex-2">
            <span className="mb-1 block text-xs">Nome ordine</span>
            <input
              value={aliasSearch}
              onChange={(event) => setAliasSearch(event.target.value)}
              className="field w-full py-2"
            />
          </label>
        </div>
        <div className="mt-4 grid gap-3 sm:grid-cols-2">
          {filtered.map((order) => (
            <button key={order.id} type="button" onClick={() => selectOrder(order)} className="tile">
              <strong className="font-display text-xl text-(--accent-primary)">
                #{order.display_number} · {order.alias}
              </strong>
              <span className="mt-2 block text-sm">
                {order.items.map((item) => `${remainingToPickUp(item)}× ${item.name}`).join(" · ")}
              </span>
              {order.notes && (
                <span className="mt-2 block text-sm font-semibold text-(--state-warning)">NOTE: {order.notes}</span>
              )}
            </button>
          ))}
          {!loading && filtered.length === 0 && (
            <p className="text-sm text-(--text-secondary)">Nessun ordine in questa postazione.</p>
          )}
        </div>
      </StaffPanel>

      <DishesPanel area={area} />

      {recent.length > 0 && (
        <StaffPanel
          className="mt-6"
          eyebrow="Controllo operativo"
          title="Consegne recenti"
          description="Puoi ripristinare una consegna registrata per errore."
        >
          <div className="flex flex-col gap-2">
            {recent.map((delivery) => (
              <div
                key={delivery.id}
                className="flex items-center justify-between gap-3 border-b border-(--surface-border) py-2 last:border-0"
              >
                <span>
                  #{delivery.display_number} · {delivery.alias}
                </span>
                <Button
                  variant="staff-secondary"
                  onClick={() => void undoDelivery(delivery.id)}
                  disabled={busy || (!delivery.can_undo && role !== "admin")}
                >
                  Annulla consegna
                </Button>
              </div>
            ))}
          </div>
        </StaffPanel>
      )}

      {scannerOpen && (
        <QrScanner
          title={`Ritiro ${stationLabel}`}
          description="Scansiona il QR e conferma poi le quantità effettivamente consegnate."
          onDetected={handleQrDetected}
          onClose={() => setScannerOpen(false)}
        />
      )}
    </main>
  );
}
