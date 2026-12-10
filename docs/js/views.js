// The screens: Home, Library, Discover, a book's page, Downloads and Settings.

import { h, esc, icon, coverHTML, toast, sheet, menu, confirmSheet, toggleHTML, timeAgo, bytes } from "./ui.js";
import { prefs, on, db } from "./db.js";
import { library, book, coverURL, remove, update, statusLabel, matchKey, syncName, forgetCover, setCollections } from "./library.js";
import { renderNook, nookHidden, showInNook, hideFromNook } from "./nook.js";
import { openReader, THEMES } from "./reader.js";
import * as catalog from "./catalog.js";
import { queue, enqueue, enqueuePicked, cancel, retry, dismiss, clearFinished, findCopies, preferred } from "./downloads.js";
import { COMMON, code as langCode, displayName as langName, readingLanguage, browserLanguage, titleIn } from "./language.js";
import { extStore, ordered, isEnabled, setEnabled, configFor, setConfig, move, checkForUpdates, installFromURL, removeExtension, invoke } from "./extensions.js";
import { sync, syncNow, displayCode, normalizedCode, want, wanted, values, useWebDAV, useFolioStore, usePCloud, signOutPCloud } from "./sync.js";
import { proxyList, DEFAULT_PROXIES } from "./net.js";
import { go, importFiles } from "./app.js";
import { hc, hasToken, loadShelves, pushStatus, pushRating, trending as hcTrending, signOut } from "./hardcover.js";
import { stateKeys, stateFor, setStatus as setBookState, setRating, STATUS, STATUS_LABEL, secondsRead, dayKey, collectionNames, addCollection, removeCollection } from "./states.js";

// Re-render the current page when what it shows changes; stops when the page goes.
function live(page, events, draw) {
  let t;
  const offs = events.map((e) => on(e, () => { clearTimeout(t); t = setTimeout(() => { if (page.isConnected) draw(); else offs.forEach((o) => o()); }, 120); }));
}

function header(title, actions = "") {
  return `<h1 class="page-title"><span>${esc(title)}</span><span class="actions">${actions}</span></h1>`;
}

function filePicker(onFiles) {
  const input = h(`<input type="file" accept=".epub,application/epub+zip" multiple hidden>`);
  input.onchange = () => { onFiles([...input.files]); input.remove(); };
  document.body.append(input);
  input.click();
}

// A library book or a catalogue book as a tile.
async function tile(b, { lib = false } = {}) {
  const src = lib ? await coverURL(b) : b.cover;
  const progress = lib && b.progress > 0 && b.status !== "finished" ? `<div class="bar"><i style="width:${Math.round(b.progress * 100)}%"></i></div>` : "";
  const done = lib && b.status === "finished" ? `<span style="color:var(--olive)">✓</span>` : "";
  const cloud = lib && b.cloudOnly ? `<span class="badge">On your devices</span>` : "";
  const el = h(`<button class="tile">${coverHTML(src, b.title, b.author)}<div class="title">${esc(b.title)}</div>
    <div class="author"><span>${esc(b.author || "")}</span>${done}</div>${progress}</button>`);
  if (cloud) el.querySelector(".cover").insertAdjacentHTML("beforeend", cloud);
  el.onclick = () => go(lib ? "#/book/lib/" + b.id : "#/book/cat/" + encodeURIComponent(JSON.stringify(b)));
  if (lib) el.oncontextmenu = (e) => { e.preventDefault(); bookMenu(b, { x: e.clientX, y: e.clientY }); };
  return el;
}

function bookMenu(b, at) {
  const items = [];
  if (!b.cloudOnly) items.push({ label: "Read", run: () => openReader(b.id) });
  for (const [s, label] of Object.entries(statusLabel)) if (s !== b.status) items.push({ label: s === "none" ? "Clear Status" : "Mark as " + label, run: () => setStatus(b, s) });
  items.push("-");
  if (!b.cloudOnly) items.push({ label: nookHidden()[(b.hardcoverBookID ? "hc-" + b.hardcoverBookID : "key-" + matchKey(b.author, b.title))] ? "Show in Nook" : "Hide from Nook", run: () => toggleNook(b) });
  if (!b.cloudOnly) items.push({ label: "Add to Collection…", run: () => collectionSheet(b) });
  if (!b.cloudOnly) items.push({ label: "Download EPUB", run: () => downloadFile(b) });
  items.push({ label: "Remove from Library", danger: true, run: () => removeBook(b) });
  menu(at, items);
}

function collectionSheet(b) {
  const draw = () => {
    const names = collectionNames();
    const mine = new Set(book(b.id)?.collections || []);
    s.body.innerHTML = `<div class="group">${names.map((n) => `<div class="row"><span class="label">${esc(n)}</span>${toggleHTML(mine.has(n), `data-c="${esc(n)}"`)}</div>`).join("") || `<div class="row muted">No collections yet.</div>`}</div>
      <div class="group" style="margin-top:14px"><label class="row"><input type="text" placeholder="New collection" style="text-align:left;color:var(--ink)"><button class="btn ghost">Add</button></label></div>`;
    s.body.querySelectorAll("[data-c]").forEach((x) => x.onchange = () => update(b.id, (y) => {
      const set = new Set(y.collections || []);
      if (x.checked) set.add(x.dataset.c); else set.delete(x.dataset.c);
      y.collections = [...set].sort();
    }));
    s.body.querySelector("button.btn").onclick = async () => {
      const name = s.body.querySelector("input").value.trim();
      if (!name) return;
      addCollection(name);
      await update(b.id, (y) => { y.collections = [...new Set([...(y.collections || []), name])].sort(); });
      draw();
    };
  };
  const s = sheet("Collections", "");
  draw();
}

function toggleNook(b) {
  const key = b.hardcoverBookID ? "hc-" + b.hardcoverBookID : "key-" + matchKey(b.author, b.title);
  if (nookHidden()[key]) showInNook(key); else hideFromNook(b);
  toast(nookHidden()[key] ? "Hidden from the nook" : "Back in the nook");
}

async function setStatus(b, s) {
  await update(b.id, (x) => { x.status = s; if (s === "finished") { x.finishedAt = Date.now(); x.progress = Math.max(x.progress || 0, 1); } else x.finishedAt = null; });
}

async function downloadFile(b) {
  const blob = await db.get("files", b.id);
  if (!blob) return toast("The file isn't in this browser.");
  const a = h(`<a download="${esc(b.fileName || b.title + ".epub")}"></a>`);
  a.href = URL.createObjectURL(blob);
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 4000);
}

async function removeBook(b) {
  if (!(await confirmSheet("Remove from Library?", `“${b.title}” will be removed here${sync.enabled ? " and on your synced devices" : ""}.`, "Remove", true))) return;
  await remove(b.id);
  toast("Removed");
  if (location.hash.includes(b.id)) go("#/library");
}

// ---------- Home ----------

