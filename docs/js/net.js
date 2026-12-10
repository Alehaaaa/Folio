// Network for the web app. Browsers only read other sites that allow it
// (CORS). Open Library, Hardcover, Google Books, textdb.dev, GitHub and the
// Internet Archive do; book sites mostly don't, so those requests go through
// free public CORS proxies, tried in turn. The list is in Settings › Network.

import { prefs } from "./db.js";

// Free proxies, best first. {u} is the encoded address, {raw} the plain one.
// Checked from a browser on the GitHub Pages origin by checks/web/proxy-probe.mjs.
// On 2026-12-10 only proxy.cors.dev passed every check (pages from libgen and
// Lectulandia, a 440 KB EPUB; GET only, files up to 6 MiB, no custom
// headers). allorigins answered sometimes. corsproxy.io, cors.lol and corsfix
// now need keys; codetabs, cors.eu.org, thingproxy and others were down.
export const DEFAULT_PROXIES = [
  "https://proxy.cors.dev/{raw}",
  "https://api.allorigins.win/raw?url={u}",
];

export const proxyList = () => prefs.get("net.proxies", DEFAULT_PROXIES).filter(Boolean);

// Hosts known to answer browsers directly.
const DIRECT = [
  "openlibrary.org", "covers.openlibrary.org", "api.hardcover.app", "www.googleapis.com", "books.google.com",
  "textdb.dev", "raw.githubusercontent.com", "api.github.com", "archive.org", "itunes.apple.com",
];
// Hosts learned this session: "direct" or the proxy that worked.
const learned = new Map();

const hostOf = (url) => { try { return new URL(url).host; } catch { return ""; } };
const isDirect = (host) => DIRECT.some((d) => host === d || host.endsWith("." + d));

export function viaProxy(tpl, url) {
  return tpl.replace("{u}", encodeURIComponent(url)).replace("{raw}", url);
}

class NetError extends Error {}

/**
 * fetch() that falls back to the CORS proxies. Returns a Response.
 * opts: { method, headers, body, timeout (s), direct: true to never proxy }
 */
export async function request(url, opts = {}) {
  const host = hostOf(url);
  const timeout = (opts.timeout || 30) * 1000;
  const init = { method: opts.method || "GET", headers: opts.headers, body: opts.body, redirect: "follow", ...(opts.noReferrer ? { referrerPolicy: "no-referrer" } : {}) };
  const attempt = async (address, extraInit = {}) => {
    const r = await fetch(address, { ...init, ...extraInit, signal: AbortSignal.timeout(timeout) });
    return r;
  };
  const tried = [];
  const known = learned.get(host);
  if (opts.direct || isDirect(host) || known === "direct" || !known) {
    try {
      const r = await attempt(url);
      learned.set(host, "direct");
      return r;
    } catch (e) {
      tried.push("direct: " + shortError(e));
      // A host that answers browsers can still redirect a file to one that doesn't
      // (archive.org/download → ia800….us.archive.org), so the proxies get a turn.
      if (opts.direct || init.method !== "GET") throw new NetError(`${host}: ${shortError(e)}`);
    }
  }
  // Proxies carry plain GETs; a POST goes only if the proxy passes it on.
  const list = proxyList();
  const order = known && known !== "direct" ? [known, ...list.filter((p) => p !== known)] : list;
  for (const tpl of order) {
    try {
      const r = await attempt(viaProxy(tpl, url), init.method === "GET" ? { headers: undefined } : {});
      // Proxies answer their own errors (rate limits, keys) with 4xx/5xx.
      if (r.status === 401 || r.status === 403 || r.status === 429 || r.status >= 500) {
        tried.push(`${hostOf(tpl)}: HTTP ${r.status}`);
        continue;
      }
      learned.set(host, tpl);
      return r;
    } catch (e) {
      tried.push(`${hostOf(tpl)}: ${shortError(e)}`);
    }
  }
  throw new NetError(`${host}: couldn't reach it from the browser (${tried.join(" | ")})`);
}

function shortError(e) {
  if (e?.name === "TimeoutError" || e?.name === "AbortError") return "timed out";
  return String(e?.message || e).replace(/^TypeError: /, "").slice(0, 120);
}

export async function getText(url, opts) {
  const r = await request(url, opts);
  if (!r.ok) throw new NetError(`${hostOf(url)}: HTTP ${r.status}`);
  return r.text();
}

export async function getJSON(url, opts) { return JSON.parse(await getText(url, opts)); }

export async function getBytes(url, opts, onProgress) {
  const r = await request(url, opts);
  if (!r.ok) throw new NetError(`${hostOf(url)}: HTTP ${r.status}`);
  const total = Number(r.headers.get("content-length")) || 0;
  if (!r.body || !onProgress) return new Uint8Array(await r.arrayBuffer());
  const reader = r.body.getReader();
  const parts = []; let got = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    parts.push(value); got += value.length;
    onProgress(got, total);
  }
  const out = new Uint8Array(got); let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

/**
 * Synchronous text request, for older extensions that call folio.fetchText.
 * Browsers still allow synchronous XHR on the page; it blocks while it waits.
 */
export function getTextSync(url, headers = {}) {
  const host = hostOf(url);
  const tries = [];
  const known = learned.get(host);
  const addresses = [];
  if (isDirect(host) || known === "direct" || !known) addresses.push(url);
  for (const tpl of proxyList()) addresses.push(viaProxy(tpl, url));
  for (const address of addresses) {
    try {
      const x = new XMLHttpRequest();
      x.open("GET", address, false);
      if (address === url) for (const [k, v] of Object.entries(headers)) { try { x.setRequestHeader(k, v); } catch {} }
      x.send();
      if (x.status >= 200 && x.status < 400) {
        learned.set(host, address === url ? "direct" : proxyList().find((t) => viaProxy(t, url) === address));
        return x.responseText;
      }
      tries.push(`HTTP ${x.status}`);
    } catch (e) { tries.push(shortError(e)); }
  }
  throw new NetError(`${host}: ${tries.join(" | ")}`);
}
