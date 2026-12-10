// Folio Sync for the web: the same sync code, the same sealed document on
// textdb.dev and the same records as app/Core/CloudSync*.swift, so this
// browser is one more device next to the iPhone and the Mac.
//
// Sealed format: "folio1:" + base64(AES-GCM combined(nonce|ciphertext|tag))
// of raw-DEFLATE'd JSON, with an HKDF-SHA256 key from the code. Dates are
// milliseconds since 1970.

import { prefs, emit, on } from "./db.js";
import { library, syncKeys, syncName, save, importEPUB, fileFor, book } from "./library.js";
import { request } from "./net.js";
import { DAV, baseURL, bookPath, davName } from "./webdav.js";
import { PCloud, signIn as pcloudSignIn } from "./pcloud.js";
import { db } from "./db.js";

const STORE = "https://textdb.dev/api/data/";
const PREFIX = "folio1:";
const CHUNK = 120_000;
const MAX_FILE = 40 * 1024 * 1024;
const enc = new TextEncoder();
const dec = new TextDecoder();

// ---------- Crypto, as CloudSyncBox ----------

const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
export async function slot(code) {
  return "folio-" + hex(await crypto.subtle.digest("SHA-256", enc.encode("folio-sync-slot|" + code)));
}
const keys = new Map();
async function key(code) {
  if (!keys.has(code)) {
    keys.set(code, (async () => {
      const ikm = await crypto.subtle.importKey("raw", enc.encode(code), "HKDF", false, ["deriveKey"]);
      return crypto.subtle.deriveKey(
        { name: "HKDF", hash: "SHA-256", salt: enc.encode("folio-sync"), info: enc.encode("folio-sync-key-v1") },
        ikm, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
    })());
  }
  return keys.get(code);
}
const b64 = (bytes) => { let s = ""; for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000)); return btoa(s); };
const unb64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

async function pipe(bytes, stream) {
  return new Uint8Array(await new Response(new Blob([bytes]).stream().pipeThrough(stream)).arrayBuffer());
}
// Apple's NSData .zlib is raw DEFLATE (no header).
const deflate = (b) => pipe(b, new CompressionStream("deflate-raw"));
async function inflate(b) {
  try { return await pipe(b, new DecompressionStream("deflate-raw")); }
  catch { return pipe(b, new DecompressionStream("deflate")); }
}

export async function sealData(bytes, code) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await key(code), bytes));
  const out = new Uint8Array(12 + ct.length);
  out.set(iv); out.set(ct, 12);
  return PREFIX + b64(out);
}
export async function openData(text, code) {
  text = text.trim();
  if (!text.startsWith(PREFIX)) throw new Error("Not a Folio Sync document");
  const raw = unb64(text.slice(PREFIX.length));
  return new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv: raw.subarray(0, 12) }, await key(code), raw.subarray(12)));
}
export async function seal(channel, code) { return sealData(await deflate(enc.encode(JSON.stringify(channel))), code); }
export async function open(text, code) {
  if (!text.trim()) return { devices: {} };
  const json = JSON.parse(dec.decode(await inflate(await openData(text, code))));
  json.devices ||= {};
  return json;
}

// ---------- Code ----------

const ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
export function newCode() {
  const r = crypto.getRandomValues(new Uint8Array(16));
  return [...r].map((x) => ALPHABET[x % ALPHABET.length]).join("");
}
export function normalizedCode(raw) {
  const c = String(raw || "").toUpperCase().replace(/[^A-Z0-9]/g, "");
  return c.length >= 12 && c.length <= 64 ? c : null;
}
export const displayCode = (c) => (c.match(/.{1,4}/g) || []).join("-");

// ---------- State ----------