export async function home(page) {
  const draw = async () => {
    const reading = library.books.filter((b) => !b.cloudOnly && b.status === "reading").sort((a, b) => (b.lastOpenedAt || 0) - (a.lastOpenedAt || 0));
    page.innerHTML = header("Home", `<button class="icon-btn" data-add aria-label="Add books">${icon.plus}</button>`)
      + `<div class="nook-host"></div><div class="home-more"></div>`;
    page.querySelector("[data-add]").onclick = () => filePicker(importFiles);
    await renderNook(page.querySelector(".nook-host"), { onOpen: (b) => go("#/book/lib/" + b.id) });
    const more = page.querySelector(".home-more");
    // Reading activity, like Home's goals strip.
    const today = dayKey();
    const goal = prefs.get("goals.dailyMinutes", 20);
    let streak = 0;
    for (let d = new Date(); streak < 3650; d.setDate(d.getDate() - 1)) { if (secondsRead(dayKey(d)) >= 60) streak++; else if (dayKey(d) !== today) break; }
    const finishedThisYear = library.books.filter((b) => b.finishedAt && new Date(b.finishedAt).getFullYear() === new Date().getFullYear()).length;
    more.innerHTML = `<h2 class="section">Your reading</h2><div class="stat-row">
      <div class="panel stat"><div class="eyebrow">Today</div><div class="n">${Math.round(secondsRead(today) / 60)} <span class="muted small">of ${goal} min</span></div></div>
      <div class="panel stat"><div class="eyebrow">Streak</div><div class="n">${streak} <span class="muted small">day${streak === 1 ? "" : "s"}</span></div></div>
      <div class="panel stat"><div class="eyebrow">Finished in ${new Date().getFullYear()}</div><div class="n">${finishedThisYear}</div></div>
      <div class="panel stat"><div class="eyebrow">Library</div><div class="n">${library.books.filter((b) => !b.cloudOnly).length}</div></div></div>`;
    if (reading.length) {
      more.insertAdjacentHTML("afterbegin", `<h2 class="section">Continue reading</h2><div class="row-scroll cont"></div>`);
      const row = more.querySelector(".cont");
      for (const b of reading.slice(0, 12)) row.append(await tile(b, { lib: true }));
    }
  };
  await draw();
  live(page, ["library", "values", "states"], draw);
}

// ---------- Library ----------

export async function libraryView(page) {
  let filter = prefs.get("library.filter", "all");
  let q = "";
  const sorts = { added: "Recently Added", opened: "Recently Read", title: "Title", author: "Author" };
  let mode = prefs.get("library.mode", "books");
  page.innerHTML = header("Library", `<button class="icon-btn" data-sort aria-label="Sort">${icon.sort}</button><button class="icon-btn" data-add aria-label="Add books">${icon.plus}</button>`)
    + `<label class="search">${icon.discover}<input type="search" placeholder="Title or author" aria-label="Search your library"></label>
       <div class="segmented modes"><button data-m="books">My Books</button><button data-m="shelves">My Shelves</button></div>
       <div class="chips filters" role="tablist"></div><div class="lib-grid"></div>`;
  page.querySelectorAll("[data-m]").forEach((b) => b.onclick = () => { mode = b.dataset.m; prefs.set("library.mode", mode); filter = "all"; draw(); if (mode === "shelves") loadShelves(); });
  page.querySelector("[data-add]").onclick = () => filePicker(importFiles);
  page.querySelector("[data-sort]").onclick = (e) => menu(e.currentTarget, Object.entries(sorts).map(([k, label]) => ({
    label: (prefs.get("library.sort", "added") === k ? "✓ " : "   ") + label, run: () => { prefs.set("library.sort", k); draw(); },
  })));
  page.querySelector("input").oninput = (e) => { q = e.target.value.toLowerCase(); draw(); };
  const draw = async () => {
    const filters = { all: "All", wantToRead: "Want to Read", reading: "Reading", finished: "Finished" };
    for (const c of collectionNames()) filters["c:" + c] = c;
    if (sync.remote.size) filters.cloud = "On Other Devices";
    page.querySelectorAll("[data-m]").forEach((b) => b.classList.toggle("active", b.dataset.m === mode));
    if (mode === "shelves") return drawShelves();
    const seg = page.querySelector(".filters");
    seg.innerHTML = Object.entries(filters).map(([k, l]) => `<button class="chip ${filter === k ? "active" : ""}" data-f="${esc(k)}">${esc(l)}</button>`).join("");
    seg.querySelectorAll("button").forEach((b) => b.onclick = () => { filter = b.dataset.f; prefs.set("library.filter", filter); draw(); });
    let list = library.books.filter((b) => !b.cloudOnly);
    if (filter === "cloud") list = [...sync.remote.entries()].map(([name, r]) => ({ id: "remote:" + name, title: r.title, author: r.author, cloudOnly: true, remoteName: name, status: r.status, progress: r.progress, meta: r.meta }));
    else if (filter.startsWith("c:")) list = list.filter((b) => (b.collections || []).includes(filter.slice(2)));
    else if (filter !== "all") list = list.filter((b) => b.status === filter);
    if (q) list = list.filter((b) => (b.title + " " + b.author).toLowerCase().includes(q));
    const sort = prefs.get("library.sort", "added");
    const by = { added: (a, b) => (b.addedAt || 0) - (a.addedAt || 0), opened: (a, b) => (b.lastOpenedAt || 0) - (a.lastOpenedAt || 0),
      title: (a, b) => a.title.localeCompare(b.title), author: (a, b) => (a.author || "").split(" ").pop().localeCompare((b.author || "").split(" ").pop()) };
    list.sort(by[sort] || by.added);
    const grid = page.querySelector(".lib-grid");
    if (!library.books.filter((b) => !b.cloudOnly).length && filter !== "cloud") {
      grid.innerHTML = `<div class="empty">${icon.library}<h3>Your library is empty</h3><p>Add EPUBs from this computer, drop them on the window, or find books in Discover.</p>
        <button class="btn" data-add2>${icon.plus} Add EPUBs</button>${sync.enabled ? "" : `<p class="small" style="margin-top:20px">Have Folio on your iPhone or Mac? <a href="#/settings/sync">Turn on Folio Sync</a> to bring your library here.</p>`}</div>`;
      grid.querySelector("[data-add2]").onclick = () => filePicker(importFiles);
      return;
    }
    const g = h(`<div class="grid"></div>`);
    for (const b of list) {
      if (b.remoteName) {
        const el = h(`<button class="tile">${coverHTML(b.meta?.cover, b.title, b.author)}<div class="title">${esc(b.title)}</div><div class="author"><span>${esc(b.author)}</span></div></button>`);
        el.querySelector(".cover").insertAdjacentHTML("beforeend", `<span class="badge">${wanted(b.remoteName) ? "Asked for" : "On your devices"}</span>`);
        el.onclick = () => fetchRemote(b.remoteName, b);
        g.append(el);
      } else g.append(await tile(b, { lib: true }));
    }
    grid.innerHTML = "";
    grid.append(list.length ? g : h(`<p class="empty">No books here.</p>`));
  };
  const drawShelves = async () => {
    const seg = page.querySelector(".filters");
    const grid = page.querySelector(".lib-grid");
    if (!hasToken()) {
      seg.innerHTML = "";
      grid.innerHTML = `<div class="empty">${icon.bookmark}<h3>Your Hardcover shelves</h3><p>Add your Hardcover API token in Settings to see Want to Read, Currently Reading and Read here, as in the app.</p><button class="btn" onclick="location.hash='#/settings'">Open Settings</button></div>`;
      return;
    }
    const counts = {};
    for (const r of hc.shelves) counts[r.status] = (counts[r.status] || 0) + 1;
    const shelf = filter === "all" ? 1 : Number(filter) || 1;
    seg.innerHTML = Object.entries(STATUS_LABEL).map(([k, l]) => `<button class="chip ${shelf === Number(k) ? "active" : ""}" data-f="${k}">${esc(l)} <span class="muted">${counts[k] || 0}</span></button>`).join("");
    seg.querySelectorAll("button").forEach((b) => b.onclick = () => { filter = b.dataset.f; draw(); });
    let list = hc.shelves.filter((r) => r.status === shelf).sort((a, b) => b.updatedAt - a.updatedAt).map((r) => r.book);
    if (q) list = list.filter((b) => (b.title + " " + b.author).toLowerCase().includes(q));
    if (!list.length) { grid.innerHTML = hc.loading ? `<p class="muted"><span class="spinner"></span> Loading your shelves…</p>` : hc.lastError ? `<p class="empty">${esc(hc.lastError)}</p>` : `<p class="empty">Nothing on this shelf.</p>`; return; }
    const g = h(`<div class="grid"></div>`);
    for (const b of list) g.append(await tile(b));
    grid.innerHTML = ""; grid.append(g);
  };
  await draw();
  if (mode === "shelves") loadShelves();
  live(page, ["library", "sync", "hardcover"], draw);
}

