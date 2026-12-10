// Home's nook: a wooden bookcase whose spines keep their places, as on iOS
// (app/iOS/Sources/Home/Nook.swift, Spine.swift, Bookshelf.swift). Unread
// library books stand on it; width follows pages, height and binding vary
// by book, colors come from the cover. Drag a spine to move it.

import { esc } from "./ui.js";
import { prefs } from "./db.js";
import { library, matchKey, coverURL } from "./library.js";
import { values } from "./sync.js";

// FNV-1a, 64-bit, as FolioSpineMetrics.hash.
function hash(text) {
  let h = 1469598103934665603n;
  for (const b of new TextEncoder().encode(text)) h = ((h ^ BigInt(b)) * 1099511628211n) & 0xFFFFFFFFFFFFFFFFn;
  return h;
}
const mod = (text, n) => Number(hash(text) % BigInt(n));

const seriesKey = (b) => (b.series ? "s:" + b.series.toLowerCase() : null);
const styleKey = (b) => seriesKey(b) || nookKey(b);

export function width(b) {
  if (!b.pages) return 14 + mod(nookKey(b), 40);
  return Math.min(154, Math.max(8, 4 + b.pages * 0.075));
}
export function heightFactor(b) {
  let f = 0.75 + mod(styleKey(b) + "h", 17) / 100;
  if (!seriesKey(b) && b.pages) { if (b.pages > 600) f += 0.05; else if (b.pages < 180) f -= 0.04; }
  return Math.min(0.98, Math.max(0.68, f));
}
export function binding(b) {
  const hv = hash(styleKey(b) + "b");
  if (!seriesKey(b) && b.pages) {
    if (b.pages >= 550) return hv % 3n === 0n ? "cloth" : "leather";
    if (b.pages < 220) return hv % 2n === 0n ? "paperback" : "jacket";
  }
  return ["cloth", "paperback", "jacket", "leather", "cloth"][Number(hv % 5n)];
}

/** The key a book has in the shared nook order: hc-<id>, else key-<match>. */
export function nookKey(b) {
  if (b.hardcoverBookID) return "hc-" + b.hardcoverBookID;
  const m = matchKey(b.author, b.title);
  return m ? "key-" + m : "book-" + b.id;
}

// ---------- Order (synced as "nook": {hidden, order, pinned}) ----------

function nookValue() {
  try { return JSON.parse(values.get("nook") || "{}"); } catch { return {}; }
}
export function nookOrder() { return nookValue().order || []; }
export function nookHidden() { return nookValue().hidden || {}; }
function saveNook(order, hidden) {
  const v = nookValue();
  const out = { hidden: hidden ?? v.hidden ?? {}, order, pinned: v.pinned || [] };
  values.set("nook", JSON.stringify({ hidden: out.hidden, order: out.order, pinned: out.pinned }));
}

export function hideFromNook(b) {
  const hidden = { ...nookHidden(), [nookKey(b)]: b.title };
  saveNook(nookOrder(), hidden);
}
export function showInNook(key) {
  const hidden = { ...nookHidden() };
  delete hidden[key];
  saveNook(nookOrder(), hidden);
}

/** The nook's books in their places: known order first, new books at the end. */
export function nookBooks() {
  const hidden = nookHidden();
  const books = library.books.filter((b) => !b.cloudOnly && b.status !== "finished" && !hidden[nookKey(b)]);
  const order = nookOrder();
  const pos = new Map(order.map((k, i) => [k, i]));
  return books.sort((a, b) => (pos.get(nookKey(a)) ?? 1e9 + a.addedAt) - (pos.get(nookKey(b)) ?? 1e9 + b.addedAt));
}

// ---------- Colors from covers ----------

const palettes = new Map(prefs.get("nook.palettes", []));
function savePalettes() { prefs.set("nook.palettes", [...palettes].slice(-400)); }

