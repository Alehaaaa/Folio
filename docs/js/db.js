// IndexedDB: the library's records, book files, covers and small values.
// Everything lives in this browser; Folio Sync carries it to other devices.

const DB_NAME = "folio";
const STORES = ["books", "files", "covers", "kv"];
let dbp;

function open() {
  dbp ??= new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => {
      const db = req.result;
      for (const s of STORES) if (!db.objectStoreNames.contains(s)) db.createObjectStore(s);
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  return dbp;
}

async function tx(store, mode, fn) {
  const db = await open();
  return new Promise((resolve, reject) => {
    const t = db.transaction(store, mode);
    const s = t.objectStore(store);
    let out;
    Promise.resolve(fn(s)).then((r) => { out = r; });
    t.oncomplete = () => resolve(out);
    t.onerror = () => reject(t.error);
    t.onabort = () => reject(t.error);
  });
}

const wrap = (req) => new Promise((resolve, reject) => { req.onsuccess = () => resolve(req.result); req.onerror = () => reject(req.error); });

export const db = {
  async get(store, key) { let v; await tx(store, "readonly", async (s) => { v = await wrap(s.get(key)); }); return v; },
  async put(store, key, value) { await tx(store, "readwrite", (s) => { s.put(value, key); }); },
  async del(store, key) { await tx(store, "readwrite", (s) => { s.delete(key); }); },
  async all(store) {
    let v = [];
    await tx(store, "readonly", async (s) => { v = await wrap(s.getAll()); });
    return v;
  },
  async keys(store) { let v = []; await tx(store, "readonly", async (s) => { v = await wrap(s.getAllKeys()); }); return v; },
  async clear(store) { await tx(store, "readwrite", (s) => { s.clear(); }); },
};

/** Small settings kept in localStorage, JSON-encoded, under "folio.". */
export const prefs = {
  get(key, fallback) {
    try { const v = localStorage.getItem("folio." + key); return v == null ? fallback : JSON.parse(v); } catch { return fallback; }
  },
  set(key, value) {
    localStorage.setItem("folio." + key, JSON.stringify(value));
    window.dispatchEvent(new CustomEvent("folio:prefs", { detail: key }));
  },
};

/** A tiny event bus: emit("library"), on("library", fn). */
const bus = new EventTarget();
export const emit = (name, detail) => bus.dispatchEvent(new CustomEvent(name, { detail }));
export const on = (name, fn) => { const f = (e) => fn(e.detail); bus.addEventListener(name, f); return () => bus.removeEventListener(name, f); };