async function fetchRemote(name, b) {
  const offered = sync.offers.has(name);
  const s = sheet(b.title, `<p class="muted">${esc(b.author)}</p>
    <p>${offered ? "Another device has sent this book. Bring it here?" : "This book is on your other devices. Folio can ask them for the same file; it arrives the next time one of them has Folio open. Or look for a copy in your sources now."}</p>
    <div class="book-actions"><button class="btn" data-get>${offered ? "Bring It Here" : wanted(name) ? "Asked Already" : "Ask My Devices"}</button>
    <button class="btn secondary" data-find>Find a Copy</button></div>`);
  s.body.querySelector("[data-get]").onclick = async (e) => {
    e.target.disabled = true; e.target.innerHTML = `<span class="spinner"></span> Working…`;
    try { await want(name); toast(offered ? "Added to your library" : "Asked your other devices"); s.close(); }
    catch (err) { toast(err.message); e.target.disabled = false; }
  };
  s.body.querySelector("[data-find]").onclick = () => { s.close(); enqueue({ title: b.title, author: b.author }); toast("Looking for it in your sources"); go("#/downloads"); };
}

// ---------- Discover ----------

let discoverCache = null;
export async function discover(page, [query = ""]) {
  page.innerHTML = header("Discover") + `<label class="search">${icon.discover}<input type="search" placeholder="Books, authors" aria-label="Search books" value="${esc(query)}"></label><div class="disc"></div>`;
  const input = page.querySelector("input");
  const out = page.querySelector(".disc");
  let t;
  input.oninput = () => { clearTimeout(t); t = setTimeout(() => { history.replaceState(null, "", "#/discover/" + encodeURIComponent(input.value)); show(input.value); }, 350); };
  if (innerWidth > 860) input.focus();
  const show = async (q) => {
    if (q.trim()) {
      out.innerHTML = `<p class="muted" style="margin-top:24px"><span class="spinner"></span> Searching…</p>`;
      const results = await catalog.search(q);
      if (input.value !== q) return;
      out.innerHTML = results.length ? "" : `<p class="empty">Nothing found for “${esc(q)}”.</p>`;
      const g = h(`<div class="grid"></div>`);
      for (const b of results) g.append(await tile(b));
      out.append(g);
      // Your sources can search too.
      if (extStore.installed.size) {
        const more = h(`<p style="margin-top:26px"><button class="btn secondary">${icon.download} Search my download sources for “${esc(q)}”</button></p>`);
        more.querySelector("button").onclick = () => findSourceSheet({ title: q, author: "" }, { free: true });
        out.append(more);
      }
      return;
    }
    out.innerHTML = `<p class="muted" style="margin-top:24px"><span class="spinner"></span></p>`;
    discoverCache ||= Promise.all([
      hasToken() ? hcTrending().then((books) => [{ title: "Trending on Hardcover", books }]).catch(() => []) : Promise.resolve([]),
      catalog.discoverRows(),
    ]).then(([a, b]) => [...a, ...b]);
    const rows = await discoverCache;
    if (input.value.trim()) return;
    out.innerHTML = "";
    for (const r of rows) {
      if (!r.books.length) continue;
      out.append(h(`<h2 class="section">${esc(r.title)}</h2>`));
      const row = h(`<div class="row-scroll"></div>`);
      for (const b of r.books.slice(0, 20)) row.append(await tile(b));
      out.append(row);
    }
    if (!out.children.length) out.innerHTML = `<p class="empty">Discover couldn't load. Check your connection.</p>`;
  };
  show(query);
}

// ---------- A book's page ----------