async function palette(b) {
  if (palettes.has(b.id)) return palettes.get(b.id);
  const url = await coverURL(b);
  if (!url) return null;
  try {
    const img = new Image();
    img.crossOrigin = "anonymous";
    img.src = url;
    await img.decode();
    const c = document.createElement("canvas");
    c.width = 24; c.height = 36;
    const ctx = c.getContext("2d", { willReadFrequently: true });
    ctx.drawImage(img, 0, 0, 24, 36);
    const d = ctx.getImageData(0, 0, 6, 36).data; // the cover's left edge wraps onto the spine
    let r = 0, g = 0, bl = 0, n = 0;
    for (let i = 0; i < d.length; i += 4) { r += d[i]; g += d[i + 1]; bl += d[i + 2]; n++; }
    r = Math.round(r / n); g = Math.round(g / n); bl = Math.round(bl / n);
    const lum = (0.299 * r + 0.587 * g + 0.114 * bl) / 255;
    const p = { base: `rgb(${r},${g},${bl})`, light: lum < 0.58 };
    palettes.set(b.id, p);
    savePalettes();
    return p;
  } catch { return null; }
}

const CLOTH = ["#40563F", "#8A7A66", "#4C6676", "#8C5F5D", "#A97B47", "#5F7558", "#6E8091", "#34483A"];

function spineHTML(b, shelfHeight, art) {
  const w = width(b), hgt = Math.round(shelfHeight * heightFactor(b));
  const bind = binding(b);
  const p = palettes.get(b.id);
  const base = p?.base || CLOTH[mod(styleKey(b), CLOTH.length)];
  const ink = p ? (p.light ? "#F6EFDF" : "#1E1A14") : (bind === "leather" ? "#DCC07A" : "#F3EBD8");
  const reading = b.status === "reading" || (b.progress > 0 && b.progress < 1);
  const head = bind === "cloth" ? `<div class="rule"></div><div class="rule"></div>` : bind === "paperback" ? `<div class="band" style="background:color-mix(in srgb, ${ink} 25%, transparent)"></div>` : bind === "jacket" ? `<div class="rule" style="margin-top:8px"></div>` : `<div class="rule"></div><div class="rule"></div><div class="rule"></div>`;
  const foot = reading && b.progress > 0 ? `${Math.round(b.progress * 100)}%` : bind === "leather" ? `<div class="rule"></div><div class="rule"></div>` : "";
  return `<div class="spine ${bind}" data-id="${b.id}" title="${esc(b.title)}${b.author ? " · " + esc(b.author) : ""}"
    style="width:${w}px;height:${hgt}px;background:${base};color:${ink}">
    ${art && p ? `<div class="art" style="background-image:url('${esc(art)}')"></div><div class="tone" style="background:${base};opacity:.4"></div>` : bind === "leather" ? '<div class="tone" style="background:#000;opacity:.28"></div>' : ""}
    ${reading ? `<div class="ribbon" style="right:${Math.max(4, w * 0.16)}px"></div>` : ""}
    <div class="head">${head}</div>
    <div class="title">${w >= 16 ? esc(b.title) : ""}</div>
    <div class="foot">${foot}</div>
  </div>`;
}