export const sync = {
  get enabled() { return prefs.get("sync.enabled", false); },
  set enabled(v) { prefs.set("sync.enabled", v); if (v) requestSync(0); },
  get code() {
    let c = prefs.get("sync.code", null);
    if (!c) { c = newCode(); prefs.set("sync.code", c); }
    return c;
  },
  set code(c) { prefs.set("sync.code", c); prefs.set("sync.state", null); requestSync(0); },
  /** Where devices meet: "folio" (textdb.dev, sealed with the code), "webdav", or "pcloud" (pCloud's API, same folder as its WebDAV). */
  get backend() { return prefs.get("sync.backend", "folio"); },
  get dav() { return prefs.get("sync.dav", { address: "", user: "", password: "" }); },
  get pcloud() { return prefs.get("sync.pcloud", null); },
  syncing: false,
  lastSync: null,
  lastError: null,
  peers: [],
  /** Books other devices have that this browser doesn't hold, by sync name. */
  remote: new Map(),
  /** Files offered by other devices, by sync name. */
  offers: new Map(),
};

/** The WebDAV server for this round, when that's where devices meet. */
function configuredDAV() {
  if (sync.backend === "pcloud") return sync.pcloud?.auth ? new PCloud(sync.pcloud) : null;
  if (sync.backend !== "webdav") return null;
  const c = sync.dav, base = baseURL(c.address);
  return base ? new DAV(base, c.user, c.password) : null;
}
let dav = null;

/** Checks the server and the sign-in, then syncs through it. */
export async function useWebDAV(address, user, password) {
  const base = baseURL(address);
  if (!base) throw new Error("That doesn't look like a WebDAV address");
  await new DAV(base, user, password).check();
  prefs.set("sync.dav", { address: base, user, password });
  switchBackend("webdav");
  sync.enabled = true; // and sync now
}
export function useFolioStore() { switchBackend("folio"); }

/** Signs in to pCloud (only a token is kept) and syncs through the Folio folder there. */
export async function usePCloud(email, password, folder = "", code = "") {
  const session = await pcloudSignIn(email.trim(), password, code);
  const conf = { ...session, folder: folder.trim() };
  await new PCloud(conf).check();
  prefs.set("sync.pcloud", conf);
  switchBackend("pcloud");
  sync.enabled = true;
}
export function signOutPCloud() {
  const c = sync.pcloud;
  if (c?.auth) fetch(`https://${c.host}/logout?auth=${encodeURIComponent(c.auth)}`, { credentials: "omit" }).catch(() => {});
  prefs.set("sync.pcloud", null);
  if (sync.backend === "pcloud") { switchBackend("folio"); sync.enabled = false; }
}

function switchBackend(next) {
  if (next === sync.backend) { requestSync(0); return; }
  prefs.set("sync.backend", next);
  // Files offered through the other store aren't there.
  const s = state();
  s.offers = {}; s.davUploads = {}; s.davSeen = {};
  saveState(s);
  sync.peers = []; sync.lastSync = null; sync.lastError = null; sync.offers = new Map();
  emit("sync");
  requestSync(0);
}

function state() {
  const s = prefs.get("sync.state", null) || {};
  s.deviceID ||= crypto.randomUUID().toUpperCase();
  s.stamps ||= {}; s.valueStamps ||= {}; s.wants ||= []; s.offers ||= {}; s.davUploads ||= {}; s.davSeen ||= {};
  return s;
}
const saveState = (s) => prefs.set("sync.state", s);

/** name → (mine, theirs) → merged JSON, for values merged rather than replaced. */
export const mergers = {};
export const deviceID = () => state().deviceID;

/** Synced settings this browser holds: name → { json, updatedAt }. */
export const values = {
  all() { return prefs.get("sync.values", {}); },
  get(name) { return this.all()[name]?.json ?? null; },
  /** A change made here: it goes out with the next sync. */
  set(name, json) {
    const all = this.all();
    if (all[name]?.json === json) return;
    all[name] = { json, updatedAt: Date.now() };
    prefs.set("sync.values", all);
    emit("values", name);
    requestSync(2);
  },
  adopt(name, v) {
    const all = this.all();
    // Values that merge (statuses, reading time, collections) keep both sides.
    if (mergers[name] && all[name]) v = { json: mergers[name](all[name].json, v.json), updatedAt: v.updatedAt };
    all[name] = v;
    prefs.set("sync.values", all);
    emit("values", name);
  },
};

// ---------- Records, as CloudSync.record ----------

