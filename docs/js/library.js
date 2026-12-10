// The library: books kept in IndexedDB with their files and covers.
// Field names follow LocalBook in app/Core/Models.swift where they overlap,
// so Folio Sync records read the same on every device.

import { db, emit, prefs } from "./db.js";
import { readEPUB, isZip } from "./epub.js";

export const library = {
  books: [],
  collections: [],
  ready: null,
};

const coverURLs = new Map();

export async function loadLibrary() {
  library.books = (await db.all("books")).sort((a, b) => (a.addedAt || 0) - (b.addedAt || 0));
  for (const b of library.books) lastStatus.set(b.id, b.status);
  library.collections = (await db.get("kv", "collections")) || [];
  emit("library");
}
library.ready = loadLibrary();

export const book = (id) => library.books.find((b) => b.id === id);

/** Same as BookMatch.key in app/Core/Extensions.swift. */
export function matchKey(author, title) {
  let a = String(author || "").toLowerCase().replaceAll("-", " ");
  if (a.includes(",")) {
    const parts = a.split(",").map((p) => p.trim());
    if (parts.length === 2) a = parts[1] + " " + parts[0];
  }
  const words = a.split(" ").filter((w) => w.length);
  const last = words.length ? words[words.length - 1] : "";
  let t = String(title || "").toLowerCase();
  if (a) t = t.replaceAll(a, "");
  if (last) t = t.replaceAll(last, "");
  t = t.replace(/^ *[0-9]+/, "");
  t = t.replace(/\(.*\)/, " ");
  t = t.replace(/\[.*\]/, " ");
  t = t.replaceAll(": a novel", " ");
  const combined = (last + " " + t).normalize("NFD").replace(/\p{M}/gu, "");
  return [...combined].filter((ch) => /[\p{L}\p{N}]/u.test(ch)).join("");
}

/** The keys Folio Sync knows a book by, best first (CloudSync.keys). */
export function syncKeys(b) {
  const keys = [];
  if (b.hardcoverBookID) keys.push("hc:" + b.hardcoverBookID);
  const isbn = (b.isbn || "").replace(/[^0-9X]/g, "");
  if (isbn) keys.push("isbn:" + isbn);
  if (b.syncKey) keys.push(b.syncKey);
  const t = matchKey(b.author, b.title);
  if (t && !keys.includes("t:" + t)) keys.push("t:" + t);
  return keys;
}
export const syncName = (b) => syncKeys(b).find((k) => k.startsWith("t:"));

export async function sha256Hex(buf) {
  const d = await crypto.subtle.digest("SHA-256", buf);
  return [...new Uint8Array(d)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

const lastStatus = new Map();
export async function save(b, { touch = true, fromStates = false } = {}) {
  if (touch) b.changedAt = Date.now();
  const i = library.books.findIndex((x) => x.id === b.id);
  const before = lastStatus.get(b.id) ?? (i >= 0 ? library.books[i].status : undefined);
  if (before !== undefined && before !== b.status && !fromStates && !b.cloudOnly) emit("status-changed", b);
  lastStatus.set(b.id, b.status);
  if (i >= 0) library.books[i] = b; else library.books.push(b);
  await db.put("books", b.id, b);
  emit("library", b.id);
}

export async function update(id, change, opts) {
  const b = book(id);
  if (!b) return;
  if (!lastStatus.has(id)) lastStatus.set(id, b.status);
  change(b);
  await save(b, opts);
}

/** Imports an EPUB file (a File or Blob). Returns the book, or the copy already here. */
export async function importEPUB(blob, { fileName, extra = {}, quiet = false } = {}) {
  const buf = new Uint8Array(await blob.arrayBuffer());
  if (!isZip(buf)) throw new Error("That file isn't an EPUB.");
  const info = await readEPUB(blob);
  const sha = await sha256Hex(buf);
  const existing = library.books.find((b) => b.fileSha === sha && !b.cloudOnly);
  if (existing) return existing;
  const key = matchKey(extra.author ?? info.author, extra.title ?? info.title);
  // A book known from another device (cloud only) takes the file in its place.
  const waiting = library.books.find((b) => b.cloudOnly && key && b.syncKey === "t:" + key);
  const id = waiting?.id || crypto.randomUUID().toUpperCase();
  const b = Object.assign(waiting || {
    id, addedAt: Date.now(), progress: 0, chapter: 0, fraction: 0, status: "none", collections: [],
  }, {
    title: info.title, author: info.author, language: info.language, isbn: info.isbn,
    series: info.series, seriesIndex: info.seriesIndex, summary: info.summary, publisher: info.publisher,
    publishedYear: info.year, genres: info.genres, pages: info.pages, format: "epub",
    fileName: fileName || blob.name || info.title + ".epub", fileSha: sha, fileSize: buf.length,
    fileAt: Date.now(), hasCover: !!info.cover, cloudOnly: false,
  }, extra);
  b.syncKey ||= key ? "t:" + key : null;
  await db.put("files", id, new Blob([buf], { type: "application/epub+zip" }));
  if (info.cover) await db.put("covers", id, info.cover);
  coverURLs.delete(id);
  await save(b);
  if (!quiet) emit("imported", b);
  return b;
}

export async function fileFor(id) { return db.get("files", id); }

export async function remove(id, { tombstone = true } = {}) {
  const b = book(id);
  if (!b) return;
  library.books = library.books.filter((x) => x.id !== id);
  await db.del("books", id); await db.del("files", id); await db.del("covers", id);
  coverURLs.delete(id);
  if (tombstone) {
    const removed = prefs.get("sync.removed", {});
    for (const k of syncKeys(b)) removed[k] = Date.now();
    prefs.set("sync.removed", removed);
  }
  emit("library", id);
}

/** An address for the book's cover: its own picture, or the one picked from the web. */
export async function coverURL(b) {
  if (!b) return null;
  if (coverURLs.has(b.id)) return coverURLs.get(b.id);
  let url = null;
  if (b.coverURL) url = b.coverURL;
  else if (b.hasCover) {
    const blob = await db.get("covers", b.id);
    if (blob) url = URL.createObjectURL(blob);
  }
  coverURLs.set(b.id, url);
  return url;
}
export function forgetCover(id) { coverURLs.delete(id); }

export async function setCollections(list) {
  library.collections = list;
  await db.put("kv", "collections", list);
  emit("library");
}

export const statusLabel = { none: "No Status", wantToRead: "Want to Read", reading: "Reading", finished: "Finished" };
