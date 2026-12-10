// Source and metadata extensions: the very same .js files the iPhone and Mac
// apps run (extensions/*.js), with the folio.* API of app/Core/Extensions.swift
// rebuilt on browser fetch, the CORS proxies and a hidden page for
// folio.browser. Updates come from extensions/versions-v2.json on GitHub,
// checked against each file's SHA-256, as on iOS.

import { db, prefs, emit } from "./db.js";
import { request, getText, getTextSync } from "./net.js";
import { values } from "./sync.js";

const MANIFEST = "https://raw.githubusercontent.com/Alehaaaa/Folio/main/extensions/versions-v2.json";

export const extStore = {
  /** id → { id, script, manifest, builtIn, url } */
  installed: new Map(),
  ready: null,
};

// ---------- Saved settings (enabled, config, order), synced as "extensions" ----------

function settings() {
  return prefs.get("ext.settings", { sourceOrder: [], metadataOrder: [], enabled: {}, config: {} });
}
function saveSettings(s, { local = false } = {}) {
  prefs.set("ext.settings", s);
  if (!local) values.set("extensions", syncJSON(s));
  emit("extensions");
}
// Same shape as ExtensionStore.SyncedSettings, keys sorted.
function syncJSON(s) {
  const sortKeys = (o) => Array.isArray(o) ? o.map(sortKeys) : o && typeof o === "object"
    ? Object.fromEntries(Object.keys(o).sort().map((k) => [k, sortKeys(o[k])])) : o;
  return JSON.stringify(sortKeys({ config: s.config, enabled: s.enabled, metadataOrder: s.metadataOrder, sourceOrder: s.sourceOrder }));
}
export function adoptSynced(json) {
  try {
    const t = JSON.parse(json);
    saveSettings({ sourceOrder: t.sourceOrder || [], metadataOrder: t.metadataOrder || [], enabled: t.enabled || {}, config: t.config || {} }, { local: true });
  } catch {}
}

export const isEnabled = (id) => settings().enabled[id] ?? true;
export const configFor = (id) => settings().config[id] || {};
export function setEnabled(id, on) { const s = settings(); s.enabled[id] = on; saveSettings(s); }
export function setConfig(id, config) { const s = settings(); s.config[id] = config; saveSettings(s); }

export function ordered(kind = "source") {
  const s = settings();
  const order = kind === "metadata" ? s.metadataOrder : s.sourceOrder;
  const list = [...extStore.installed.values()].filter((e) => (e.manifest.kind || "source") === kind);
  const pos = (id) => { const i = order.indexOf(id); return i < 0 ? 999 : i; };
  return list.sort((a, b) => pos(a.id) - pos(b.id) || a.manifest.name.localeCompare(b.manifest.name));
}
export function move(id, delta, kind = "source") {
  const ids = ordered(kind).map((e) => e.id);
  const i = ids.indexOf(id), j = i + delta;
  if (i < 0 || j < 0 || j >= ids.length) return;
  [ids[i], ids[j]] = [ids[j], ids[i]];
  const s = settings();
  if (kind === "metadata") s.metadataOrder = ids; else s.sourceOrder = ids;
  saveSettings(s);
}

// ---------- Loading ----------

async function sha256(text) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Evaluates a script and reads its `source` object's manifest. */
function manifestOf(script) {
  const src = evaluate(script, makeAPI("probe", {}, {}));
  if (!src || typeof src !== "object" || !src.id || !src.name) throw new Error("This script doesn't define a Folio source.");
  return {
    id: String(src.id), name: String(src.name), description: String(src.description || ""), version: String(src.version || "1"),
    kind: src.kind || "source", languages: src.languages || [], allowedHosts: src.allowedHosts || [],
    settings: (src.settings || []).map((x) => ({ key: x.key, label: x.label || x.key, kind: x.kind || "text", placeholder: x.placeholder || "" })),
    canSearch: typeof src.search === "function", canPrepareDownload: typeof src.prepareDownload === "function",
    canMetadata: typeof src.metadata === "function",
  };
}