const f4 = (x) => (Math.round((x || 0) * 10000) / 10000).toFixed(4);
function fingerprint(r) {
  return [f4(r.progress), String(r.chapter | 0), f4(r.fraction), String(r.pdfPage | 0), r.status,
    r.finishedAt ? String(Math.floor(r.finishedAt / 1000)) : "-", [...r.collections].sort().join("\u001F")].join("|");
}

function record(b) {
  const r = {
    keys: syncKeys(b), title: b.title, author: b.author || "",
    progress: b.progress || 0, chapter: b.chapter | 0, fraction: b.fraction || 0, pdfPage: 0,
    status: b.status || "none", collections: (b.collections || []).slice().sort(), updatedAt: 0, format: b.format || "epub",
  };
  if (b.finishedAt) r.finishedAt = b.finishedAt;
  if (b.lastOpenedAt) r.lastOpenedAt = b.lastOpenedAt;
  if (b.language) r.language = b.language;
  if (b.metaEditedAt) {
    r.meta = {
      title: b.title, author: b.author || "", summary: b.summary ?? null, publisher: b.publisher ?? null,
      language: b.language ?? null, isbn: b.isbn ?? null, series: b.series ?? null, seriesIndex: b.seriesIndex ?? null,
      year: b.publishedYear ?? null, pages: b.pages ?? null, genres: b.genres ?? null, cover: b.coverURL ?? null,
      editedAt: b.metaEditedAt,
    };
    if (b.hardcoverBookID) r.meta.hardcoverBookID = b.hardcoverBookID;
    if (b.hardcoverEditionID) r.meta.hardcoverEditionID = b.hardcoverEditionID;
    for (const k of Object.keys(r.meta)) if (r.meta[k] === null) delete r.meta[k];
  }
  return r;
}

// ---------- Store ----------

async function load(code) {
  if (dav) return dav.loadChannel();
  const r = await request(STORE + await slot(code), { direct: true, timeout: 30 });
  if (r.status === 404) return { devices: {} };
  if (!r.ok) throw new Error("textdb.dev answered " + r.status);
  return open(await r.text(), code);
}
async function saveChannel(channel, code) {
  if (dav) return dav.saveChannel(channel);
  return store(await slot(code), await seal(channel, code));
}
async function store(name, text) {
  const r = await request(STORE + name, { method: "POST", body: text, headers: { "Content-Type": "text/plain" }, direct: true, timeout: 60 });
  if (!r.ok) throw new Error("textdb.dev answered " + r.status + " to a write");
}

// ---------- One round ----------

let timer, pending, round;
export function requestSync(seconds = 1) {
  if (!sync.enabled) return;
  clearTimeout(pending);
  pending = setTimeout(() => syncNow(), seconds * 1000);
}

export async function syncNow() {
  if (!sync.enabled) return;
  if (round) return round;
  round = (async () => {
    sync.syncing = true; emit("sync");
    try { await oneRound(); sync.lastError = null; sync.lastSync = Date.now(); }
    catch (e) { sync.lastError = String(e.message || e); console.warn("Folio Sync", e); }
    finally { sync.syncing = false; round = null; emit("sync"); }
  })();
  return round;
}

