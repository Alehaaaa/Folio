// Folio for the web: the app shell. Tabs (Home, Library, Downloads,
// Settings, and the Discover bubble) on phones, a sidebar on wide screens,
// as on iOS and the Mac.

import { icon, h, toast } from "./ui.js";
import { prefs, on } from "./db.js";
import { library, importEPUB } from "./library.js";
import { loadExtensions, adoptSynced } from "./extensions.js";
import { startSync, sync, values } from "./sync.js";
import { run as runDownloads } from "./downloads.js";
import * as views from "./views.js";
import "./states.js";
import { startHardcover } from "./hardcover.js";

const TABS = [
  { id: "home", label: "Home", icon: icon.home },
  { id: "library", label: "Library", icon: icon.library },
  { id: "discover", label: "Discover", icon: icon.discover, bubble: true },
  { id: "downloads", label: "Downloads", icon: icon.downloads },
  { id: "settings", label: "Settings", icon: icon.settings },
];

function applyTheme() {
  const t = prefs.get("appearance", "system");
  if (t === "system") document.documentElement.removeAttribute("data-theme");
  else document.documentElement.dataset.theme = t;
}

function buildNav() {
  const side = document.getElementById("side-nav");
  const bar = document.getElementById("tabbar");
  side.innerHTML = TABS.map((t) => `<button class="nav-item" data-tab="${t.id}">${t.icon}<span>${t.label}</span></button>`).join("");
  bar.innerHTML = TABS.filter((t) => !t.bubble).map((t) => `<button data-tab="${t.id}">${t.icon}<span>${t.label}</span></button>`).join("");
  const bubble = document.getElementById("discover-bubble");
  bubble.innerHTML = icon.discover;
  bubble.dataset.tab = "discover";
  document.querySelectorAll("[data-tab]").forEach((b) => b.addEventListener("click", () => go("#/" + b.dataset.tab)));
}

export function go(hash) {
  if (location.hash === hash) route(); else location.hash = hash;
}

let lastTab = "home";
const scrolls = new Map();
async function route() {
  const parts = location.hash.replace(/^#\/?/, "").split("/").map(decodeURIComponent);
  const tab = parts[0] || "home";
  const main = document.getElementById("view");
  scrolls.set(lastTab, scrollY);
  const active = TABS.some((t) => t.id === tab) ? tab : lastTab;
  document.querySelectorAll("[data-tab]").forEach((b) => b.classList.toggle("active", b.dataset.tab === active));
  main.innerHTML = "";
  const page = h(`<div class="page"></div>`);
  main.append(page);
  const render = {
    home: views.home, library: views.libraryView, discover: views.discover, downloads: views.downloads,
    settings: views.settings, book: views.bookPage,
  }[tab] || views.home;
  await render(page, parts.slice(1));
  if (tab === lastTab && parts.length === 1) scrollTo(0, scrolls.get(tab) || 0); else scrollTo(0, 0);
  lastTab = tab;
}

function syncPill() {
  const pill = document.getElementById("sync-pill");
  if (!sync.enabled) { pill.textContent = ""; return; }
  pill.textContent = sync.syncing ? "Syncing…" : sync.lastError ? "Sync: " + sync.lastError : sync.lastSync ? `Synced · ${sync.peers.length} other device${sync.peers.length === 1 ? "" : "s"}` : "";
}

// Drop EPUBs anywhere to add them.
function dropImport() {
  let hint = null, depth = 0;
  addEventListener("dragenter", (e) => {
    if (![...(e.dataTransfer?.types || [])].includes("Files")) return;
    depth++;
    if (!hint) { hint = h(`<div class="drop-hint">Drop EPUBs to add them</div>`); document.body.append(hint); }
  });
  addEventListener("dragleave", () => { if (--depth <= 0) { hint?.remove(); hint = null; depth = 0; } });
  addEventListener("dragover", (e) => e.preventDefault());
  addEventListener("drop", async (e) => {
    e.preventDefault(); hint?.remove(); hint = null; depth = 0;
    const files = [...(e.dataTransfer?.files || [])].filter((f) => /\.epub$/i.test(f.name) || f.type === "application/epub+zip");
    if (!files.length) { if (e.dataTransfer?.files?.length) toast("Only EPUB files can be added here."); return; }
    await importFiles(files);
  });
}

export async function importFiles(files) {
  let n = 0;
  for (const f of files) {
    try { await importEPUB(f); n++; } catch (err) { toast(`${f.name}: ${err.message}`); }
  }
  if (n) toast(n === 1 ? "Added to your library" : `Added ${n} books`);
}

async function start() {
  applyTheme();
  buildNav();
  dropImport();
  addEventListener("hashchange", route);
  addEventListener("folio:prefs", (e) => { if (e.detail === "appearance") applyTheme(); });
  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", applyTheme);
  on("sync", syncPill);
  // Settings that other devices change arrive here.
  on("values", (name) => { if (name === "extensions") adoptSynced(values.get("extensions")); if (name === "preferences") adoptPreferences(); });
  await library.ready;
  route();
  loadExtensions().then(() => runDownloads());
  startSync();
  startHardcover();
  if ("serviceWorker" in navigator && location.protocol === "https:") navigator.serviceWorker.register("sw.js").catch(() => {});
}

function adoptPreferences() {
  try {
    const p = JSON.parse(values.get("preferences") || "{}");
    if (p.bookLanguage !== undefined) prefs.set("bookLanguage", p.bookLanguage || "");
    if (p.librarySort) prefs.set("library.sort", p.librarySort);
  } catch {}
}

start();