function evaluate(script, folio) {
  // `var source = {...}` at the top of the file becomes a local here.
  // eslint-disable-next-line no-new-func
  return new Function("folio", `${script}\n;return typeof source !== "undefined" ? source : undefined;`)(folio);
}

async function remember(entry) {
  extStore.installed.set(entry.id, entry);
  await db.put("kv", "ext:" + entry.id, { script: entry.script, builtIn: entry.builtIn, url: entry.url });
}

export async function loadExtensions() {
  const keys = (await db.keys("kv")).filter((k) => String(k).startsWith("ext:"));
  for (const k of keys) {
    const saved = await db.get("kv", k);
    try {
      const manifest = manifestOf(saved.script);
      extStore.installed.set(manifest.id, { id: manifest.id, script: saved.script, manifest, builtIn: saved.builtIn, url: saved.url });
    } catch (e) { console.warn("Extension failed to load", k, e); }
  }
  emit("extensions");
  // The bundled set arrives on first launch, then updates once a day.
  const last = prefs.get("ext.lastCheck", 0);
  if (!extStore.installed.size || Date.now() - last > 86400e3) await checkForUpdates().catch((e) => console.warn(e));
}
extStore.ready = null;

/** Installs or updates the bundled extensions from the repository's manifest. */
export async function checkForUpdates() {
  const m = JSON.parse(await getText(MANIFEST + "?t=" + Date.now(), { direct: true }));
  let changed = 0;
  for (const e of m.extensions || []) {
    if (!/^[\w-]+$/.test(e.id) || !/^https:\/\/raw\.githubusercontent\.com\//.test(e.url)) continue;
    const local = extStore.installed.get(e.id);
    if (local && !local.builtIn) continue;
    if (local && !newer(e.version, local.manifest.version)) continue;
    try {
      const script = await getText(e.url + "?t=" + Date.now(), { direct: true });
      if ((await sha256(script)) !== e.sha256) { console.warn("Checksum mismatch for", e.id); continue; }
      const manifest = manifestOf(script);
      if (manifest.id !== e.id) continue;
      await remember({ id: e.id, script, manifest, builtIn: true, url: e.url });
      changed++;
    } catch (err) { console.warn("Extension update failed", e.id, err); }
  }
  prefs.set("ext.lastCheck", Date.now());
  emit("extensions");
  return changed;
}

function newer(a, b) {
  const p = (v) => String(v).split(".").map((x) => parseInt(x, 10) || 0);
  const x = p(a), y = p(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) { if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) > (y[i] || 0); }
  return false;
}

/** Installs an extension from a web address (any .js that defines `source`). */
export async function installFromURL(url) {
  const script = await getText(url);
  const manifest = manifestOf(script);
  await remember({ id: manifest.id, script, manifest, builtIn: false, url });
  emit("extensions");
  return manifest;
}

export async function removeExtension(id) {
  extStore.installed.delete(id);
  await db.del("kv", "ext:" + id);
  emit("extensions");
}

// ---------- The folio.* API ----------

const memo = new Map();

function hostKey(url) { try { const u = new URL(url); return u.protocol + "//" + u.host; } catch { return null; } }

function allowedHosts(manifest, config) {
  const set = new Set((manifest.allowedHosts || []).map(hostKey).filter(Boolean));
  // Mirrors and servers the person typed in the source's settings.
  for (const v of Object.values(config || {})) {
    for (const part of String(v).split(/[\s,]+/)) { const k = hostKey(part.includes("://") ? part : "https://" + part); if (k && part.includes(".")) set.add(k); }
  }
  return set;
}