async function oneRound() {
  await library.ready;
  const code = sync.code;
  dav = configuredDAV();
  if (sync.backend === "webdav" && !dav) throw new Error("Set up your WebDAV server");
  if (sync.backend === "pcloud" && !dav) throw new Error("Sign in to pCloud");
  let s = state();
  const channel = await load(code);
  const peers = Object.entries(channel.devices).filter(([id]) => id !== s.deviceID).map(([, d]) => d);
  const now = Date.now();

  // Stamp local books: a changed fingerprint is a change made now.
  const mine = library.books.filter((b) => !b.cloudOnly);
  for (const b of mine) {
    const fp = fingerprint(record(b));
    const st = s.stamps[b.id];
    if (!st) s.stamps[b.id] = { fingerprint: fp, updatedAt: b.lastOpenedAt || b.addedAt || now };
    else if (st.fingerprint !== fp) s.stamps[b.id] = { fingerprint: fp, updatedAt: Math.max(now, st.updatedAt + 1) };
  }

  // Newest record for each book across the other devices.
  const newest = new Map();
  for (const d of peers) for (const r of d.books || []) {
    const name = r.keys.find((k) => k.startsWith("t:")) || r.keys[0];
    const cur = newest.get(name);
    if (!cur || r.updatedAt > cur.updatedAt) newest.set(name, r);
  }
  const removedElsewhere = {};
  for (const d of peers) Object.assign(removedElsewhere, d.removed || {});
  const tombstones = prefs.get("sync.removed", {});

  // Progress, status and edited details: the newest side wins.
  let applied = 0;
  const localByKey = new Map();
  for (const b of mine) for (const k of syncKeys(b)) localByKey.set(k, b);
  for (const r of newest.values()) {
    const b = r.keys.map((k) => localByKey.get(k)).find(Boolean);
    if (!b) continue;
    const st = s.stamps[b.id];
    if (r.updatedAt > (st?.updatedAt || 0) && fingerprint(r) !== st?.fingerprint && !openBooks.has(b.id)) {
      b.progress = r.progress; b.chapter = r.chapter; b.fraction = r.fraction; b.status = r.status;
      b.finishedAt = r.finishedAt || null; b.collections = r.collections || [];
      if (r.lastOpenedAt && r.lastOpenedAt > (b.lastOpenedAt || 0)) b.lastOpenedAt = r.lastOpenedAt;
      b.cfi = null; // the position came from elsewhere: open at chapter + fraction
      s.stamps[b.id] = { fingerprint: fingerprint(record(b)), updatedAt: r.updatedAt };
      await save(b, { touch: false });
      applied++;
    }
    const m = r.meta;
    if (m && m.editedAt > (b.metaEditedAt || 0)) {
      Object.assign(b, {
        title: m.title || b.title, author: m.author || b.author, summary: m.summary ?? null, publisher: m.publisher ?? null,
        language: m.language ?? b.language, isbn: m.isbn ?? null, series: m.series ?? null, seriesIndex: m.seriesIndex ?? null,
        publishedYear: m.year ?? null, genres: m.genres ?? null, metaEditedAt: m.editedAt,
        hardcoverBookID: m.hardcoverBookID ?? b.hardcoverBookID, hardcoverEditionID: m.hardcoverEditionID ?? b.hardcoverEditionID,
      });
      if (m.pages) b.pages = m.pages;
      if (m.cover && /^https?:/.test(m.cover)) b.coverURL = m.cover;
      if (m.cover && m.cover.startsWith("folio-cover:") && m.cover !== "folio-cover:pending") b.syncedCover = m.cover;
      await save(b, { touch: false });
      applied++;
    }
  }

  // Books removed on another device go here too, unless opened since.
  for (const b of mine) {
    const when = syncKeys(b).map((k) => removedElsewhere[k]).find(Boolean);
    if (when && when > (b.lastOpenedAt || 0) && when > (b.addedAt || 0)) {
      const { remove } = await import("./library.js");
      await remove(b.id, { tombstone: false });
      applied++;
    }
  }

  // Books only other devices have: shown in the Library, fetched when opened.
  sync.remote = new Map();
  const local = new Set(library.books.filter((b) => !b.cloudOnly).flatMap(syncKeys));
  for (const [name, r] of newest) {
    if (r.keys.some((k) => local.has(k) || removedElsewhere[k] || tombstones[k])) continue;
    sync.remote.set(name, r);
  }
  sync.offers = new Map();
  for (const d of peers) for (const [name, f] of Object.entries(d.files || {})) {
    // Sealed pieces in Folio's store, or a file on the WebDAV server.
    if (dav ? !!f.path : f.chunks > 0 && !f.path) sync.offers.set(name, f);
  }
  // Wants met, or for books no device has any more.
  s.wants = s.wants.filter((n) => !local.has(n) && newest.has(n));

  // Settings: take newer copies from other devices.
  const mineValues = values.all();
  for (const d of peers) for (const [name, v] of Object.entries(d.values || {})) {
    const cur = prefs.get("sync.values", {})[name];
    if (!cur || v.updatedAt > cur.updatedAt) { values.adopt(name, v); applied++; }
  }
  const allValues = values.all();

  // Files other devices asked for that this browser has.
  const theyWant = new Set(peers.flatMap((d) => d.wants || []));
  if (!dav) for (const name of Object.keys(s.offers)) if (!theyWant.has(name)) delete s.offers[name];

  const doc = deviceDoc(s, mine, now);

  const before = channel.devices[s.deviceID];
  if (!before || !sameContent(before, doc)) {
    const latest = await load(code).catch(() => channel);
    latest.devices[s.deviceID] = doc;
    const cutoff = now - 180 * 86400e3;
    for (const [id, d] of Object.entries(latest.devices)) if (id !== s.deviceID && d.savedAt < cutoff) delete latest.devices[id];
    await saveChannel(latest, code);
  }
  sync.peers = peers.map((d) => ({ name: d.deviceName, platform: d.platform, savedAt: d.savedAt })).sort((a, b) => b.savedAt - a.savedAt);
  saveState(s);
  if (applied) emit("library");

  // Then the files: send what others asked for, take what was sent to us.
  // On WebDAV every book goes up anyway, so any device can take it any time.
  if (dav) {
    const before = JSON.stringify(state().offers);
    await uploadLibrary(peers);
    await syncFolder(peers);
    if (JSON.stringify(state().offers) !== before) requestSync(1);
  } else await sendWanted(theyWant, code);
  await takeOffered(code);
  await takePictures(code);
}