export async function bookPage(page, [kind, ref]) {
  let b, lib = null;
  if (kind === "lib") { lib = book(ref); if (!lib) { go("#/library"); return; } }
  else { try { b = JSON.parse(ref); } catch { go("#/discover"); return; } }
  // A catalogue book you own opens as your copy.
  if (b && !lib) {
    const k = matchKey(b.author, b.title);
    lib = library.books.find((x) => !x.cloudOnly && (matchKey(x.author, x.title) === k || (b.hcID && x.hardcoverBookID === b.hcID)));
  }
  const draw = async (more) => {
    const src = lib ? await coverURL(lib) : (more?.coverLarge || b.cover);
    const d = lib || more || b;
    const summary = (lib?.summary || more?.summary || "").replace(/<[^>]+>/g, "");
    page.innerHTML = `<button class="back" onclick="history.back()">${icon.back} Back</button>
      <div class="book-hero" style="margin-top:14px">
        ${coverHTML(src, d.title, d.author)}
        <div>
          ${d.series ? `<div class="eyebrow">${esc(d.series)}${d.seriesIndex ? " · Book " + esc(d.seriesIndex) : ""}</div>` : ""}
          <h1>${esc(d.title)}</h1>
          <div class="by">${esc(d.author || "")}</div>
          <div class="facts">
            ${lib ? `<div><b>${statusLabel[lib.status] || "No Status"}</b>Status</div>` : ""}
            ${lib && lib.progress > 0 ? `<div><b>${Math.round(lib.progress * 100)}%</b>Read</div>` : ""}
            ${d.pages ? `<div><b>${d.pages}</b>Pages</div>` : ""}
            ${(d.publishedYear || d.year) ? `<div><b>${d.publishedYear || d.year}</b>Published</div>` : ""}
            ${d.rating ? `<div><b>${Number(d.rating).toFixed(1)}</b>Rating</div>` : ""}
            ${d.language ? `<div><b>${esc(String(d.language).toUpperCase())}</b>Language</div>` : ""}
          </div>
          <div class="book-actions"></div>
          ${summary ? `<div class="summary clamp">${esc(summary)}</div>` : more ? "" : `<p class="muted"><span class="spinner"></span></p>`}
          ${(d.genres || []).length ? `<div class="chips">${d.genres.slice(0, 8).map((g) => `<span class="chip">${esc(g)}</span>`).join("")}</div>` : ""}
          ${lib ? `<p class="small muted" style="margin-top:18px">${esc(lib.fileName || "")}${lib.fileSize ? " · " + bytes(lib.fileSize) : ""}${lib.publisher ? " · " + esc(lib.publisher) : ""}</p>` : ""}
        </div>
      </div><div class="more-by"></div>`;
    const s = page.querySelector(".summary");
    if (s) s.onclick = () => s.classList.toggle("clamp");
    const actions = page.querySelector(".book-actions");
    if (lib) {
      actions.innerHTML = `<button class="btn" data-read>${icon.book} ${lib.progress > 0 ? "Continue" : "Read"}</button>
        <button class="btn secondary" data-status>${statusLabel[lib.status] === "No Status" ? "Set Status" : statusLabel[lib.status]}</button>
        <button class="btn secondary" data-edit>${icon.edit} Edit Details</button>
        <button class="icon-btn" data-more aria-label="More">${icon.more}</button>`;
      actions.querySelector("[data-read]").onclick = () => openReader(lib.id);
      actions.querySelector("[data-status]").onclick = (e) => menu(e.currentTarget, Object.entries(statusLabel).map(([k, l]) => ({ label: (lib.status === k ? "✓ " : "   ") + l, run: () => setStatus(lib, k) })));
      actions.querySelector("[data-edit]").onclick = () => editDetails(lib);
      actions.querySelector("[data-more]").onclick = (e) => bookMenu(lib, e.currentTarget);
    } else {
      const queued = queue.jobs.find((j) => matchKey(j.author, j.title) === matchKey(b.author, b.title) && !["failed", "cancelled"].includes(j.state));
      const keys = stateKeys(b.hcID, b.title, b.author);
      const st = stateFor(keys);
      actions.innerHTML = `<button class="btn" data-get ${queued ? "disabled" : ""}>${icon.download} ${queued ? (queued.state === "done" ? "Downloaded" : "In Downloads") : "Get Book"}</button>
        <button class="btn secondary" data-state>${st.status ? (st.status === STATUS.wantToRead ? "✓ " : "") + STATUS_LABEL[st.status] : "Want to Read"}</button>
        <button class="btn secondary" data-find>Find Source</button>
        <span class="stars" aria-label="Your rating">${[1, 2, 3, 4, 5].map((n) => `<button class="star ${st.rating >= n ? "on" : st.rating >= n - 0.5 ? "half" : ""}" data-star="${n}" aria-label="${n} stars">★</button>`).join("")}</span>`;
      actions.querySelector("[data-state]").onclick = (e) => {
        const set = (v) => { setBookState(keys, v); pushStatus(b.hcID, v); draw(more); };
        if (!st.status) { set(STATUS.wantToRead); toast(hasToken() && b.hcID ? "Added to Want to Read on Hardcover" : "Added to Want to Read"); return; }
        menu(e.currentTarget, [...Object.entries(STATUS_LABEL).map(([k, l]) => ({ label: (st.status === Number(k) ? "✓ " : "   ") + l, run: () => set(Number(k)) })),
          "-", { label: "Remove Status", danger: true, run: () => set(null) }]);
      };
      actions.querySelectorAll("[data-star]").forEach((x) => x.onclick = () => { const n = Number(x.dataset.star); const r = st.rating === n ? null : n; setRating(keys, r); pushRating(b.hcID, r); draw(more); });
      actions.querySelector("[data-get]").onclick = () => { enqueue({ title: b.title, author: b.author, cover: b.cover, hardcoverBookID: b.hcID, olKey: b.olKey }); toast("Looking for it in your sources"); draw(more); };
      actions.querySelector("[data-find]").onclick = () => findSourceSheet(b);
    }
    if (more?.others?.length) {
      const host = page.querySelector(".more-by");
      host.append(h(`<h2 class="section">More by ${esc((d.author || "").split(",")[0])}</h2>`));
      const row = h(`<div class="row-scroll"></div>`);
      for (const o of more.others.slice(0, 16)) row.append(await tile(o));
      host.append(row);
    }
  };
  await draw(null);
  if (lib) { live(page, ["library"], () => { lib = book(lib.id); if (lib) draw(lastMore); }); }
  let lastMore = null;
  const base = b || { title: lib.title, author: lib.author, hcID: lib.hardcoverBookID };
  const [more, others] = await Promise.all([lib?.summary ? Promise.resolve({}) : catalog.details(base), catalog.byAuthor(base.author, base.title)]);
  lastMore = { ...more, others };
  if (page.isConnected) draw(lastMore);
}

/** Find Source: every enabled source's copies of a book, to pick one. */
export function findSourceSheet(b, { free = false } = {}) {
  const s = sheet("Find Source", `<p class="muted">${esc(b.title)}${b.author ? " · " + esc(b.author) : ""}</p><div class="fs-status muted small"><span class="spinner"></span> Searching your sources…</div><div class="group fs-list" style="margin-top:12px" hidden></div><details class="small muted" style="margin-top:14px"><summary>Activity</summary><pre class="fs-log" style="white-space:pre-wrap"></pre></details>`);
  const list = s.body.querySelector(".fs-list");
  const logEl = s.body.querySelector(".fs-log");
  const status = s.body.querySelector(".fs-status");
  if (!extStore.installed.size) { status.innerHTML = `No sources yet. <a href="#/settings/extensions">Add extensions in Settings</a>.`; return; }
  const run = async () => {
    let copies, problems, searched;
    const events = (name, ev) => { if (ev.log) logEl.textContent += `${name}: ${ev.log}\n`; };
    if (free) {
      // A free-text search: every result, not only exact matches.
      copies = []; problems = []; searched = [];
      await Promise.all(ordered("source").filter((e) => isEnabled(e.id) && e.manifest.canSearch).map(async (e) => {
        try {
          const raw = await invoke(e.id, "search", [b.title, 0, "", "", ""], { log: (m) => events(e.manifest.name, { log: m }) });
          searched.push(e.manifest.name);
          for (const d of raw || []) { const { normalizeResult } = await import("./extensions.js"); const r = normalizeResult(d, e.manifest.name); if (r && preferred(r)) copies.push({ sourceID: e.id, sourceName: e.manifest.name, result: r }); }
        } catch (err) { problems.push(`${e.manifest.name}: ${err.message}`); }
      }));
    } else {
      const lang = readingLanguage();
      const t = await titleIn(b, lang);
      logEl.textContent += t && t !== b.title ? `${langName(lang)} edition: ${t}\n` : `No ${langName(lang)} title known; searching “${b.title}”\n`;
      status.innerHTML = `<span class="spinner"></span> Searching your sources for ${esc(t || b.title)} (${esc(langName(lang))})…`;
      ({ copies, problems, searched } = await findCopies(t || b.title, b.author, lang, events));
      if (!copies.length && t && t !== b.title) ({ copies, problems, searched } = await findCopies(b.title, b.author, lang, events));
    }
    status.textContent = copies.length ? `${copies.length} cop${copies.length === 1 ? "y" : "ies"} found in ${searched.join(", ")}` : `Nothing found${searched.length ? " in " + searched.join(", ") : ""}.${problems.length ? " " + problems.join(" · ") : ""}`;
    list.hidden = !copies.length;
    for (const c of copies) {
      const p = preferred(c.result);
      const row = h(`<div class="result">${coverHTML(c.result.cover, c.result.title, c.result.authors.join(", "))}
        <div><div class="serif">${esc(c.result.title)}</div><div class="small muted">${esc(c.result.authors.join(", "))}${c.result.year ? " · " + c.result.year : ""}</div>
        <div style="margin-top:4px"><span class="pill">${esc(p.format)}</span><span class="pill">${esc(c.sourceName)}</span>${langCode(c.result.language) ? `<span class="pill">${esc(langName(langCode(c.result.language)))}</span>` : ""}</div></div>
        <button class="btn secondary">Get</button></div>`);
      row.querySelector("button").onclick = () => {
        const extra = b.hcID ? { hardcoverBookID: b.hcID } : {};
        enqueuePicked(c.result, c.sourceID, extra); toast("Downloading"); s.close(); go("#/downloads");
      };
      list.append(row);
    }
  };
  run();
}

