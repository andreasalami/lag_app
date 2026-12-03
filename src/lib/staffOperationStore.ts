export type StaffOperation<Payload> = {
  id: string;
  payload: Payload;
};

const DATABASE = "lag-staff";
const STORE = "operations";
let connection: Promise<IDBDatabase> | undefined;

function openDatabase() {
  if (!connection) {
    connection = new Promise<IDBDatabase>((resolve, reject) => {
      const request = indexedDB.open(DATABASE, 1);
      request.onupgradeneeded = () => request.result.createObjectStore(STORE);
      request.onerror = () => reject(request.error);
      request.onblocked = () => reject(new Error("staff_operation_database_blocked"));
      request.onsuccess = () => {
        const db = request.result;
        db.onversionchange = () => {
          db.close();
          connection = undefined;
        };
        resolve(db);
      };
    }).catch((error: unknown) => {
      connection = undefined;
      throw error;
    });
  }
  return connection;
}

async function accessOperation<Payload>(
  key: string,
  edit?: (saved: StaffOperation<Payload> | null, store: IDBObjectStore) => StaffOperation<Payload> | null,
) {
  const db = await openDatabase();
  return new Promise<StaffOperation<Payload> | null>((resolve, reject) => {
    // Shared across tabs. Release the request to the network only after the transaction commits.
    const transaction = edit ? db.transaction(STORE, "readwrite", { durability: "strict" }) : db.transaction(STORE);
    const store = transaction.objectStore(STORE);
    let value: StaffOperation<Payload> | null = null;
    transaction.onabort = () => reject(transaction.error ?? new Error("staff_operation_storage_failed"));
    transaction.oncomplete = () => resolve(value);
    const read = store.get(key);
    read.onsuccess = () => {
      const saved = (read.result as StaffOperation<Payload> | undefined) ?? null;
      value = edit ? edit(saved, store) : saved;
    };
  });
}

export function readStaffOperation<Payload>(key: string) {
  return accessOperation<Payload>(key);
}

export async function reserveStaffOperation<Payload>(key: string, operation: StaffOperation<Payload>) {
  const saved = await accessOperation<Payload>(key, (current, store) => {
    if (current) return current;
    store.put(operation, key);
    return operation;
  });
  return { operation: saved ?? operation, reserved: saved?.id === operation.id };
}

export function clearStaffOperation<Payload>(key: string, operationId: string) {
  return accessOperation<Payload>(key, (current, store) => {
    if (!current || current.id !== operationId) return current;
    store.delete(key);
    return null;
  });
}

export type StaffOperationReceipt<Result> = { ok: true; data: Result } | { ok: false; error: string };

function isReceipt<Result>(
  value: unknown,
  isResult: (data: unknown) => data is Result,
): value is StaffOperationReceipt<Result> {
  if (!value || typeof value !== "object" || !("ok" in value)) return false;
  return value.ok === true
    ? "data" in value && isResult(value.data)
    : value.ok === false && "error" in value && typeof value.error === "string";
}

export async function confirmStaffOperation<Payload, Result>(
  key: string,
  operation: StaffOperation<Payload>,
  send: (operation: StaffOperation<Payload>) => Promise<unknown>,
  isResult: (data: unknown) => data is Result,
) {
  const receipt = await send(operation);
  // Only a durable receipt settles a request. Network errors and upstream replies can be ambiguous.
  if (!isReceipt(receipt, isResult)) return null;
  const pending = await clearStaffOperation<Payload>(key, operation.id);
  return { receipt, pending };
}

export function isStaffOperationResult(data: unknown): data is Record<string, unknown> {
  return data !== null && typeof data === "object" && !Array.isArray(data);
}