// ---------- WebDAV: every book's file on the server ----------

async function uploadLibrary(peers) {
  const s = state();
  let budget = 60 * 1024 * 1024; // a page uploads more slowly than the app: the rest goes next round
  const here = new Set();
  for (const b of library.books) {
    if (b.cloudOnly) continue;
    const name = syncName(b);
    if (!name) continue;
    here.add(name);
    const signature = `${b.fileName}|${b.fileSize}|${b.fileSha}`;
    if (s.davUploads[name] === signature && s.offers[name]) continue;
    const theirs = peers.map((d) => d.files?.[name]).filter((f) => f?.path);
    // Another device already put this file, or its own copy of the book, there:
    // the web never replaces another device's file.
    const same = theirs.find((f) => f.sha === b.fileSha) || (s.offers[name] ? null : theirs[0]);
    if (same) { s.offers[name] = same; s.davUploads[name] = signature; continue; }
    if (budget <= 0) continue;
    const blob = await fileFor(b.id);
    if (!blob) continue;
    budget -= blob.size;
    const fileName = b.fileName || `${b.title}.epub`;
    const path = await bookPath(name, `${(b.fileSha || "x").slice(0, 8)} ${fileName}`);
    try {
      await dav.put(path, blob, "application/epub+zip");
      const old = s.offers[name]?.path;
      if (old && old !== path) await dav.delete(old).catch(() => {});
      s.offers[name] = { chunks: 1, size: blob.size, sha: b.fileSha, fileName, offeredAt: Date.now(), path };
      s.davUploads[name] = signature;
      emit("sync-file", { name, uploaded: true });
    } catch (e) { console.warn("Folio Sync: couldn't put", b.title, "on the WebDAV server", e); }
  }
  // Books removed here: their file goes unless another device still offers it.
  const stillOffered = new Set(peers.flatMap((d) => Object.values(d.files || {}).map((f) => f.path).filter(Boolean)));
  for (const [name, offer] of Object.entries(s.offers)) {
    if (here.has(name)) continue;
    if (offer.path && !stillOffered.has(offer.path)) await dav.delete(offer.path).catch(() => {});
    delete s.offers[name]; delete s.davUploads[name];
  }
  saveState(s);
}

const BOOK_FILE = /\.(epub)$/i;

/** Book files dropped into the Folio folder by hand join the library, and this
 * browser's files gone from the server go up again. */