/** Edit Details, with your metadata extensions to fill it in. */
function editDetails(b) {
  const fields = [["title", "Title"], ["author", "Author"], ["series", "Series"], ["seriesIndex", "Number in series"], ["publisher", "Publisher"],
    ["publishedYear", "Year"], ["language", "Language"], ["isbn", "ISBN"], ["pages", "Pages"], ["coverURL", "Cover address"]];
  const s = sheet("Edit Details", `<div class="group">${fields.map(([k, l]) => `<label class="row"><span class="label">${l}</span><input type="text" data-k="${k}" value="${esc(b[k] ?? "")}"></label>`).join("")}
    <label class="row stack"><span class="label muted small">Description</span><textarea data-k="summary">${esc(b.summary || "")}</textarea></label></div>
    <div class="group-title">Look up details</div><div class="group md-list"></div>
    <div style="display:flex;justify-content:flex-end;gap:10px;margin-top:18px"><button class="btn secondary" data-close>Cancel</button><button class="btn" data-save>Save</button></div>`);
  const md = s.body.querySelector(".md-list");
  const sources = ordered("metadata").filter((e) => isEnabled(e.id));
  md.innerHTML = sources.length ? sources.map((e) => `<button class="row" data-md="${e.id}"><span class="label">${esc(e.manifest.name)}</span><span class="value">${esc(e.manifest.description)}</span></button>`).join("")
    : `<div class="row muted">No metadata sources yet. Add them in Settings › Extensions.</div>`;
  md.querySelectorAll("[data-md]").forEach((btn) => btn.onclick = async () => {
    btn.querySelector(".value").innerHTML = `<span class="spinner"></span>`;
    try {
      const input = { title: b.title, author: b.author, language: b.language, languageName: b.language, isbn: b.isbn, hardcoverBookID: b.hardcoverBookID, hardcoverEditionID: b.hardcoverEditionID, series: b.series, seriesIndex: b.seriesIndex };
      const records = (await invoke(btn.dataset.md, "metadata", [input])) || [];
      btn.querySelector(".value").textContent = records.length ? `${records.length} found` : "Nothing found";
      if (!records.length) return;
      const pick = sheet("Pick Details", `<div class="group">${records.map((r, i) => `<button class="result" data-i="${i}" style="border-left:0;border-right:0;border-bottom:0;background:none;width:100%;text-align:left">
        ${coverHTML(r.cover, r.title, r.authors)}<div><div class="serif">${esc(r.title)}</div><div class="small muted">${esc(r.authors || "")}${r.year ? " · " + r.year : ""}${r.publisher ? " · " + esc(r.publisher) : ""}</div>
        <div class="small muted">${esc((r.description || "").replace(/<[^>]+>/g, "").slice(0, 140))}</div></div><span class="pill">${esc(r.language || "")}</span></button>`).join("")}</div>`);
      pick.body.querySelectorAll("[data-i]").forEach((x) => x.onclick = () => {
        const r = records[Number(x.dataset.i)];
        const set = (k, v) => { if (v != null && v !== "") s.body.querySelector(`[data-k="${k}"]`).value = String(v).replace(/<[^>]+>/g, ""); };
        set("title", r.title); set("author", r.authors); set("publisher", r.publisher); set("publishedYear", r.year); set("language", r.language);
        set("isbn", r.isbn); set("pages", r.pages); set("series", r.series); set("seriesIndex", r.seriesIndex); set("coverURL", r.cover); set("summary", r.description);
        pick.close();
      });
    } catch (err) { btn.querySelector(".value").textContent = err.message; }
  });
  s.body.querySelector("[data-save]").onclick = async () => {
    const v = (k) => s.body.querySelector(`[data-k="${k}"]`).value.trim();
    await update(b.id, (x) => {
      x.title = v("title") || x.title; x.author = v("author"); x.series = v("series") || null; x.seriesIndex = parseFloat(v("seriesIndex")) || null;
      x.publisher = v("publisher") || null; x.publishedYear = parseInt(v("publishedYear"), 10) || null; x.language = v("language") || null;
      x.isbn = v("isbn") || null; x.pages = parseInt(v("pages"), 10) || x.pages; x.summary = v("summary") || null;
      x.coverURL = v("coverURL") || null; x.metaEditedAt = Date.now();
    });
    forgetCover(b.id);
    s.close();
    toast("Saved");
  };
}

// ---------- Downloads ----------

export async function downloads(page) {
  const draw = () => {
    const jobs = queue.jobs;
    const finished = jobs.some((j) => ["done", "failed", "cancelled"].includes(j.state));
    page.innerHTML = header("Downloads", finished ? `<button class="btn ghost" data-clear>Clear</button>` : "")
      + (jobs.length ? `<div class="group jobs"></div>` : `<div class="empty">${icon.downloads}<h3>Nothing downloading</h3><p>Pick a book in Discover and choose Get Book; Folio looks for it in your sources.</p><button class="btn" onclick="location.hash='#/discover'">${icon.discover} Discover</button></div>`)
      ;
    page.querySelector("[data-clear]")?.addEventListener("click", clearFinished);
    const list = page.querySelector(".jobs");
    for (const j of jobs) {
      const st = j.state === "done" ? "done" : j.state === "failed" ? "failed" : "";
      const el = h(`<div class="job">${coverHTML(j.cover, j.title, j.author)}
        <div><div class="serif">${esc(j.searchTitle || j.title)}</div><div class="small muted">${esc(j.author || "")}${j.language && !j.picked ? ` · <button class="link" data-lang>${esc(langName(j.language))}</button>` : ""}</div>
          <div class="st ${st}">${["searching", "downloading"].includes(j.state) ? '<span class="spinner" style="width:12px;height:12px"></span> ' : ""}${esc(j.status || j.state)}</div>
          ${j.state === "downloading" && j.progress ? `<div class="progress-line"><i style="width:${Math.round(j.progress * 100)}%"></i></div>` : ""}</div>
        <div class="acts"></div>
        ${j.log?.length ? `<details><summary>Activity</summary><pre>${esc(j.log.join("\n"))}</pre></details>` : ""}</div>`);
      const acts = el.querySelector(".acts");
      el.querySelector("[data-lang]")?.addEventListener("click", (ev) => {
        const choices = [...new Set([j.language, readingLanguage(), ...COMMON])];
        menu(ev.currentTarget, choices.map((c) => ({ label: (c === j.language ? "✓ " : "") + langName(c), run: () => retry(j.id, c) })));
      });
      const add = (label, fn, cls = "btn secondary") => { const b = h(`<button class="${cls}">${label}</button>`); b.onclick = fn; acts.append(b); };
      if (j.state === "done" && j.bookID && book(j.bookID)) add("Read", () => openReader(j.bookID), "btn");
      else if (j.state === "failed" || j.state === "cancelled") { add("Retry", () => retry(j.id)); add("✕", () => dismiss(j.id), "btn ghost"); }
      else if (j.state !== "done") add("Cancel", () => cancel(j.id), "btn ghost");
      else add("✕", () => dismiss(j.id), "btn ghost");
      list.append(el);
    }
  };
  draw();
  live(page, ["downloads", "extensions", "library"], draw);
}

// ---------- Settings ----------

