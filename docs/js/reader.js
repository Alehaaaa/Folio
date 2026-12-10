// The reader: epub.js with Folio's reader look (ReaderPrefs.swift): the six
// themes in light and dark, the fonts, size, spacing, justification, pages or
// scrolling. Its colors are the reader's own, never the app's.

import { joinSplits } from "./joinsplits.js";
import { h, esc, icon, toast } from "./ui.js";
import { prefs, emit } from "./db.js";
import { book, fileFor, update } from "./library.js";
import { values, openBooks, requestSync } from "./sync.js";
import { addReading } from "./states.js";

export const THEMES = {
  original: { light: ["#FFFFFF", "#1C1C1E", "#0A64D6"], dark: ["#121212", "#E3E3E5", "#5AA2FF"], name: "Original", font: "original" },
  quiet: { light: ["#E9EAEE", "#31333A", "#355FA8"], dark: ["#4A4A4E", "#D4D4D6", "#A9C7FF"], name: "Quiet", font: "original" },
  paper: { light: ["#EEEBE4", "#2A2926", "#7A5C2E"], dark: ["#2C2B29", "#D9D5CC", "#D7B47C"], name: "Paper", font: "charter" },
  bold: { light: ["#FFFFFF", "#000000", "#0050C8"], dark: ["#000000", "#FFFFFF", "#6FB0FF"], name: "Bold", font: "sanFrancisco" },
  calm: { light: ["#F4E8D3", "#4A3B2A", "#8A5A20"], dark: ["#3A3127", "#E8D9C0", "#E0B070"], name: "Calm", font: "iowan" },
  focus: { light: ["#FFFAE9", "#2D2A1F", "#8C6D12"], dark: ["#27251C", "#EDE5C8", "#E5C55A"], name: "Focus", font: "newYork" },
};
export const FONTS = {
  original: ["Original", null], athelas: ["Athelas", "Athelas, serif"], charter: ["Charter", "Charter, 'Bitstream Charter', serif"],
  georgia: ["Georgia", "Georgia, serif"], iowan: ["Iowan", "'Iowan Old Style', 'Palatino Linotype', serif"], palatino: ["Palatino", "Palatino, 'Palatino Linotype', serif"],
  newYork: ["New York", "ui-serif, 'New York', Georgia, serif"], sanFrancisco: ["San Francisco", "-apple-system, system-ui, sans-serif"],
  seravek: ["Seravek", "Seravek, 'Gill Sans', sans-serif"], times: ["Times New Roman", "'Times New Roman', serif"],
};
const SIZES = [12, 14, 15, 16, 17, 18, 20, 22, 24, 26, 28, 32, 36, 42, 48];

const DEFAULT = {
  theme: "original", font: "original", fontSizeIndex: 6, boldText: false,
  customLineSpacing: false, lineSpacing: 1.5, customCharacterSpacing: false, characterSpacing: 0.03,
  customWordSpacing: false, wordSpacing: 0.1, customMargins: false, margins: 56, justify: false,
  multipleColumns: true, navigation: "pages",
};

// The look is synced as "readerLook" ({appearance, prefs}); size and margins stay here.
function look() {
  const local = prefs.get("reader.prefs", {});
  let synced = {};
  try { synced = JSON.parse(values.get("readerLook") || "{}"); } catch {}
  const p = { ...DEFAULT, ...(synced.prefs || {}), fontSizeIndex: local.fontSizeIndex ?? DEFAULT.fontSizeIndex,
    margins: local.margins ?? DEFAULT.margins, customMargins: local.customMargins ?? false, multipleColumns: local.multipleColumns ?? true };
  return { appearance: synced.appearance || prefs.get("reader.appearance", "system"), prefs: p };
}
function setLook(change) {
  const cur = look();
  change(cur);
  const p = cur.prefs;
  prefs.set("reader.prefs", { fontSizeIndex: p.fontSizeIndex, margins: p.margins, customMargins: p.customMargins, multipleColumns: p.multipleColumns });
  prefs.set("reader.appearance", cur.appearance);
  // Screenless copy, keys sorted, like ReaderPrefsStore.syncJSON.
  const sp = { ...p, fontSizeIndex: DEFAULT.fontSizeIndex, customMargins: DEFAULT.customMargins, margins: DEFAULT.margins, multipleColumns: DEFAULT.multipleColumns };
  const sorted = Object.fromEntries(Object.keys(sp).sort().map((k) => [k, sp[k]]));
  values.set("readerLook", JSON.stringify({ appearance: cur.appearance, prefs: sorted }));
}