function makeAPI(label, manifest, config, events = {}) {
  const allowed = manifest.allowedHosts ? allowedHosts(manifest, config) : null;
  const check = (url) => {
    if (!allowed) return;
    const k = hostKey(url);
    if (!k || !allowed.has(k)) throw new Error(`${new URL(url).host} isn't one of this source's servers.`);
  };
  const opts = (json) => { try { const o = JSON.parse(json || "{}"); return { headers: o.headers || {}, timeout: o.timeout }; } catch { return { headers: {} }; } };
  const fetchAsync = async (url, o = {}) => {
    check(url);
    const r = await request(url, { headers: o.headers, timeout: o.timeout || 25 });
    if (!r.ok) throw new Error(`${new URL(url).host}: HTTP ${r.status}`);
    return r.text();
  };
  const fetchFirstAsync = async (urlsJSON, optionsJSON) => {
    const urls = JSON.parse(urlsJSON || "[]"), o = opts(optionsJSON);
    const errors = [];
    const text = await Promise.any(urls.map((u) => fetchAsync(u, o).then((t) => ({ url: u, text: t })).catch((e) => { errors.push(String(e.message || e)); throw e; })))
      .catch(() => { throw new Error(errors.join(" | ") || "No mirror answered"); });
    return JSON.stringify(text);
  };
  const browser = makeBrowser(check);
  const folio = {
    config,
    log: (m) => events.log?.(String(m)),
    status: (m) => events.status?.(String(m).trim().slice(0, 180)),
    fetchText: (url) => { check(url); return getTextSync(url); },
    fetchWith: (url, json) => { check(url); return getTextSync(url, opts(json).headers); },
    fetchFirst: (urlsJSON) => {
      const errors = [];
      for (const u of JSON.parse(urlsJSON || "[]")) { try { return JSON.stringify({ url: u, text: folio.fetchText(u) }); } catch (e) { errors.push(String(e.message)); } }
      throw new Error(errors.join(" | "));
    },
    fetchJSON: (url) => JSON.parse(folio.fetchText(url)),
    fetchTextAsync: (url) => fetchAsync(url),
    fetchWithAsync: (url, json) => fetchAsync(url, opts(json)),
    fetchFirstAsync,
    fetchJSONAsync: (url) => fetchAsync(url).then((t) => JSON.parse(t)),
    remember: (k, v, seconds) => memo.set(label + "|" + k, { v: String(v), until: Date.now() + (seconds || 60) * 1000 }),
    recall: (k) => { const m = memo.get(label + "|" + k); return m && m.until > Date.now() ? m.v : null; },
    decodeHTML: (s) => { const t = document.createElement("textarea"); t.innerHTML = String(s); return t.value; },
    hardcoverAsync: (query, variables) => hardcoverRaw(query, variables),
    hardcover: () => { throw new Error("Use folio.hardcoverAsync in the browser."); },
    browserAsync: browser,
    browser: {
      open: () => { throw new Error("Use folio.browserAsync in the browser."); },
      html: () => browser.lastHTML(), url: () => browser.lastURL(), close: () => browser.close(),
      evaluate: (s) => browser.evaluateSync(s), waitFor: (sel) => browser.waitForSync(sel),
    },
  };
  return folio;
}

/** Hardcover's API answers browsers directly; the token is in Settings › Hardcover. */
export async function hardcoverRaw(query, variables) {
  const token = prefs.get("hardcover.token", "");
  if (!token) throw new Error("Add your Hardcover token in Settings to use Hardcover.");
  const r = await request("https://api.hardcover.app/v1/graphql", {
    method: "POST", direct: true, timeout: 40,
    headers: { "Content-Type": "application/json", Authorization: token.startsWith("Bearer") ? token : "Bearer " + token },
    body: JSON.stringify({ query, variables: typeof variables === "string" ? JSON.parse(variables || "{}") : (variables || {}) }),
  });
  return r.text();
}

/**
 * folio.browserAsync: the page is fetched (through the proxies when needed)
 * and parsed in a hidden frame with its scripts switched off, so
 * evaluate() can read and click through its document. Pages that build
 * themselves with JavaScript show only what their HTML holds.
 */