export async function settings(page, [section]) {
  if (section === "sync") return syncSettings(page);
  if (section === "extensions") return extensionSettings(page);
  const draw = () => {
    const ap = prefs.get("appearance", "system");
    page.innerHTML = header("Settings") + `
      <div class="group">
        <a class="row" href="#/settings/sync">${icon.sync}<span class="label">Folio Sync</span><span class="value">${sync.enabled ? "On" : "Off"}</span><svg class="chev" viewBox="0 0 24 24" fill="none" stroke-width="2"><path d="m9 18 6-6-6-6"/></svg></a>
        <a class="row" href="#/settings/extensions">${icon.puzzle}<span class="label">Extensions</span><span class="value">${extStore.installed.size}</span><svg class="chev" viewBox="0 0 24 24" fill="none" stroke-width="2"><path d="m9 18 6-6-6-6"/></svg></a>
      </div>
      <div class="group-title">Appearance</div>
      <div class="group"><label class="row"><span class="label">App theme</span><select data-ap>${["system", "light", "dark"].map((a) => `<option value="${a}" ${ap === a ? "selected" : ""}>${a === "system" ? "Automatic" : a[0].toUpperCase() + a.slice(1)}</option>`).join("")}</select></label>
        <label class="row"><span class="label">Nook shelves</span><select data-shelves>${[1, 2, 3, 4, 5, 6, 7, 8].map((n) => `<option ${prefs.get("nook.maxShelves", 2) === n ? "selected" : ""}>${n}</option>`).join("")}</select></label>
        <label class="row"><span class="label">Daily goal (min)</span><input type="number" min="1" max="600" data-goal value="${prefs.get("goals.dailyMinutes", 20)}"></label></div>
      ${Object.keys(nookHidden()).length ? `<div class="group-title">Hidden from the nook</div><div class="group">${Object.entries(nookHidden()).map(([k, t]) => `<div class="row"><span class="label">${esc(t)}</span><button class="btn ghost" data-unhide="${esc(k)}">Show</button></div>`).join("")}</div>` : ""}
      <div class="group-title">Reading</div>
      <div class="group"><label class="row"><span class="label">Book language</span><select data-lang>
        <option value="" ${langCode(prefs.get("bookLanguage", "")) ? "" : "selected"}>Automatic (${esc(langName(browserLanguage()))})</option>
        ${[...new Set([langCode(prefs.get("bookLanguage", "")), ...COMMON].filter(Boolean))].map((c) => `<option value="${c}" ${langCode(prefs.get("bookLanguage", "")) === c ? "selected" : ""}>${esc(langName(c))}</option>`).join("")}
      </select></label></div>
      <p class="group-foot">Downloads look for the edition in this language, under the title it has there. The reader's own look is in the reader (Aa).</p>
      <div class="group-title">Hardcover</div>
      <div class="group"><label class="row"><span class="label">API token</span><input type="password" data-hc placeholder="From hardcover.app/account/api" value="${esc(prefs.get("hardcover.token", ""))}"></label>
        ${hasToken() ? `<button class="row" data-hc-refresh><span class="label">${hc.user ? "Signed in as " + esc(hc.user.username || hc.user.name) : "Account"}</span><span class="value">${hc.loading ? '<span class="spinner"></span>' : hc.lastError ? esc(hc.lastError) : `${hc.shelves.length} books · ${timeAgo(hc.lastLoad)}`}</span></button>
        <button class="row" data-hc-out><span class="label" style="color:var(--danger)">Sign Out of Hardcover</span></button>` : ""}</div>
      <p class="group-foot">Your shelves and ratings load into Library › My Shelves, and statuses you set here go back to Hardcover. The token stays in this browser.</p>
      <div class="group-title">Network</div>
      <div class="group"><label class="row stack"><span class="label">CORS proxies, one per line</span><textarea data-proxies rows="4">${esc(proxyList().join("\n"))}</textarea></label>
        <button class="row" data-reset-proxies><span class="label" style="color:var(--olive)">Use the default proxies</span></button></div>
      <p class="group-foot">Book sites don't let web pages read them directly, so their pages and files go through these free public proxies, tried in order. {u} is the encoded address, {raw} the plain one.</p>
      <div class="group-title">Storage</div>
      <div class="group"><div class="row"><span class="label">Books in this browser</span><span class="value" data-usage>…</span></div>
        <button class="row" data-export><span class="label" style="color:var(--olive)">Export library list (JSON)</span></button>
        <button class="row" data-wipe><span class="label" style="color:var(--danger)">Erase everything in this browser</span></button></div>
      <p class="group-foot">Folio Web ${esc(VERSION)} · <a href="https://github.com/Alehaaaa/Folio" target="_blank" rel="noopener">Source</a></p>`;
    page.querySelector("[data-ap]").onchange = (e) => prefs.set("appearance", e.target.value);
    page.querySelector("[data-shelves]").onchange = (e) => prefs.set("nook.maxShelves", Number(e.target.value));
    page.querySelector("[data-goal]").onchange = (e) => prefs.set("goals.dailyMinutes", Number(e.target.value) || 20);
    page.querySelector("[data-lang]").onchange = (e) => {
      prefs.set("bookLanguage", e.target.value);
      let p = {}; try { p = JSON.parse(values.get("preferences") || "{}"); } catch {}
      p.bookLanguage = e.target.value || null;
      values.set("preferences", JSON.stringify(Object.fromEntries(Object.keys({ bookLanguage: 1, booksPerYear: 1, dailyMinutes: 1, libraryHideRead: 1, libraryReversed: 1, librarySort: 1, ...p }).sort().map((k) => [k, p[k] ?? defaultsPref[k]]))));
    };
    page.querySelector("[data-hc]").onchange = (e) => { prefs.set("hardcover.token", e.target.value.replace(/^Bearer\s+/i, "").trim()); setTimeout(draw, 50); };
    page.querySelector("[data-hc-refresh]")?.addEventListener("click", () => loadShelves({ force: true }));
    page.querySelector("[data-hc-out]")?.addEventListener("click", () => { prefs.set("hardcover.token", ""); signOut(); draw(); });
    page.querySelector("[data-proxies]").onchange = (e) => prefs.set("net.proxies", e.target.value.split("\n").map((x) => x.trim()).filter(Boolean));
    page.querySelector("[data-reset-proxies]").onclick = () => { prefs.set("net.proxies", DEFAULT_PROXIES); draw(); toast("Default proxies restored"); };
    page.querySelectorAll("[data-unhide]").forEach((b) => b.onclick = () => { showInNook(b.dataset.unhide); draw(); });
    page.querySelector("[data-export]").onclick = () => {
      const data = JSON.stringify(library.books.map(({ id, title, author, status, progress, isbn, series, seriesIndex, finishedAt, addedAt }) => ({ id, title, author, status, progress, isbn, series, seriesIndex, finishedAt, addedAt })), null, 2);
      const a = h(`<a download="folio-library.json"></a>`); a.href = URL.createObjectURL(new Blob([data], { type: "application/json" })); a.click();
    };
    page.querySelector("[data-wipe]").onclick = async () => {
      if (!(await confirmSheet("Erase everything?", "Books, files, settings and the sync code are removed from this browser. Your other devices keep theirs.", "Erase", true))) return;
      for (const s of ["books", "files", "covers", "kv"]) await db.clear(s);
      Object.keys(localStorage).filter((k) => k.startsWith("folio.")).forEach((k) => localStorage.removeItem(k));
      location.reload();
    };
    navigator.storage?.estimate?.().then((e) => { const u = page.querySelector("[data-usage]"); if (u) u.textContent = `${library.books.filter((b) => !b.cloudOnly).length} · ${bytes(e.usage)}`; });
  };
  draw();
  live(page, ["hardcover"], () => { if (!page.contains(document.activeElement)) draw(); });
}
const defaultsPref = { bookLanguage: null, booksPerYear: 12, dailyMinutes: 20, libraryHideRead: false, libraryReversed: false, librarySort: "added" };
const VERSION = "1.0";

