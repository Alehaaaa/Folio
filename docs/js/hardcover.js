// Your Hardcover account, as on iOS (app/Core/Hardcover.swift): your shelves
// (Want to Read, Currently Reading, Read, Paused, Did Not Finish) and
// ratings come in, and a status or rating you set here goes back out.
// Statuses also land in bookStates, so they sync to your other devices.

import { db, prefs, emit, on } from "./db.js";
import { hardcoverRaw } from "./extensions.js";
import { stateKeys, STATUS } from "./states.js";
import { values } from "./sync.js";

export const hc = {
  user: prefs.get("hc.user", null),
  shelves: [], // [{ userBookID, status, rating, updatedAt, book }]
  loading: false,
  lastError: null,
  lastLoad: prefs.get("hc.lastLoad", 0),
};

export const hasToken = () => !!prefs.get("hardcover.token", "");

export async function query(q, variables = {}) {
  const j = JSON.parse(await hardcoverRaw(q, variables));
  if (j.errors) throw new Error(j.errors[0]?.message || "Hardcover error");
  return j.data;
}

const BOOK = "id title slug pages release_year rating ratings_count description cached_contributors image { url }";
const USER_BOOK = `id status_id rating date_added updated_at edition_id edition { title pages image { url } } book { ${BOOK} }`;

/** A Hardcover book as a catalogue book (catalog.js shape). */
export function fromHC(b, edition) {
  if (!b) return null;
  const contributors = Array.isArray(b.cached_contributors) ? b.cached_contributors : [];
  const author = contributors.map((c) => c.author?.name || c.name).filter(Boolean).slice(0, 3).join(", ");
  return {
    key: "hc:" + b.id, hcID: b.id, title: edition?.title || b.title, author,
    cover: edition?.image?.url || b.image?.url || null, year: b.release_year || null,
    pages: edition?.pages || b.pages || null, rating: b.rating || null, summary: b.description || null, slug: b.slug, source: "Hardcover",
  };
}

export async function loadShelves({ force = false } = {}) {
  if (!hasToken() || hc.loading) return;
  if (!force && Date.now() - hc.lastLoad < 5 * 60e3 && hc.shelves.length) return;
  hc.loading = true; emit("hardcover");
  try {
    if (!hc.user) {
      const d = await query("query { me { id username name } }");
      const me = Array.isArray(d.me) ? d.me[0] : d.me;
      if (!me?.id) throw new Error("Hardcover didn't recognise that token");
      hc.user = { id: me.id, username: me.username, name: me.name };
      prefs.set("hc.user", hc.user);
    }
    const rows = [];
    for (let after = 0; ; ) {
      const d = await query(`query All($uid: Int!, $after: Int!) { user_books(where: {user_id: {_eq: $uid}, id: {_gt: $after}}, order_by: {id: asc}, limit: 200) { ${USER_BOOK} } }`, { uid: hc.user.id, after });
      const page = d.user_books || [];
      rows.push(...page);
      if (page.length < 200) break;
      after = page[page.length - 1].id;
    }
    hc.shelves = rows.map((r) => ({
      userBookID: r.id, status: r.status_id, rating: r.rating == null ? null : Number(r.rating),
      updatedAt: Date.parse(r.updated_at || r.date_added) || 0, book: fromHC(r.book, r.edition),
    })).filter((r) => r.book);
    await db.put("kv", "hc.shelves", hc.shelves);
    hc.lastLoad = Date.now(); prefs.set("hc.lastLoad", hc.lastLoad);
    hc.lastError = null;
    adoptIntoStates();
  } catch (e) {
    hc.lastError = String(e.message || e);
  } finally {
    hc.loading = false; emit("hardcover");
  }
}

// Hardcover's statuses become yours where Hardcover's change is the newer one.
function adoptIntoStates() {
  let all = {};
  try { all = JSON.parse(values.get("bookStates") || "{}"); } catch {}
  let changed = false;
  for (const r of hc.shelves) {
    for (const k of stateKeys(r.book.hcID, r.book.title, r.book.author)) {
      const s = { statusConfirmed: false, ratingConfirmed: false, ...(all[k] || {}) };
      if (r.status && (s.status !== r.status) && (s.statusAt || 0) < r.updatedAt) { s.status = r.status; s.statusAt = r.updatedAt; changed = true; }
      if (r.rating && s.rating !== r.rating && (s.ratingAt || 0) < r.updatedAt) { s.rating = r.rating; s.ratingAt = r.updatedAt; changed = true; }
      all[k] = s;
    }
  }
  if (changed) { values.set("bookStates", JSON.stringify(all)); emit("states"); }
}

/** A status set here for a Hardcover book goes to your Hardcover shelf. */
export async function pushStatus(hcID, status) {
  if (!hasToken() || !hcID) return;
  try {
    const existing = hc.shelves.find((r) => r.book.hcID === hcID);
    if (status == null) {
      if (existing) await query("mutation Remove($id: Int!) { delete_user_book(id: $id) { id } }", { id: existing.userBookID });
    } else if (existing) {
      await query("mutation S($id: Int!, $s: Int!) { update_user_book(id: $id, object: {status_id: $s}) { id error } }", { id: existing.userBookID, s: status });
    } else {
      await query("mutation I($b: Int!, $s: Int!) { insert_user_book(object: {book_id: $b, status_id: $s}) { id error } }", { b: hcID, s: status });
    }
    await loadShelves({ force: true });
  } catch (e) { hc.lastError = String(e.message || e); emit("hardcover"); }
}

export async function pushRating(hcID, rating) {
  if (!hasToken() || !hcID) return;
  try {
    let existing = hc.shelves.find((r) => r.book.hcID === hcID);
    if (!existing) { await pushStatus(hcID, STATUS.read); existing = hc.shelves.find((r) => r.book.hcID === hcID); }
    if (existing) await query("mutation R($id: Int!, $r: numeric) { update_user_book(id: $id, object: {rating: $r}) { id error } }", { id: existing.userBookID, r: rating });
    await loadShelves({ force: true });
  } catch (e) { hc.lastError = String(e.message || e); emit("hardcover"); }
}

export async function trending() {
  const to = new Date(), from = new Date(Date.now() - 30 * 86400e3);
  const day = (d) => d.toISOString().slice(0, 10);
  const d = await query("query Trending($from: date!, $to: date!) { books_trending(from: $from, to: $to, limit: 30, offset: 0) { ids } }", { from: day(from), to: day(to) });
  const ids = [...new Set(d.books_trending?.ids || [])];
  if (!ids.length) return [];
  const b = await query(`query Books($ids: [Int!]) { books(where: {id: {_in: $ids}}) { ${BOOK} } }`, { ids });
  const order = new Map(ids.map((id, i) => [id, i]));
  return (b.books || []).map((x) => fromHC(x)).sort((a, c) => order.get(a.hcID) - order.get(c.hcID));
}

export function signOut() {
  hc.user = null; hc.shelves = []; prefs.set("hc.user", null); db.del("kv", "hc.shelves"); emit("hardcover");
}

export async function startHardcover() {
  hc.shelves = (await db.get("kv", "hc.shelves")) || [];
  emit("hardcover");
  loadShelves();
  addEventListener("folio:prefs", (e) => { if (e.detail === "hardcover.token") { hc.user = null; prefs.set("hc.user", null); loadShelves({ force: true }); } });
  setInterval(() => { if (document.visibilityState === "visible") loadShelves(); }, 5 * 60e3);
}