/** Renders the bookcase into `host`. onOpen(book) when a spine is tapped. */
export async function renderNook(host, { onOpen, maxShelves = prefs.get("nook.maxShelves", 2) } = {}) {
  const books = nookBooks();
  const shelfHeight = innerWidth < 600 ? 170 : 200;
  const shelfWidth = Math.max(200, host.clientWidth - 28 - 24);
  // Fill shelves left to right, as many as fit.
  const shelves = [[]];
  let used = 0;
  for (const b of books) {
    const w = width(b) + 1.5;
    if (used + w > shelfWidth && shelves[shelves.length - 1].length) {
      if (shelves.length >= maxShelves) break;
      shelves.push([]); used = 0;
    }
    shelves[shelves.length - 1].push(b); used += w;
  }
  const shown = shelves.flat().length;
  const arts = new Map();
  await Promise.all(books.slice(0, shown).map(async (b) => { arts.set(b.id, await coverURL(b)); }));
  host.innerHTML = `<div class="bookcase">${shelves.map((row, i) => `
      <div class="shelf" data-shelf="${i}" style="min-height:${shelfHeight + 18}px">${row.length ? row.map((b) => spineHTML(b, shelfHeight, arts.get(b.id))).join("") + (i === shelves.length - 1 ? '<div class="bookend"></div>' : "")
        : `<div class="nook-empty">Your unread books stand here.<br><span class="small">Add EPUBs in Library, or find one in Discover.</span></div>`}</div>
      <div class="plank ${i === shelves.length - 1 ? "last" : ""}"></div>`).join("")}</div>
    ${books.length > shown ? `<div class="nook-foot"><span class="muted small">${books.length - shown} more in your library</span></div>` : ""}`;

  // Colors arrive after the first paint; redraw once they're in.
  const missing = books.slice(0, shown).filter((b) => !palettes.has(b.id) && arts.get(b.id));
  if (missing.length) Promise.all(missing.map(palette)).then((got) => { if (got.some(Boolean) && host.isConnected) renderNook(host, { onOpen, maxShelves }); });

  // Tap to open, drag to move.
  host.querySelectorAll(".spine").forEach((s) => {
    s.addEventListener("pointerdown", (e) => startDrag(e, s, host, () => onOpen?.(library.books.find((x) => x.id === s.dataset.id)), () => renderNook(host, { onOpen, maxShelves })));
  });
}

function startDrag(e, spine, host, onTap, redraw) {
  if (e.button !== 0) return;
  const startX = e.clientX, startY = e.clientY;
  let ghost = null, moved = false;
  const id = spine.dataset.id;
  const move = (ev) => {
    if (!moved && Math.hypot(ev.clientX - startX, ev.clientY - startY) < 6) return;
    if (!moved) {
      moved = true;
      ghost = spine.cloneNode(true);
      ghost.classList.add("spine-ghost");
      const r = spine.getBoundingClientRect();
      ghost.style.width = r.width + "px"; ghost.style.height = r.height + "px";
      document.body.append(ghost);
      spine.classList.add("dragging");
    }
    const r = spine.getBoundingClientRect();
    ghost.style.left = ev.clientX - r.width / 2 + "px";
    ghost.style.top = ev.clientY - r.height / 2 + "px";
    // Make room where it would land.
    const target = landing(ev, host, id);
    host.querySelectorAll(".spine").forEach((x) => { x.style.marginLeft = ""; });
    if (target?.before) target.before.style.marginLeft = "18px";
  };
  const up = (ev) => {
    document.removeEventListener("pointermove", move);
    document.removeEventListener("pointerup", up);
    if (!moved) { onTap(); return; }
    ghost?.remove();
    spine.classList.remove("dragging");
    const target = landing(ev, host, id);
    if (target) {
      const ids = nookBooks().map((b) => b.id).filter((x) => x !== id);
      const at = target.before ? ids.indexOf(target.before.dataset.id) : (target.afterLast ? ids.indexOf(target.afterLast) + 1 : ids.length);
      ids.splice(at < 0 ? ids.length : at, 0, id);
      const byID = new Map(library.books.map((b) => [b.id, b]));
      const keys = ids.map((x) => nookKey(byID.get(x)));
      // Books only other devices have keep their places after these.
      const rest = nookOrder().filter((k) => !keys.includes(k));
      saveNook([...keys, ...rest]);
    }
    redraw();
  };
  document.addEventListener("pointermove", move);
  document.addEventListener("pointerup", up);
}

function landing(ev, host, id) {
  const shelf = document.elementsFromPoint(ev.clientX, ev.clientY).find((x) => x.classList?.contains("shelf"));
  if (!shelf || !host.contains(shelf)) return null;
  const spines = [...shelf.querySelectorAll(".spine")].filter((s) => s.dataset.id !== id);
  const before = spines.find((s) => { const r = s.getBoundingClientRect(); return ev.clientX < r.left + r.width / 2; });
  return { before, afterLast: before ? null : spines[spines.length - 1]?.dataset.id };
}