async function syncFolder(peers) {
  let listed = [], booksListed = false;
  try {
    const books = await dav.list("Books");
    if (books) { listed.push(...books); booksListed = true; }
    const top = await dav.list("");
    if (top) listed.push(...top);
  } catch (e) { console.warn("Folio Sync: couldn't list the WebDAV folder", e); return; }
  const s = state();
  const present = new Set(listed.map((e) => e.path));
  if (booksListed) {
    const settled = Date.now() - 5 * 60e3;
    for (const [name, offer] of Object.entries(s.offers)) {
      if (offer.path && !present.has(offer.path) && offer.offeredAt < settled) { delete s.offers[name]; delete s.davUploads[name]; }
    }
  }
  const known = new Set([...peers.flatMap((d) => Object.values(d.files || {}).map((f) => f.path)), ...Object.values(s.offers).map((f) => f.path)].filter(Boolean));
  const seen = Object.fromEntries(Object.entries(s.davSeen).filter(([p]) => present.has(p)));
  let taken = 0;
  for (const entry of listed.sort((a, b) => (a.path < b.path ? -1 : 1))) {
    if (taken >= 6) break;
    const fileName = entry.path.split("/").pop();
    if (known.has(entry.path) || seen[entry.path] === entry.size || !entry.size || entry.size > 200 * 1024 * 1024
      || fileName.startsWith(".") || !BOOK_FILE.test(fileName)) continue;
    taken++;
    try {
      const blob = await dav.get(entry.path);
      if (!blob) continue;
      seen[entry.path] = entry.size;
      const had = new Set(library.books.filter((b) => !b.cloudOnly).flatMap(syncKeys));
      const b = await importEPUB(blob, { fileName, quiet: true });
      const name = syncName(b);
      if (!b || (name && had.has(name))) continue; // already in the library: the file stays, untouched
      if (name) {
        s.offers[name] = { chunks: 1, size: blob.size, sha: b.fileSha, fileName, offeredAt: Date.now(), path: entry.path };
        s.davUploads[name] = `${b.fileName}|${b.fileSize}|${b.fileSha}`;
      }
      emit("library");
    } catch (e) { console.warn("Folio Sync: couldn't add", fileName, "from the WebDAV folder", e); }
  }
  s.davSeen = seen;
  saveState(s);
}

// ---------- Picked covers ("folio-cover:<id>") ----------

async function getPicture(id, code) {
  if (dav) return dav.get(`Covers/${davName(id)}.jpg`);
  const r = await request(STORE + await slot(`${code}|cover|${id}`), { direct: true, timeout: 60 });
  if (!r.ok) return null;
  return new Blob([await openData(await r.text(), code)], { type: "image/jpeg" });
}

async function takePictures(code) {
  for (const b of library.books) {
    const m = /^folio-cover:(.+)$/.exec(b.syncedCover || "");
    if (!m || b.syncedCoverTaken === b.syncedCover) continue;
    try {
      const blob = await getPicture(m[1], code);
      if (!blob || !blob.size) continue;
      await db.put("covers", b.id, blob);
      b.hasCover = true; b.coverURL = null; b.syncedCoverTaken = b.syncedCover;
      const { forgetCover } = await import("./library.js");
      forgetCover(b.id);
      await save(b, { touch: false });
      emit("library");
    } catch (e) { console.warn("Folio Sync: cover", b.title, e); }
  }
}


/** This browser's entry in the shared document. */
function deviceDoc(s, mine, now) {
  const tombstones = prefs.get("sync.removed", {});
  const allValues = values.all();
  const doc = {
    deviceName: deviceName(), platform: "web", savedAt: Date.now(),
    books: mine.map((b) => ({ ...record(b), updatedAt: s.stamps[b.id]?.updatedAt || now })).sort((a, b) => b.updatedAt - a.updatedAt),
  };
  if (Object.keys(allValues).length) doc.values = allValues;
  const recent = Object.fromEntries(Object.entries(tombstones).filter(([, t]) => t > now - 90 * 86400e3));
  if (Object.keys(recent).length) doc.removed = recent;
  if (s.wants.length) doc.wants = [...s.wants].sort();
  if (Object.keys(s.offers).length) doc.files = s.offers;
  return doc;
}
export const _deviceDocForTest = () => deviceDoc(state(), library.books.filter((b) => !b.cloudOnly), Date.now());

