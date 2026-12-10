// Your status and rating for every book, owned or not, as FolioBookStates on
// iOS (app/iOS/Sources/Book/BookStates.swift), synced as "bookStates": keys
// "hc-<id>" and "t-<match key>", each field with the time it was set, the
// newest winning field by field. Also the reading-time and collections values.

import { emit, on, prefs } from "./db.js";
import { values, mergers, deviceID } from "./sync.js";
import { matchKey, library, save } from "./library.js";

// HCStatus raw values.
export const STATUS = { wantToRead: 1, reading: 2, read: 3, paused: 4, dnf: 5 };
export const STATUS_LABEL = { 1: "Want to Read", 2: "Currently Reading", 3: "Read", 4: "Paused", 5: "Did Not Finish" };
const toLocal = { 1: "wantToRead", 2: "reading", 3: "finished", 4: "reading", 5: "none" };
const fromLocal = { none: null, wantToRead: 1, reading: 2, finished: 3 };

export function stateKeys(hcID, title, author) {
  const out = ["t-" + matchKey(author, title)];
  if (hcID > 0) out.unshift("hc-" + hcID);
  return out;
}

function entries() { try { return JSON.parse(values.get("bookStates") || "{}"); } catch { return {}; } }
function write(all) { values.set("bookStates", JSON.stringify(all)); emit("states"); }

export function stateFor(keys) {
  const all = entries();
  let best = null;
  for (const k of keys) {
    const s = all[k];
    if (!s) continue;
    if (!best) best = { ...s };
    else {
      if ((s.statusAt || 0) > (best.statusAt || 0)) { best.status = s.status; best.statusAt = s.statusAt; }
      if ((s.ratingAt || 0) > (best.ratingAt || 0)) { best.rating = s.rating; best.ratingAt = s.ratingAt; }
    }
  }
  return best || {};
}

function blank() { return { statusConfirmed: false, ratingConfirmed: false }; }

export function setStatus(keys, status, at = Date.now()) {
  const all = entries();
  for (const k of keys) {
    const s = { ...blank(), ...(all[k] || {}) };
    if (status == null) delete s.status; else s.status = status;
    s.statusAt = at; s.statusConfirmed = false;
    all[k] = s;
  }
  write(all);
  // The library copy follows.
  const b = library.books.find((x) => !x.cloudOnly && stateKeys(x.hardcoverBookID, x.title, x.author).some((k) => keys.includes(k)));
  if (b) {
    const local = status == null ? "none" : toLocal[status];
    if (b.status !== local) { b.status = local; if (local === "finished") b.finishedAt = Date.now(); save(b, { touch: true, fromStates: true }); }
  }
}

export function setRating(keys, rating) {
  const all = entries();
  for (const k of keys) {
    const s = { ...blank(), ...(all[k] || {}) };
    if (rating) s.rating = rating; else delete s.rating;
    s.ratingAt = Date.now(); s.ratingConfirmed = false;
    all[k] = s;
  }
  write(all);
}

/** A library book's status changed here: the store learns it. */
export function libraryStatusChanged(b) {
  setStatus(stateKeys(b.hardcoverBookID, b.title, b.author), fromLocal[b.status] ?? null);
}

// Another device's states: merged book by book and field by field.
mergers.bookStates = (mine, theirs) => {
  let a = {}, t = {};
  try { a = JSON.parse(mine || "{}"); } catch {}
  try { t = JSON.parse(theirs || "{}"); } catch { return mine; }
  for (const [k, o] of Object.entries(t)) {
    const m = { ...blank(), ...(a[k] || {}) };
    if ((o.statusAt || 0) > (m.statusAt || 0)) { m.status = o.status; m.statusAt = o.statusAt; if (m.status == null) delete m.status; }
    if ((o.ratingAt || 0) > (m.ratingAt || 0)) { m.rating = o.rating; m.ratingAt = o.ratingAt; if (m.rating == null) delete m.rating; }
    a[k] = m;
    // The library copy follows a status set elsewhere.
    const b = library.books.find((x) => !x.cloudOnly && stateKeys(x.hardcoverBookID, x.title, x.author).includes(k));
    if (b && o.statusAt && o.statusAt === m.statusAt) {
      const local = m.status == null ? "none" : toLocal[m.status];
      if (b.status !== local) { b.status = local; save(b, { touch: true, fromStates: true }); }
    }
  }
  return JSON.stringify(a);
};

