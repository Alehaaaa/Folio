// Small UI helpers shared by every screen: escaping, icons, toasts, sheets,
// menus and the cloth placeholder cover.

export const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

export function h(html) {
  const t = document.createElement("template");
  t.innerHTML = html.trim();
  return t.content.firstElementChild;
}

const P = (d) => `<svg viewBox="0 0 24 24" fill="none" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">${d}</svg>`;
export const icon = {
  home: P('<path d="M3 10.5 12 3l9 7.5"/><path d="M5 9.5V21h5v-6h4v6h5V9.5"/>'),
  library: P('<rect x="3" y="4" width="4" height="16" rx="1"/><rect x="8.5" y="4" width="4" height="16" rx="1"/><path d="m14.5 5.2 3.9-1 3.6 15.4-3.9 1z"/>'),
  discover: P('<circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/>'),
  downloads: P('<circle cx="12" cy="12" r="9"/><path d="M12 7.5v8M8.5 12.5 12 16l3.5-3.5"/>'),
  settings: P('<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>'),
  plus: P('<path d="M12 5v14M5 12h14"/>'),
  sort: P('<path d="M4 7h16M7 12h10M10 17h4"/>'),
  back: P('<path d="m15 18-6-6 6-6"/>'),
  chev: P('<path d="m9 18 6-6-6-6"/>'),
  close: P('<path d="M18 6 6 18M6 6l12 12"/>'),
  more: P('<circle cx="5" cy="12" r="1.3"/><circle cx="12" cy="12" r="1.3"/><circle cx="19" cy="12" r="1.3"/>'),
  book: P('<path d="M4 19.5A2.5 2.5 0 0 1 6.5 17H20V3H6.5A2.5 2.5 0 0 0 4 5.5z"/><path d="M4 19.5A2.5 2.5 0 0 0 6.5 22H20v-5"/>'),
  toc: P('<path d="M8 6h13M8 12h13M8 18h13M3 6h.01M3 12h.01M3 18h.01"/>'),
  type: P('<path d="M4 7V5h11v2M9.5 5v14M7 19h5"/><path d="M14 13v-1.5h7V13M17.5 11.5V19M16 19h3"/>'),
  sync: P('<path d="M21 12a9 9 0 0 1-15.5 6.2L3 16M3 12a9 9 0 0 1 15.5-6.2L21 8"/><path d="M21 3v5h-5M3 21v-5h5"/>'),
  download: P('<path d="M12 4v11M7.5 10.5 12 15l4.5-4.5M5 20h14"/>'),
  trash: P('<path d="M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13"/>'),
  edit: P('<path d="M4 20h4L19 9l-4-4L4 16z"/>'),
  check: P('<path d="m5 12 5 5L20 7"/>'),
  star: P('<path d="m12 3 2.7 5.6 6.1.9-4.4 4.3 1 6.1L12 17l-5.4 2.9 1-6.1L3.2 9.5l6.1-.9z"/>'),
  globe: P('<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/>'),
  puzzle: P('<path d="M10 3h4v3a2 2 0 1 0 4 0V3h3v7h-3a2 2 0 1 0 0 4h3v7h-7v-3a2 2 0 1 0-4 0v3H3v-7h3a2 2 0 1 0 0-4H3V3z"/>'),
  up: P('<path d="m6 15 6-6 6 6"/>'),
  down: P('<path d="m6 9 6 6 6-6"/>'),
  bookmark: P('<path d="M6 3h12v18l-6-4-6 4z"/>'),
  upload: P('<path d="M12 20V9M7.5 13.5 12 9l4.5 4.5M5 4h14"/>'),
};

// Cloth spine colors, as in FolioTheme.spines.
export const spines = ["#40563F", "#8A7A66", "#4C6676", "#8C5F5D", "#A97B47", "#5F7558", "#6E8091", "#34483A"];
export function spineFor(title) {
  let hash = 5381n;
  for (const b of new TextEncoder().encode(title || "")) hash = (hash * 33n + BigInt(b)) & 0xFFFFFFFFFFFFFFFFn;
  return spines[Number(hash % BigInt(spines.length))];
}

export function clothCover(title, author) {
  return `<div class="cloth" style="background:${spineFor(title)}"><div class="rule"></div><div class="t">${esc(title)}</div>${author ? `<div class="a">${esc(author)}</div>` : ""}<div class="rule"></div></div>`;
}