function sameContent(a, b) {
  const strip = (d) => JSON.stringify({ ...d, savedAt: 0 });
  return strip(a) === strip(b);
}

function deviceName() {
  const ua = navigator.userAgent;
  const browser = /Edg\//.test(ua) ? "Edge" : /Firefox\//.test(ua) ? "Firefox" : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : "Browser";
  const os = /iPhone|iPad/.test(ua) ? "iOS" : /Mac OS X/.test(ua) ? "Mac" : /Android/.test(ua) ? "Android" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "";
  return prefs.get("sync.deviceName", null) || `Folio Web (${browser}${os ? " on " + os : ""})`;
}

async function sendWanted(theyWant, code) {
  const s = state();
  let sent = 0;
  for (const b of library.books) {
    if (b.cloudOnly || sent > 8 * 1024 * 1024) continue;
    const name = syncName(b);
    if (!name || !theyWant.has(name) || s.offers[name]) continue;
    const blob = await fileFor(b.id);
    if (!blob) continue;
    if (blob.size > MAX_FILE) { s.offers[name] = { chunks: 0, size: blob.size, sha: b.fileSha || "", fileName: b.fileName || "book.epub", offeredAt: Date.now() }; continue; }
    const bytes = new Uint8Array(await blob.arrayBuffer());
    const count = Math.max(1, Math.ceil(bytes.length / CHUNK));
    for (let i = 0; i < count; i++) {
      await store(await slot(`${code}|file|${name}|${i}`), await sealData(bytes.subarray(i * CHUNK, (i + 1) * CHUNK), code));
    }
    s.offers[name] = { chunks: count, size: bytes.length, sha: b.fileSha, fileName: b.fileName || b.title + ".epub", offeredAt: Date.now() };
    sent += bytes.length;
  }
  if (sent) { saveState(s); requestSync(1); }
}

async function takeOffered(code) {
  const s = state();
  for (const name of [...s.wants]) {
    const f = sync.offers.get(name);
    if (!f) continue;
    try { await fetchOffered(name, f, code); } catch (e) { console.warn("Folio Sync file", name, e); }
  }
}

async function fetchOffered(name, f, code) {
  const parts = [];
  if (f.path) {
    const d = dav || configuredDAV();
    const file = d && await d.get(f.path);
    if (!file) throw new Error("The book's file isn't on the WebDAV server");
    parts.push(file);
  }
  for (let i = 0; !f.path && i < f.chunks; i++) {
    const r = await request(STORE + await slot(`${code}|file|${name}|${i}`), { direct: true, timeout: 60 });
    parts.push(await openData(await r.text(), code));
    emit("sync-file", { name, got: i + 1, of: f.chunks });
  }
  const blob = new Blob(parts, { type: "application/epub+zip" });
  const r = sync.remote.get(name);
  const b = await importEPUB(blob, { fileName: f.fileName, quiet: true });
  if (r) {
    Object.assign(b, { progress: r.progress, chapter: r.chapter, fraction: r.fraction, status: r.status, finishedAt: r.finishedAt || null, collections: r.collections || [] });
    await save(b, { touch: false });
  }
  const s = state();
  s.wants = s.wants.filter((n) => n !== name);
  saveState(s);
  sync.remote.delete(name);
  emit("library");
}

/** Asks the other devices for a book's file (it comes when one of them is open). */
export async function want(name) {
  const s = state();
  if (!s.wants.includes(name)) { s.wants.push(name); saveState(s); }
  const f = sync.offers.get(name);
  if (f) return fetchOffered(name, f, sync.code);
  requestSync(0);
}
export const wanted = (name) => state().wants.includes(name);

/** Books open in the reader keep their position until they close. */
export const openBooks = new Set();

export function startSync() {
  on("library", () => requestSync(4));
  clearInterval(timer);
  timer = setInterval(() => { if (document.visibilityState === "visible") requestSync(0); }, 30_000);
  document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible") requestSync(0); });
  requestSync(0.5);
}