function syncSettings(page) {
  const draw = () => {
    const code = sync.code, backend = sync.backend, onDAV = backend === "webdav", onPC = backend === "pcloud", davHost = (() => { try { return new URL(sync.dav.address).host; } catch { return "Not set"; } })();
    page.innerHTML = `<button class="back" onclick="location.hash='#/settings'">${icon.back} Settings</button>` + header("Folio Sync") + `
      <div class="group"><div class="row"><span class="label">Sync this browser</span>${toggleHTML(sync.enabled, "data-on")}</div></div>
      <p class="group-foot">Your library, reading progress, statuses, the nook, the reader's look and your extensions stay in step with Folio on your iPhone and Mac. Book files come over when you open them.</p>
      <div class="group-title">Sync through</div>
      <div class="segmented" style="margin:0 0 10px"><button data-b="folio" class="${backend === "folio" ? "active" : ""}">Folio</button><button data-b="webdav" class="${onDAV ? "active" : ""}">WebDAV</button><button data-b="pcloud" class="${onPC ? "active" : ""}">pCloud</button></div>
      ${onPC ? `<div class="group">
        <button class="row" data-pc><span class="label">Account</span><span class="value">${esc(sync.pcloud?.email || "Not signed in")}</span><svg class="chev" viewBox="0 0 24 24" fill="none" stroke-width="2"><path d="m9 18 6-6-6-6"/></svg></button>
        ${sync.pcloud ? `<button class="row" data-pcout><span class="label" style="color:var(--red, #b3261e)">Sign Out of pCloud</span></button>` : ""}
      </div>
      <p class="group-foot">The same Folio folder your iPhone and Mac use through pCloud's WebDAV: library.json, and every book in Folio/Books. This page talks to pCloud's own API directly; your password goes only to pCloud and isn't kept, just the sign-in pCloud gives back.</p>`
      : onDAV ? `<div class="group">
        <button class="row" data-dav><span class="label">Server</span><span class="value">${esc(davHost)}</span><svg class="chev" viewBox="0 0 24 24" fill="none" stroke-width="2"><path d="m9 18 6-6-6-6"/></svg></button>
      </div>
      <p class="group-foot">Devices meet in a Folio folder on your server: library.json, and every book's file in Folio/Books, so any device can take it at any time. EPUBs you drop into that folder join your library. Use the same server on every device.</p>`
      : `<div class="group">
        <button class="row" data-copy><span class="label serif" style="font-size:20px;letter-spacing:1px">${esc(displayCode(code))}</span><span class="value">Copy</span></button>
        <button class="row" data-pair><span class="label" style="color:var(--olive)">Pair with Another Device…</span></button>
      </div>
      <p class="group-foot">In Folio on your iPhone: Settings › Sync › Your Devices. Use the same code on every device. Anyone with the code can read your library, so keep it to yourself.</p>`}
      ${sync.enabled ? `<div class="group-title">Status</div><div class="group">
        <button class="row" data-now><span class="label">${sync.syncing ? '<span class="spinner"></span> Syncing…' : sync.lastError ? "Couldn't sync" : "Last synced"}</span><span class="value">${sync.lastError ? esc(sync.lastError) : timeAgo(sync.lastSync)}</span></button>
        ${sync.peers.map((p) => `<div class="row"><span class="label">${esc(p.name)} <span class="muted small">${esc(p.platform)}</span></span><span class="value">${timeAgo(p.savedAt)}</span></div>`).join("")}
        ${sync.remote.size ? `<a class="row" href="#/library"><span class="label">On your other devices only</span><span class="value">${sync.remote.size} books</span></a>` : ""}
      </div>` : ""}`;
    page.querySelector("[data-on]").onchange = (e) => {
      if (e.target.checked && onDAV && !sync.dav.address) { e.target.checked = false; return davSheet(); }
      if (e.target.checked && onPC && !sync.pcloud) { e.target.checked = false; return pcloudSheet(); }
      sync.enabled = e.target.checked; draw();
    };
    page.querySelectorAll("[data-b]").forEach((b) => b.onclick = () => {
      if (b.dataset.b === "folio") { useFolioStore(); draw(); } else if (b.dataset.b === "pcloud") pcloudSheet(); else davSheet();
    });
    page.querySelector("[data-dav]")?.addEventListener("click", davSheet);
    page.querySelector("[data-pc]")?.addEventListener("click", pcloudSheet);
    page.querySelector("[data-pcout]")?.addEventListener("click", () => { signOutPCloud(); draw(); toast("Signed out of pCloud"); });
    page.querySelector("[data-copy]")?.addEventListener("click", () => { navigator.clipboard?.writeText(code); toast("Sync code copied"); });
    page.querySelector("[data-now]")?.addEventListener("click", () => syncNow());
    page.querySelector("[data-pair]")?.addEventListener("click", () => {
      const s = sheet("Pair with Another Device", `<p class="muted">Type the sync code shown on your other device.</p>
        <div class="group"><label class="row"><input type="text" style="text-align:left;color:var(--ink);font-size:18px;letter-spacing:1px" placeholder="XXXX-XXXX-XXXX-XXXX" autocapitalize="characters" autocomplete="off"></label></div>
        <div style="display:flex;justify-content:flex-end;margin-top:16px"><button class="btn">Use This Code</button></div>`);
      s.body.querySelector("button.btn").onclick = () => {
        const c = normalizedCode(s.body.querySelector("input").value);
        if (!c) return toast("That doesn't look like a sync code.");
        sync.code = c; sync.enabled = true; s.close(); draw(); toast("Paired. Syncing…");
      };
    });
  };
  const pcloudSheet = () => {
    const c = sync.pcloud || {};
    const s = sheet("pCloud", `<div class="group">
        <label class="row"><span class="label">Email</span><input name="email" type="text" inputmode="email" value="${esc(c.email || "")}" autocomplete="username" autocapitalize="off" spellcheck="false"></label>
        <label class="row"><span class="label">Password</span><input name="password" type="password" autocomplete="current-password"></label>
        <label class="row" data-coderow hidden><span class="label">Code</span><input name="code" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="From pCloud"></label>
        <label class="row"><span class="label">Folder</span><input name="folder" type="text" value="${esc(c.folder || "")}" placeholder="Top of your pCloud" autocapitalize="off" spellcheck="false"></label>
      </div>
      <p class="group-foot">Leave Folder empty if your WebDAV address in the app is just ewebdav.pcloud.com (or webdav.pcloud.com). If it ends in a folder, type that folder here, so both use the same Folio folder.</p>
      <p class="small" data-err style="color:var(--red, #b3261e)"></p>
      <div style="display:flex;justify-content:flex-end;margin-top:12px"><button class="btn" data-go>Sign In</button></div>`);
    const go = s.body.querySelector("[data-go]");
    go.onclick = async () => {
      const v = (n) => s.body.querySelector(`[name=${n}]`).value;
      if (!v("email").trim() || !v("password")) return (s.body.querySelector("[data-err]").textContent = "Type your pCloud email and password.");
      go.disabled = true; go.textContent = "Signing In…";
      try { await usePCloud(v("email"), v("password"), v("folder"), v("code")); s.close(); draw(); toast("Syncing through pCloud"); }
      catch (e) {
        if (e.needsCode) { const row = s.body.querySelector("[data-coderow]"); row.hidden = false; row.querySelector("input").focus(); }
        s.body.querySelector("[data-err]").textContent = String(e.message || e); go.disabled = false; go.textContent = "Sign In";
      }
    };
  };
  const davSheet = () => {
    const c = sync.dav;
    const field = (name, label, value, type = "text", ph = "") => `<label class="row"><span class="label">${label}</span><input name="${name}" type="${type}" value="${esc(value || "")}" placeholder="${esc(ph)}" autocomplete="off" autocapitalize="off" spellcheck="false"></label>`;
    const s = sheet("WebDAV Server", `<div class="group">
        ${field("address", "Address", c.address, "url", "https://dav.example.com/remote.php/dav/files/you/")}
        ${field("user", "User", c.user)}
        ${field("password", "Password", "", "password", c.password ? "Saved password" : "Password")}
      </div>
      <p class="group-foot">Nextcloud, ownCloud, a NAS… Folio makes a Folio folder there. The password stays in this browser. A browser can only reach a server that allows this site (CORS), so some services work in the app but not here.</p>
      <p class="small" data-err style="color:var(--red, #b3261e)"></p>
      <div style="display:flex;justify-content:flex-end;margin-top:12px"><button class="btn" data-go>Connect</button></div>`);
    const go = s.body.querySelector("[data-go]");
    go.onclick = async () => {
      const v = (n) => s.body.querySelector(`[name=${n}]`).value.trim();
      go.disabled = true; go.textContent = "Connecting…";
      try {
        await useWebDAV(v("address"), v("user"), s.body.querySelector("[name=password]").value || c.password);
        s.close(); draw(); toast("Syncing through WebDAV");
      } catch (e) {
        s.body.querySelector("[data-err]").textContent = String(e.message || e);
        go.disabled = false; go.textContent = "Connect";
      }
    };
  };
  draw();
  live(page, ["sync"], () => { if (!page.contains(document.activeElement) || document.activeElement.tagName !== "INPUT") draw(); });
}

function extensionSettings(page) {
  const draw = () => {
    const section = (kind, title, foot) => {
      const list = ordered(kind);
      return `<div class="group-title">${title}</div><div class="group">${list.map((e, i) => `
        <div class="row"><span class="label"><span class="serif" style="font-size:17px">${esc(e.manifest.name)}</span> <span class="muted small">${esc(e.manifest.version)}${e.builtIn ? "" : " · added by you"}</span>
          <div class="small muted">${esc(e.manifest.description)}</div></span>
          <button class="icon-btn" data-up="${e.id}" data-kind="${kind}" ${i === 0 ? "disabled" : ""} aria-label="Move up">${icon.up}</button>
          <button class="icon-btn" data-down="${e.id}" data-kind="${kind}" ${i === list.length - 1 ? "disabled" : ""} aria-label="Move down">${icon.down}</button>
          ${e.manifest.settings.length || !e.builtIn ? `<button class="icon-btn" data-cfg="${e.id}" aria-label="Settings">${icon.more}</button>` : ""}
          ${toggleHTML(isEnabled(e.id), `data-on="${e.id}"`)}</div>`).join("") || `<div class="row muted">None yet.</div>`}</div><p class="group-foot">${foot}</p>`;
    };
    page.innerHTML = `<button class="back" onclick="location.hash='#/settings'">${icon.back} Settings</button>` + header("Extensions")
      + section("source", "Download sources", "Folio asks them in this order when you Get a book. These are the same extensions the iPhone and Mac apps run.")
      + section("metadata", "Metadata", "Used by Edit Details to fill in a book's details and cover.")
      + `<div class="group-title">More</div><div class="group">
        <button class="row" data-update><span class="label" style="color:var(--olive)">Check for Updates</span><span class="value">${timeAgo(prefs.get("ext.lastCheck", 0))}</span></button>
        <button class="row" data-install><span class="label" style="color:var(--olive)">Add from Web Address…</span></button></div>`;
    page.querySelectorAll("[data-on]").forEach((x) => x.onchange = () => setEnabled(x.dataset.on, x.checked));
    page.querySelectorAll("[data-up]").forEach((x) => x.onclick = () => move(x.dataset.up, -1, x.dataset.kind));
    page.querySelectorAll("[data-down]").forEach((x) => x.onclick = () => move(x.dataset.down, 1, x.dataset.kind));
    page.querySelectorAll("[data-cfg]").forEach((x) => x.onclick = () => configSheet(x.dataset.cfg));
    page.querySelector("[data-update]").onclick = async (e) => {
      e.currentTarget.querySelector(".value").innerHTML = `<span class="spinner"></span>`;
      try { const n = await checkForUpdates(); toast(n ? `Updated ${n} extension${n === 1 ? "" : "s"}` : "Everything's up to date"); } catch (err) { toast(err.message); }
      draw();
    };
    page.querySelector("[data-install]").onclick = () => {
      const s = sheet("Add Extension", `<p class="muted">The address of a Folio extension (.js).</p><div class="group"><label class="row"><input type="url" style="text-align:left;color:var(--ink)" placeholder="https://…/source.js"></label></div>
        <div style="display:flex;justify-content:flex-end;margin-top:16px"><button class="btn">Add</button></div>`);
      s.body.querySelector("button.btn").onclick = async () => {
        try { const m = await installFromURL(s.body.querySelector("input").value.trim()); toast(`Added ${m.name}`); s.close(); } catch (err) { toast(err.message); }
      };
    };
  };
  draw();
  live(page, ["extensions"], draw);
}

function configSheet(id) {
  const e = extStore.installed.get(id);
  const cfg = configFor(id);
  const s = sheet(e.manifest.name, `${e.manifest.settings.length ? `<div class="group">${e.manifest.settings.map((st) => `<label class="row ${st.kind === "list" ? "stack" : ""}"><span class="label">${esc(st.label)}</span>
    ${st.kind === "list" ? `<textarea data-k="${esc(st.key)}" placeholder="${esc(st.placeholder)}">${esc(cfg[st.key] || "")}</textarea>` : `<input type="${st.kind === "password" ? "password" : "text"}" data-k="${esc(st.key)}" placeholder="${esc(st.placeholder)}" value="${esc(cfg[st.key] || "")}">`}</label>`).join("")}</div>` : ""}
    <p class="group-foot">Servers: ${esc((e.manifest.allowedHosts || []).join(", ") || "set above")}</p>
    <div style="display:flex;justify-content:space-between;margin-top:16px">${e.builtIn ? "<span></span>" : `<button class="btn danger" data-rm>Remove</button>`}<button class="btn" data-save>Save</button></div>`);
  s.body.querySelector("[data-save]").onclick = () => {
    const next = {};
    s.body.querySelectorAll("[data-k]").forEach((x) => { if (x.value.trim()) next[x.dataset.k] = x.value.trim(); });
    setConfig(id, next); s.close(); toast("Saved");
  };
  s.body.querySelector("[data-rm]")?.addEventListener("click", async () => { await removeExtension(id); s.close(); });
}