// ---------- Reading time: { deviceID: { "yyyy-MM-dd": seconds } } ----------

export const dayKey = (d = new Date()) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;

export function addReading(seconds) {
  const days = prefs.get("reading.secondsByDay", {});
  const k = dayKey();
  days[k] = (days[k] || 0) + seconds;
  prefs.set("reading.secondsByDay", days);
  publishReadingTime();
}
function publishReadingTime() {
  let all = {};
  try { all = JSON.parse(values.get("readingTime") || "{}"); } catch {}
  all[deviceID()] = Object.fromEntries(Object.entries(prefs.get("reading.secondsByDay", {})).map(([k, v]) => [k, Math.round(v)]));
  values.set("readingTime", JSON.stringify(all));
}
mergers.readingTime = (mine, theirs) => {
  let a = {}, t = {};
  try { a = JSON.parse(mine || "{}"); } catch {}
  try { t = JSON.parse(theirs || "{}"); } catch { return mine; }
  for (const [dev, days] of Object.entries(t)) {
    if (dev === deviceID()) continue;
    const m = a[dev] || {};
    for (const [d, s] of Object.entries(days)) m[d] = Math.max(m[d] || 0, s);
    a[dev] = m;
  }
  return JSON.stringify(a);
};
/** Seconds read on a day, on every device. */
export function secondsRead(day = dayKey()) {
  let all = {};
  try { all = JSON.parse(values.get("readingTime") || "{}"); } catch {}
  all[deviceID()] = prefs.get("reading.secondsByDay", {});
  return Object.values(all).reduce((sum, days) => sum + (days[day] || 0), 0);
}

// ---------- Collections: { order, added, removed } ----------

export function collectionsValue() {
  try { return JSON.parse(values.get("collections") || "{}"); } catch { return {}; }
}
export function collectionNames() {
  const v = collectionsValue();
  const names = new Set([...(v.order || []), ...library.books.flatMap((b) => b.collections || [])]);
  return [...names].filter((n) => !(v.removed?.[n] && (v.added?.[n] || 0) <= v.removed[n]));
}
export function addCollection(name) {
  const v = collectionsValue();
  v.order = [...new Set([...(v.order || []), name])];
  v.added = { ...(v.added || {}), [name]: Date.now() };
  v.removed = v.removed || {};
  values.set("collections", JSON.stringify({ added: v.added, order: v.order, removed: v.removed }));
}
export function removeCollection(name) {
  const v = collectionsValue();
  v.order = (v.order || []).filter((n) => n !== name);
  v.removed = { ...(v.removed || {}), [name]: Date.now() };
  values.set("collections", JSON.stringify({ added: v.added || {}, order: v.order, removed: v.removed }));
}
mergers.collections = (mine, theirs) => {
  let a = {}, t = {};
  try { a = JSON.parse(mine || "{}"); } catch {}
  try { t = JSON.parse(theirs || "{}"); } catch { return mine; }
  const added = { ...(a.added || {}) }, removed = { ...(a.removed || {}) };
  for (const [k, d] of Object.entries(t.added || {})) added[k] = Math.max(added[k] || 0, d);
  for (const [k, d] of Object.entries(t.removed || {})) removed[k] = Math.max(removed[k] || 0, d);
  const order = [...new Set([...(t.order || []), ...(a.order || [])])].filter((n) => !(removed[n] && (added[n] || 0) <= removed[n]));
  return JSON.stringify({ added, order, removed });
};

on("status-changed", (b) => {
  libraryStatusChanged(b);
  if (b.hardcoverBookID) import("./hardcover.js").then((h) => h.pushStatus(b.hardcoverBookID, fromLocal[b.status] ?? null));
});
