// The pairing record (device id, Mac name and the non-extractable key pair) in
// IndexedDB, and small preferences in localStorage.

const DB_NAME = "notchy-remote";
const STORE = "kv";
const PAIRING_KEY = "pairing";

let dbPromise = null;

function openDB() {
  if (dbPromise) return dbPromise;
  dbPromise = new Promise((resolve, reject) => {
    if (!("indexedDB" in globalThis)) {
      reject(new Error("IndexedDB is not available"));
      return;
    }
    const request = indexedDB.open(DB_NAME, 1);
    request.onupgradeneeded = () => request.result.createObjectStore(STORE);
    request.onsuccess = () => {
      const db = request.result;
      db.onversionchange = () => db.close();
      resolve(db);
    };
    request.onerror = () => reject(request.error || new Error("IndexedDB open failed"));
    request.onblocked = () => reject(new Error("IndexedDB is blocked by another tab"));
  });
  dbPromise.catch(() => {
    dbPromise = null;
  });
  return dbPromise;
}

async function run(mode, fn) {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE, mode);
    const request = fn(tx.objectStore(STORE));
    tx.oncomplete = () => resolve(request ? request.result : undefined);
    tx.onerror = () => reject(tx.error || new Error("IndexedDB transaction failed"));
    tx.onabort = () => reject(tx.error || new Error("IndexedDB transaction aborted"));
  });
}

// {deviceId, macName, ownerLogin, deviceName, host, pairedAt, keyPair}
export async function loadPairing() {
  try {
    const record = await run("readonly", (store) => store.get(PAIRING_KEY));
    if (record && record.deviceId && record.keyPair && record.keyPair.privateKey) return record;
  } catch (err) {
    console.warn("loadPairing", err);
  }
  return null;
}

export async function savePairing(record) {
  await run("readwrite", (store) => store.put(record, PAIRING_KEY));
  try {
    localStorage.setItem("notchy.macName", record.macName || "");
  } catch {
    // private mode
  }
}

export async function clearPairing() {
  try {
    await run("readwrite", (store) => store.delete(PAIRING_KEY));
  } catch (err) {
    console.warn("clearPairing", err);
  }
  try {
    localStorage.removeItem("notchy.macName");
  } catch {
    // private mode
  }
}

export function getPref(name, fallback) {
  try {
    const raw = localStorage.getItem("notchy.pref." + name);
    return raw === null ? fallback : JSON.parse(raw);
  } catch {
    return fallback;
  }
}

export function setPref(name, value) {
  try {
    localStorage.setItem("notchy.pref." + name, JSON.stringify(value));
  } catch {
    // private mode
  }
}