function makeBrowser(check) {
  let frame = null, current = "", html = "";
  const ensure = () => {
    if (!frame) {
      frame = document.createElement("iframe");
      frame.style.cssText = "position:fixed;width:1px;height:1px;left:-10px;top:-10px;opacity:0;pointer-events:none";
      frame.setAttribute("aria-hidden", "true");
      document.body.append(frame);
    }
    return frame;
  };
  const load = (text, url) => new Promise((resolve) => {
    const f = ensure();
    const csp = `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-eval'; style-src 'unsafe-inline'">`;
    const cleaned = String(text).replace(/<script\b[\s\S]*?<\/script>/gi, "").replace(/<meta[^>]+http-equiv=["']?refresh[^>]*>/gi, "");
    const withBase = cleaned.replace(/<head([^>]*)>/i, `<head$1>${csp}<base href="${url.replace(/"/g, "&quot;")}">`);
    f.onload = () => resolve();
    f.srcdoc = /<head/i.test(cleaned) ? withBase : `${csp}<base href="${url}">${cleaned}`;
  });
  const api = {
    async open(url) {
      check(url);
      const r = await request(url, { timeout: 30 });
      html = await r.text();
      current = r.url && !/proxy|allorigins|codetabs/.test(r.url) ? r.url : url;
      await load(html, current);
      return html;
    },
    async html() { return frame?.contentDocument?.documentElement?.outerHTML || html; },
    async url() { return current; },
    async evaluate(script) { return api.evaluateSync(script); },
    async waitFor(selector) {
      for (let i = 0; i < 6; i++) {
        if (frame?.contentDocument?.querySelector(selector)) return "true";
        await new Promise((r) => setTimeout(r, 250));
      }
      return "false";
    },
    async close() { frame?.remove(); frame = null; html = ""; current = ""; return ""; },
    evaluateSync(script) {
      if (!frame) throw new Error("Open a page first.");
      const v = frame.contentWindow.eval(String(script));
      return v == null ? null : typeof v === "object" ? JSON.stringify(v) : String(v);
    },
    waitForSync(selector) { return frame?.contentDocument?.querySelector(selector) ? "true" : "false"; },
    lastHTML: () => html, lastURL: () => current,
  };
  return api;
}

// ---------- Running ----------

/**
 * Calls one of an extension's functions (search, recent, prepareDownload,
 * metadata) and waits for it. events: { log, status }.
 */
export async function invoke(id, fn, args, events = {}) {
  const e = extStore.installed.get(id);
  if (!e) throw new Error("That source isn't installed.");
  const api = makeAPI(id, e.manifest, configFor(id), events);
  const src = evaluate(e.script, api);
  if (typeof src[fn] !== "function") throw new Error(`${e.manifest.name} can't ${fn}.`);
  try {
    return await src[fn](...args);
  } finally {
    api.browserAsync.close();
  }
}

/** SourceResult.from: the fields Folio reads from a search result. */
export function normalizeResult(d, origin) {
  if (!d || !d.title) return null;
  const downloads = (d.downloads || []).filter((x) => x && x.format && x.url).map((x) => ({ format: String(x.format).toLowerCase(), url: String(x.url) }));
  return {
    id: String(d.id ?? crypto.randomUUID()), title: String(d.title), authors: d.authors || [], cover: d.cover || null,
    year: d.year || null, downloadCount: d.downloadCount ?? null, origin: d.origin || origin, downloads,
    language: d.language || (Array.isArray(d.languages) && d.languages.length === 1 ? d.languages[0] : null),
  };
}

export function supportsLanguage(manifest, lang) {
  const code = String(lang || "").toLowerCase().split(/[-_]/)[0];
  const langs = manifest.languages || [];
  return !code || !langs.length || langs.includes("*") || langs.includes(code);
}