/** A cover box: the image when there is one, the cloth cover underneath. */
export function coverHTML(src, title, author) {
  return `<div class="cover">${clothCover(title, author)}${src ? `<img loading="lazy" src="${esc(src)}" alt="" onerror="this.remove()">` : ""}</div>`;
}

export function toast(message, ms = 2600) {
  const host = document.getElementById("toasts");
  const t = h(`<div class="toast">${esc(message)}</div>`);
  host.append(t);
  setTimeout(() => t.remove(), ms);
}

/** A bottom sheet (centered card on wide screens). Returns { el, close }. */
export function sheet(title, bodyHTML, { onClose } = {}) {
  const scrim = h(`<div class="scrim"><div class="sheet" role="dialog" aria-label="${esc(title)}">
    <div class="sheet-head"><h2>${esc(title)}</h2><button class="icon-btn" data-close aria-label="Close">${icon.close}</button></div>
    <div class="sheet-body"></div></div></div>`);
  const body = scrim.querySelector(".sheet-body");
  if (typeof bodyHTML === "string") body.innerHTML = bodyHTML; else if (bodyHTML) body.append(bodyHTML);
  const close = () => { scrim.remove(); document.removeEventListener("keydown", onKey); onClose?.(); };
  const onKey = (e) => { if (e.key === "Escape") close(); };
  scrim.addEventListener("click", (e) => { if (e.target === scrim || e.target.closest("[data-close]")) close(); });
  document.addEventListener("keydown", onKey);
  document.body.append(scrim);
  return { el: scrim.querySelector(".sheet"), body, close };
}

/** A small menu at a point or under an element: items [{label, run, danger}] or "-". */
export function menu(anchor, items) {
  document.querySelectorAll(".menu").forEach((m) => m.remove());
  const m = h(`<div class="menu" role="menu"></div>`);
  for (const it of items) {
    if (it === "-") { m.append(h("<hr>")); continue; }
    const b = h(`<button role="menuitem" class="${it.danger ? "danger" : ""}">${esc(it.label)}</button>`);
    b.onclick = () => { m.remove(); it.run(); };
    m.append(b);
  }
  document.body.append(m);
  let x, y;
  if (anchor instanceof Element) { const r = anchor.getBoundingClientRect(); x = r.right - m.offsetWidth; y = r.bottom + 6; }
  else { x = anchor.x; y = anchor.y; }
  x = Math.max(8, Math.min(x, innerWidth - m.offsetWidth - 8));
  y = Math.max(8, Math.min(y, innerHeight - m.offsetHeight - 8));
  m.style.left = x + "px"; m.style.top = y + "px";
  setTimeout(() => {
    const off = (e) => { if (!m.contains(e.target)) { m.remove(); document.removeEventListener("pointerdown", off, true); } };
    document.addEventListener("pointerdown", off, true);
  });
  return m;
}

export function confirmSheet(title, message, okLabel = "OK", danger = false) {
  return new Promise((resolve) => {
    let done = false;
    const s = sheet(title, `<p class="muted">${esc(message)}</p><div style="display:flex;gap:10px;justify-content:flex-end;margin-top:18px">
      <button class="btn secondary" data-no>Cancel</button><button class="btn ${danger ? "danger" : ""}" data-ok>${esc(okLabel)}</button></div>`,
      { onClose: () => { if (!done) resolve(false); } });
    s.body.querySelector("[data-no]").onclick = () => s.close();
    s.body.querySelector("[data-ok]").onclick = () => { done = true; s.close(); resolve(true); };
  });
}

export function toggleHTML(checked, attrs = "") {
  return `<label class="toggle"><input type="checkbox" ${checked ? "checked" : ""} ${attrs}><span></span></label>`;
}

export function timeAgo(ms) {
  if (!ms) return "never";
  const s = Math.round((Date.now() - ms) / 1000);
  if (s < 45) return "just now";
  if (s < 3600) return Math.round(s / 60) + " min ago";
  if (s < 86400) return Math.round(s / 3600) + " h ago";
  return new Date(ms).toLocaleDateString();
}

export function bytes(n) {
  if (!n) return "0 KB";
  if (n < 1024 * 1024) return Math.max(1, Math.round(n / 1024)) + " KB";
  return (n / 1024 / 1024).toFixed(1) + " MB";
}