const isDark = (appearance) => appearance === "dark" || (appearance === "system" && matchMedia("(prefers-color-scheme: dark)").matches);

let current = null;

export async function openReader(id) {
  const b = book(id);
  if (!b) return;
  const blob = await fileFor(id);
  if (!blob) { toast("This book's file isn't in this browser yet."); return; }
  current?.close();
  openBooks.add(id);

  const el = h(`<div class="reader" role="dialog" aria-label="${esc(b.title)}">
    <div class="reader-top">
      <button class="icon-btn" data-act="close" aria-label="Close">${icon.back}</button>
      <button class="icon-btn" data-act="toc" aria-label="Contents">${icon.toc}</button>
      <div class="reader-title">${esc(b.title)}</div>
      <button class="icon-btn" data-act="look" aria-label="Reading look">${icon.type}</button>
    </div>
    <div class="reader-stage">
      <div id="reader-view"></div>
      <div class="tapzone left" data-act="prev"></div><div class="tapzone right" data-act="next"></div>
      <div class="reader-panel toc-panel" hidden></div><div class="reader-panel look-panel" hidden></div>
    </div>
    <div class="reader-bottom"><input type="range" class="reader-scrub" min="0" max="1000" value="0" aria-label="Position"><span class="where"></span></div>
  </div>`);
  document.body.append(el);
  document.body.style.overflow = "hidden";

  // Files the book was cut into mid-text read as one (see joinsplits.js).
  let buffer = await blob.arrayBuffer();
  const joined = await joinSplits(buffer).catch((e) => { console.warn("Folio reader: couldn't join split files", e); return null; });
  if (joined) buffer = joined.buffer;
  const groupOf = (m) => joined?.parts[m] || [m];
  const mergedIndex = (orig) => (joined ? Math.max(0, joined.parts.findIndex((g) => g.includes(orig))) : orig);
  const epub = ePub(buffer);
  const tocPanel = el.querySelector(".toc-panel"), lookPanel = el.querySelector(".look-panel");
  // On a wide screen the contents sit left of the page and the look right of
  // it, both open at once if you like; on a narrow one they float over it.
  const docked = () => innerWidth >= 1200;
  const panelsHidden = () => tocPanel.hidden && lookPanel.hidden;
  const layoutPanels = () => {
    el.classList.toggle("docked", docked());
    el.classList.toggle("toc-open", docked() && !tocPanel.hidden);
    el.classList.toggle("look-open", docked() && !lookPanel.hidden);
    if (docked()) prefs.set("reader.docked", { toc: !tocPanel.hidden, look: !lookPanel.hidden });
    requestAnimationFrame(() => { try { rendition?.resize(); } catch {} });
  };
  const showPanel = (which, show) => {
    if (show && !docked()) (which === tocPanel ? lookPanel : tocPanel).hidden = true;
    which.hidden = !show;
    layoutPanels();
  };
  const scrub = el.querySelector(".reader-scrub");
  const where = el.querySelector(".where");
  let rendition;
  let located = false;
  const openedAt = Date.now();

  // Black-and-white artwork on a white field (ornaments, part titles, maps)
  // takes the page's own colors, as in the app: white becomes the page,
  // black becomes the text color. Photos and colour images stay as they are.
  let ink = "#000000";
  const recolorAll = (doc) => { for (const img of doc.querySelectorAll("img")) recolor(img); };
  function recolor(img) {
    if (img.dataset.folioMono === "no") return;
    const run = () => {
      try {
        const w = img.naturalWidth, hgt = img.naturalHeight;
        if (!w || !hgt || w * hgt < 400) return;
        if (!img.dataset.folioSrc) {
          // Is it monochrome on white? Checked once, on a small copy.
          const scale = Math.min(1, 96 / Math.max(w, hgt));
          const probe = document.createElement("canvas");
          probe.width = Math.max(1, Math.round(w * scale)); probe.height = Math.max(1, Math.round(hgt * scale));
          const pc = probe.getContext("2d", { willReadFrequently: true });
          pc.drawImage(img, 0, 0, probe.width, probe.height);
          const d = pc.getImageData(0, 0, probe.width, probe.height).data;
          let color = 0, white = 0, clear = 0, ink = 0;
          for (let i = 0; i < d.length; i += 4) {
            if (d[i + 3] < 248) { clear++; continue; }
            if (Math.max(d[i], d[i + 1], d[i + 2]) - Math.min(d[i], d[i + 1], d[i + 2]) > 24) color++;
            const l = (d[i] * 299 + d[i + 1] * 587 + d[i + 2] * 114) / 1000;
            if (l >= 235) white++; else if (l <= 160) ink++;
          }
          const n = d.length / 4;
          const corner = (x, y) => { const j = (y * probe.width + x) * 4; return d[j + 3] >= 248 && Math.min(d[j], d[j + 1], d[j + 2]) >= 225; };
          const corners = [corner(0, 0), corner(probe.width - 1, 0), corner(0, probe.height - 1), corner(probe.width - 1, probe.height - 1)].filter(Boolean).length;
          if (!(color <= n * 0.01 && clear <= n * 0.02 && white >= n * 0.3 && corners >= 3 && white + ink < n * 1.01)) { img.dataset.folioMono = "no"; return; }
          img.dataset.folioSrc = img.src;
        }
        const src = new Image();
        src.onload = () => {
          const c = document.createElement("canvas"); c.width = w; c.height = hgt;
          const x = c.getContext("2d", { willReadFrequently: true });
          x.drawImage(src, 0, 0);
          const px = x.getImageData(0, 0, w, hgt), d = px.data;
          const [r, g, b] = [1, 3, 5].map((k) => parseInt(ink.slice(k, k + 2), 16));
          for (let i = 0; i < d.length; i += 4) {
            const l = (d[i] * 299 + d[i + 1] * 587 + d[i + 2] * 114) / 1000;
            // White is see-through; darker is more ink. 245 and up count as paper.
            d[i + 3] = Math.round(Math.max(0, Math.min(1, (245 - l) / 225)) * 255 * (d[i + 3] / 255));
            d[i] = r; d[i + 1] = g; d[i + 2] = b;
          }
          x.putImageData(px, 0, 0);
          c.toBlob((blob) => { if (blob) { const old = img.dataset.folioTinted; img.src = URL.createObjectURL(blob); img.dataset.folioTinted = img.src; if (old) URL.revokeObjectURL(old); } });
        };
        src.src = img.dataset.folioSrc;
      } catch { img.dataset.folioMono = "no"; }
    };
    if (img.complete && img.naturalWidth) run(); else img.addEventListener("load", run, { once: true });
  }

  const apply = () => {
    const { appearance, prefs: p } = look();
    const dark = isDark(appearance);
    const [bg, fg, accent] = THEMES[p.theme]?.[dark ? "dark" : "light"] || THEMES.original.light;
    const inkNow = /^#[0-9a-f]{6}$/i.test(fg) ? fg : "#000000";
    if (inkNow !== ink) { ink = inkNow; for (const c of rendition?.getContents?.() || []) recolorAll(c.document); }
    el.style.setProperty("--r-bg", bg); el.style.setProperty("--r-fg", fg); el.style.setProperty("--r-accent", accent);
    el.style.setProperty("--r-panel", dark ? "#2A2A2C" : "#FFFFFF");
    const family = FONTS[p.font]?.[1];
    const size = SIZES[Math.max(0, Math.min(SIZES.length - 1, p.fontSizeIndex))];
    const rules = {
      "html, body": { background: bg + " !important", color: fg + " !important" },
      body: {
        "font-size": size + "px !important",
        ...(family ? { "font-family": family + " !important" } : {}),
        ...(p.customLineSpacing ? { "line-height": p.lineSpacing + " !important" } : {}),
        ...(p.customCharacterSpacing ? { "letter-spacing": p.characterSpacing + "em !important" } : {}),
        ...(p.customWordSpacing ? { "word-spacing": p.wordSpacing + "em !important" } : {}),
        ...(p.boldText ? { "font-weight": "600 !important" } : {}),
      },
      "p, div, span, li, blockquote": {
        ...(family ? { "font-family": "inherit !important" } : {}),
        ...(p.customLineSpacing ? { "line-height": "inherit !important" } : {}),
        ...(p.justify ? { "text-align": "justify !important", hyphens: "auto" } : {}),
      },
      "a, a:link, a:visited": { color: accent + " !important" },
      "img, svg": { "max-width": "100% !important", "max-height": "95vh !important", "object-fit": "contain" },
    };
    rendition.themes.default(rules);
    // Force a re-render with the new rules.
    rendition.themes.fontSize(size + "px");
    const pad = p.customMargins ? p.margins : (innerWidth < 600 ? 20 : 56);
    el.querySelector("#reader-view").style.padding = `0 ${Math.max(0, pad - 20)}px`;
  };

  const flow = look().prefs.navigation === "scroll" ? "scrolled-doc" : "paginated";
  const wide = innerWidth > 900 && look().prefs.multipleColumns;
  rendition = epub.renderTo(el.querySelector("#reader-view"), {
    width: "100%", height: "100%", flow, spread: wide ? "auto" : "none", allowScriptedContent: false,
  });
  apply();
  rendition.hooks.content.register((contents) => recolorAll(contents.document));

  // Back to where you were: the saved spot here, else the chapter and its fraction from Folio Sync.
  await epub.ready;
  let target = b.cfi || undefined;
  if (!target && b.chapter > 0) target = epub.spine.get(mergedIndex(b.chapter))?.href;
  await rendition.display(target).catch(() => rendition.display());
  const group = groupOf(mergedIndex(b.chapter));
  if (!b.cfi && group.length > 1) {
    // Inside a joined file: the original file's part, at the same share of its text.
    const cfi = partCFI(b.chapter, b.fraction || 0);
    if (cfi) await rendition.display(cfi).catch(() => {});
  } else if (!b.cfi && b.fraction > 0.01 && flow === "paginated") {
    const loc = rendition.currentLocation();
    const total = loc?.start?.displayed?.total || 1;
    for (let i = 1; i < Math.round(b.fraction * total); i++) await rendition.next();
  }
  located = true;

  // Positions for the scrubber; whole-book percentages come once these are built.
  epub.locations.generate(1600).then(() => { report(rendition.currentLocation()); });

  // An original file's text: its wrapper, plus words moved into the paragraph before it.

  /** A CFI at a share of an original file's text, inside its joined file (shown now). */
  function partNodes(doc, orig) { return [...doc.querySelectorAll(`[data-folio-part="${orig}"]`)]; }

  function partCFI(orig, fraction) {
    const contents = rendition.getContents()[0];
    const doc = contents?.document;
    const els = doc ? partNodes(doc, orig) : [];
    if (!els.length) return null;
    const total = els.reduce((n, e) => n + e.textContent.length, 0);
    let goal = Math.floor(total * Math.min(0.999, Math.max(0, fraction)));
    for (const el of els) {
      const walker = doc.createTreeWalker(el, NodeFilter.SHOW_TEXT);
      let node;
      while ((node = walker.nextNode())) {
        if (goal <= node.length) { const r = doc.createRange(); r.setStart(node, goal); r.setEnd(node, goal); return contents.cfiFromRange(r); }
        goal -= node.length;
      }
    }
    return contents.cfiFromNode(els[0]);
  }

  /** The original spine index and the share of its text read, for a spot in a joined file. */
  function partAt(loc) {
    const group = groupOf(loc.start.index ?? 0);
    if (group.length < 2) return null;
    try {
      const range = rendition.getRange(loc.start.cfi);
      const node = range.startContainer.nodeType === 1 ? range.startContainer : range.startContainer.parentElement;
      const here = node.closest("[data-folio-part]");
      if (!here) return { chapter: group[0], fraction: 0 };
      const orig = Number(here.getAttribute("data-folio-part"));
      const els = partNodes(node.ownerDocument, orig);
      let before = 0, total = 0;
      for (const el of els) {
        const len = el.textContent.length;
        total += len;
        if (el.contains(range.startContainer)) {
          const r = el.ownerDocument.createRange(); r.setStart(el, 0); r.setEnd(range.startContainer, range.startOffset);
          before += r.toString().length;
        } else if (el.compareDocumentPosition(range.startContainer) & Node.DOCUMENT_POSITION_FOLLOWING) before += len;
      }
      return { chapter: orig, fraction: Math.min(1, before / Math.max(1, total)) };
    } catch { return { chapter: group[0], fraction: 0 }; }
  }

  function report(loc) {
    if (!loc?.start || !located) return;
    const disp = loc.start.displayed || { page: 1, total: 1 };
    const inPart = partAt(loc);
    const chapter = inPart ? inPart.chapter : groupOf(loc.start.index ?? 0)[0];
    const fraction = inPart ? inPart.fraction : disp.total > 1 ? (disp.page - 1) / disp.total : 0;
    let progress = epub.locations.length() ? epub.locations.percentageFromCfi(loc.start.cfi) : ((loc.start.index ?? 0) + (disp.total > 1 ? (disp.page - 1) / disp.total : 0)) / Math.max(1, epub.spine.length);
    if (loc.atEnd) progress = 1;
    scrub.value = Math.round(progress * 1000);
    const left = disp.total - disp.page;
    where.textContent = `${Math.round(progress * 100)}%` + (flow === "paginated" ? ` · ${left > 0 ? left + (left === 1 ? " page" : " pages") + " left in chapter" : "end of chapter"}` : "");
    update(id, (x) => {
      x.cfi = loc.start.cfi; x.chapter = chapter; x.fraction = Math.round(fraction * 10000) / 10000;
      x.progress = Math.round(progress * 10000) / 10000; x.lastOpenedAt = Date.now();
      if (x.status === "none" || x.status === "wantToRead") x.status = "reading";
      if (progress >= 0.999 && x.status !== "finished") { x.status = "finished"; x.finishedAt = Date.now(); }
    });
  }
  rendition.on("relocated", report);
  rendition.on("keyup", onKey);

  // Chrome hides while reading; a tap in the middle brings it back.
  let chromeTimer;
  const showChrome = () => { el.classList.remove("chrome-hidden"); clearTimeout(chromeTimer); chromeTimer = setTimeout(() => { if (panelsHidden()) el.classList.add("chrome-hidden"); }, 3500); };
  showChrome();
  rendition.on("click", showChrome);
  el.addEventListener("pointermove", (e) => { if (e.clientY < 70 || e.clientY > innerHeight - 60) showChrome(); });

  // Swipes in the book's frame.
  let touchX = null;
  rendition.on("touchstart", (e) => { touchX = e.changedTouches[0].screenX; });
  rendition.on("touchend", (e) => {
    if (touchX == null) return;
    const dx = e.changedTouches[0].screenX - touchX; touchX = null;
    if (Math.abs(dx) > 50) dx < 0 ? rendition.next() : rendition.prev(); else showChrome();
  });

  function onKey(e) {
    if (e.key === "ArrowRight" || e.key === "PageDown" || (e.key === " " && !e.shiftKey)) { e.preventDefault?.(); rendition.next(); }
    if (e.key === "ArrowLeft" || e.key === "PageUp" || (e.key === " " && e.shiftKey)) { e.preventDefault?.(); rendition.prev(); }
    if (e.key === "Escape") { if (!panelsHidden()) { tocPanel.hidden = lookPanel.hidden = true; layoutPanels(); } else close(); }
  }
  document.addEventListener("keydown", onKey);

  scrub.addEventListener("change", () => {
    const pct = scrub.value / 1000;
    if (epub.locations.length()) rendition.display(epub.locations.cfiFromPercentage(pct));
    else rendition.display(epub.spine.get(Math.floor(pct * (epub.spine.length - 1)))?.href);
  });

  el.addEventListener("click", (e) => {
    const act = e.target.closest("[data-act]")?.dataset.act;
    if (act === "close") close();
    if (act === "prev") rendition.prev();
    if (act === "next") rendition.next();
    if (act === "toc") showTOC();
    if (act === "look") showLook();
  });

  // The chapter you're in, highlighted in the contents.
  function markChapter() {
    if (tocPanel.hidden) return;
    const href = rendition.currentLocation()?.start?.href || "";
    const file = href.split("#")[0].split("/").pop();
    let active = null;
    for (const a of tocPanel.querySelectorAll("[data-href]")) {
      a.classList.remove("active");
      if (file && a.dataset.href.split("#")[0].split("/").pop() === file && !active) active = a;
    }
    if (active) { active.classList.add("active"); if (docked()) active.scrollIntoView({ block: "nearest" }); }
  }
  rendition.on("relocated", markChapter);
  addEventListener("resize", layoutPanels);
  // Panels you left open on a wide screen open again with the book.
  if (docked()) {
    const d = prefs.get("reader.docked", {});
    if (d.toc) showTOC();
    if (d.look) showLook();
  }

  async function showTOC() {
    if (!tocPanel.hidden) { showPanel(tocPanel, false); return; }
    const nav = await epub.loaded.navigation;
    const items = [];
    const walk = (list, depth) => list.forEach((t) => { items.push(`<a href="#" class="${depth ? "sub" : ""}" data-href="${esc(t.href)}">${esc(t.label.trim())}</a>`); walk(t.subitems || [], depth + 1); });
    walk(nav.toc || [], 0);
    tocPanel.innerHTML = `<h4>Contents</h4><div class="toc">${items.join("") || '<p class="small">This book has no table of contents.</p>'}</div>`;
    showPanel(tocPanel, true);
    markChapter();
    tocPanel.querySelectorAll("[data-href]").forEach((a) => a.onclick = (ev) => { ev.preventDefault(); rendition.display(a.dataset.href); if (!docked()) showPanel(tocPanel, false); });
  }

  function showLook(refresh = false) {
    if (!lookPanel.hidden && !refresh) { showPanel(lookPanel, false); return; }
    const { appearance, prefs: p } = look();
    const dark = isDark(appearance);
    if (lookPanel.hidden) showPanel(lookPanel, true);
    const panel = lookPanel;
    panel.innerHTML = `
      <h4>Themes</h4>
      <div class="themes">${Object.entries(THEMES).map(([k, t]) => {
        const [bg, fg] = t[dark ? "dark" : "light"];
        return `<button class="theme-swatch ${p.theme === k ? "active" : ""}" data-theme="${k}" style="background:${bg};color:${fg}">Aa<br><small>${t.name}</small></button>`;
      }).join("")}</div>
      <h4>Size</h4>
      <div class="stepper"><button data-size="-1" style="font-size:13px">A</button><button data-size="1" style="font-size:19px">A</button></div>
      <h4>Font</h4>
      <select data-font>${Object.entries(FONTS).map(([k, [n]]) => `<option value="${k}" ${p.font === k ? "selected" : ""}>${n}</option>`).join("")}</select>
      <h4>Appearance</h4>
      <div class="stepper">${["system", "light", "dark"].map((a) => `<button data-appearance="${a}" style="${appearance === a ? "outline:2px solid var(--r-accent)" : ""}">${a === "system" ? "Automatic" : a[0].toUpperCase() + a.slice(1)}</button>`).join("")}</div>
      <h4>Layout</h4>
      <div class="stepper"><button data-nav="pages" style="${p.navigation !== "scroll" ? "outline:2px solid var(--r-accent)" : ""}">Pages</button><button data-nav="scroll" style="${p.navigation === "scroll" ? "outline:2px solid var(--r-accent)" : ""}">Scroll</button></div>
      <label class="check">Bold text <input type="checkbox" data-bool="boldText" ${p.boldText ? "checked" : ""}></label>
      <label class="check">Justify <input type="checkbox" data-bool="justify" ${p.justify ? "checked" : ""}></label>
      <label class="check">Line spacing <input type="range" min="1" max="2.4" step="0.05" value="${p.lineSpacing}" data-num="lineSpacing"></label>
      <label class="check">Two pages on wide screens <input type="checkbox" data-bool="multipleColumns" ${p.multipleColumns ? "checked" : ""}></label>`;
    const relayout = () => { close(); openReader(id); };
    panel.querySelectorAll("[data-theme]").forEach((x) => x.onclick = () => { setLook((l) => { l.prefs.theme = x.dataset.theme; }); apply(); showLook(true); });
    panel.querySelectorAll("[data-size]").forEach((x) => x.onclick = () => { setLook((l) => { l.prefs.fontSizeIndex = Math.max(0, Math.min(SIZES.length - 1, l.prefs.fontSizeIndex + Number(x.dataset.size))); }); apply(); });
    panel.querySelector("[data-font]").onchange = (ev) => { setLook((l) => { l.prefs.font = ev.target.value; }); apply(); };
    panel.querySelectorAll("[data-appearance]").forEach((x) => x.onclick = () => { setLook((l) => { l.appearance = x.dataset.appearance; }); apply(); showLook(true); });
    panel.querySelectorAll("[data-nav]").forEach((x) => x.onclick = () => { setLook((l) => { l.prefs.navigation = x.dataset.nav; }); relayout(); });
    panel.querySelectorAll("[data-bool]").forEach((x) => x.onchange = () => {
      setLook((l) => { l.prefs[x.dataset.bool] = x.checked; if (x.dataset.bool === "multipleColumns") {} });
      if (x.dataset.bool === "multipleColumns") relayout(); else apply();
    });
    panel.querySelectorAll("[data-num]").forEach((x) => x.oninput = () => { setLook((l) => { l.prefs.customLineSpacing = true; l.prefs[x.dataset.num] = Number(x.value); }); apply(); });
  }

  function close() {
    removeEventListener("resize", layoutPanels);
    document.removeEventListener("keydown", onKey);
    try { rendition.destroy(); epub.destroy(); } catch {}
    el.remove();
    document.body.style.overflow = "";
    openBooks.delete(id);
    current = null;
    // Reading time, kept by day like LibraryData.secondsByDay.
    const secs = Math.round((Date.now() - openedAt) / 1000);
    if (secs > 5) addReading(Math.min(secs, 4 * 3600));
    emit("library", id);
    requestSync(1);
  }
  current = { close };
}
