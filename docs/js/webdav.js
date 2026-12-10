// A WebDAV folder (Nextcloud, a NAS, Koofr, pCloud…) that holds Folio Sync,
// as app/Core/WebDAVSync.swift: Folio/library.json (plain JSON of the shared
// channel), Folio/Books/<tag> <file> for every book's own file, and
// Folio/Covers/<id>.jpg for picked covers.
//
// A browser can only talk to a server that answers its CORS preflight for
// this site, so check() explains that when the request is blocked.

const ROOT = "Folio";
const DOCUMENT = "library.json";
const enc = new TextEncoder();
const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");

export function baseURL(text) {
  let t = String(text || "").trim();
  if (!t) return null;
  if (!/^https?:\/\//i.test(t)) t = "https://" + t;
  if (!t.endsWith("/")) t += "/";
  try { const u = new URL(t); return u.host ? u.href : null; } catch { return null; }
}

/** Where a book's file goes: readable, and unique by its sync name. */
export async function bookPath(name, fileName) {
  const tag = hex(await crypto.subtle.digest("SHA-256", enc.encode(name))).slice(0, 8);
  const clean = String(fileName).replace(/[/\\:?*"<>|]/g, "_");
  return `Books/${tag} ${clean}`;
}

export const davName = (id) => String(id).replace(/[^\p{L}\p{N}\-_.]/gu, "_");

export class DAVError extends Error {
  constructor(status, message) {
    super(message || DAVError.describe(status));
    this.status = status;
  }
  static describe(s) {
    if (s === 401 || s === 403) return "The WebDAV server refused the user name or password";
    if (s === 404) return "The WebDAV folder wasn't found";
    if (s === 507) return "The WebDAV server is full";
    if (s === -1) return "The WebDAV server sent back an unreadable library, retrying";
    if (s === 0) return "The WebDAV server didn't let this page in. Browsers only reach servers that allow this site (CORS)";
    return `WebDAV unavailable (${s})`;
  }
}

// Services checked from a browser (checks/web/webdav-cors.sh): none of them
// let a web page connect, so say so by name.
const BLOCKING = [
  [/(^|\.)pcloud\.com$/, "pCloud"], [/(^|\.)koofr\.net$/, "Koofr"], [/(^|\.)box\.com$/, "Box"],
  [/(^|\.)yandex\.(com|ru)$/, "Yandex Disk"], [/(^|\.)mailbox\.org$/, "mailbox.org"], [/(^|\.)4shared\.com$/, "4shared"],
  [/(^|\.)jianguoyun\.com$/, "Jianguoyun"], [/(^|\.)drivehq\.com$/, "DriveHQ"], [/(^|\.)thegood\.cloud$/, "The Good Cloud"],
];
function blockedMessage(url) {
  let host = "";
  try { host = new URL(url).hostname; } catch {}
  const known = BLOCKING.find(([re]) => re.test(host));
  if (known?.[1] === "pCloud") return "pCloud's WebDAV blocks web pages. Choose Sync through › pCloud instead: it uses the same Folio folder through pCloud's own API.";
  if (known) return `${known[1]} blocks connections from web pages, so it can't sync with Folio Web. It still works in the Folio app on your iPhone and Mac.`;
  return `${host || "This server"} didn't let this page connect. Browsers can only reach a WebDAV server that allows other sites (CORS), so it may still work in the Folio app.`;
}

const unreadable = new Map();
const cache = new Map(); // url → { etag, channel }

export class DAV {
  constructor(base, user, password) { this.base = base; this.user = user || ""; this.password = password || ""; }

  url(path, folder = false) {
    const parts = [ROOT, ...String(path).split("/").filter(Boolean)].map(encodeURIComponent);
    return this.base + parts.join("/") + (folder ? "/" : "");
  }

  async send(method, url, { body, type, headers = {}, timeout = 60 } = {}) {
    const h = { ...headers };
    if (this.user || this.password) h.Authorization = "Basic " + btoa(unescape(encodeURIComponent(`${this.user}:${this.password}`)));
    if (type) h["Content-Type"] = type;
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), timeout * 1000);
    try {
      return await fetch(url, { method, headers: h, body, cache: "no-store", signal: ctl.signal, credentials: "omit" });
    } catch (e) {
      if (e.name === "AbortError") throw new DAVError(408, "The WebDAV server didn't answer in time");
      throw new DAVError(0, blockedMessage(url));
    } finally { clearTimeout(t); }
  }

  /** The file as a Blob, or null when there is none yet. */
  async get(path) {
    const r = await this.send("GET", this.url(path), { timeout: 600 });
    if (r.status === 404) return null;
    if (!r.ok) throw new DAVError(r.status);
    return r.blob();
  }

  async put(path, body, type = "application/octet-stream") {
    let r = await this.send("PUT", this.url(path), { body, type, timeout: 900 });
    if (r.status === 409 || r.status === 404) {
      await this.makeFolders(path); // the folder isn't there yet
      r = await this.send("PUT", this.url(path), { body, type, timeout: 900 });
    }
    if (!r.ok) throw new DAVError(r.status);
  }

  async delete(path) {
    const r = await this.send("DELETE", this.url(path));
    if (!r.ok && r.status !== 404) throw new DAVError(r.status);
  }

  async makeFolders(path) {
    const parts = String(path).split("/").filter(Boolean).slice(0, -1);
    const folders = [""];
    for (let i = 0; i < parts.length; i++) folders.push(parts.slice(0, i + 1).join("/"));
    for (const f of folders) {
      const r = await this.send("MKCOL", this.url(f, true));
      // 405: already there.
      if (!r.ok && r.status !== 405 && r.status !== 301) throw new DAVError(r.status);
    }
  }

  /** Checks the address and sign-in by making the Folio folder. */
  async check() {
    const r = await this.send("PROPFIND", this.base, { body: "", type: "application/xml", headers: { Depth: "0" } });
    if (!(r.status >= 200 && r.status < 300)) throw new DAVError(r.status);
    await this.makeFolders("Books/x");
  }

  async loadChannel() {
    const address = this.url(DOCUMENT);
    const cached = cache.get(address);
    const r = await this.send("GET", address, { headers: cached ? { "If-None-Match": cached.etag } : {} });
    if (r.status === 304 && cached) return structuredClone(cached.channel);
    if (r.status === 404) return { devices: {} };
    if (!r.ok) throw new DAVError(r.status);
    const text = await r.text();
    if (!text.trim()) return { devices: {} };
    try {
      const channel = JSON.parse(text);
      if (!channel || typeof channel.devices !== "object") throw new Error("no devices");
      const etag = r.headers.get("ETag");
      if (etag) cache.set(address, { etag, channel: structuredClone(channel) });
      unreadable.set(address, 0);
      return channel;
    } catch {
      // Some servers (pCloud) now and then answer 200 with an error page or
      // a cut-off body. Rewriting the document then would wipe every other
      // device's entry, so this round fails and the next one reads again.
      const misses = (unreadable.get(address) || 0) + 1;
      unreadable.set(address, misses);
      if (misses < 6) throw new DAVError(-1);
      unreadable.set(address, 0);
      console.warn("Folio Sync: the WebDAV document stayed unreadable, rewriting it");
      return { devices: {} };
    }
  }

  async saveChannel(channel) {
    await this.put(DOCUMENT, JSON.stringify(sortKeys(channel)), "application/json");
    cache.delete(this.url(DOCUMENT));
  }

  /** The files (not folders) right inside a folder of the Folio folder, or null when it isn't there. */
  async list(folder) {
    const address = this.url(folder, true);
    const body = '<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>';
    const r = await this.send("PROPFIND", address, { body, type: "application/xml; charset=utf-8", headers: { Depth: "1" } });
    if (r.status === 404) return null;
    if (!(r.status >= 200 && r.status < 300)) throw new DAVError(r.status);
    const xml = new DOMParser().parseFromString(await r.text(), "application/xml");
    const root = new URL(this.url("", true)).pathname;
    const here = new URL(address).pathname;
    const out = [];
    for (const resp of xml.getElementsByTagNameNS("*", "response")) {
      const first = (n) => resp.getElementsByTagNameNS("*", n)[0];
      if (first("collection")) continue;
      const href = first("href")?.textContent?.trim() || "";
      let p;
      try { p = new URL(href, address).pathname; } catch { continue; }
      if (!p.startsWith(here) || p.length <= here.length || p.endsWith("/")) continue;
      const path = decodeURIComponent(p.slice(root.length));
      const modified = Date.parse(first("getlastmodified")?.textContent || "") || null;
      out.push({ path, size: Number(first("getcontentlength")?.textContent) || 0, modified });
    }
    return out;
  }
}

// Keys sorted like JSONEncoder's .sortedKeys, so the file diffs cleanly.
function sortKeys(v) {
  if (Array.isArray(v)) return v.map(sortKeys);
  if (v && typeof v === "object") return Object.fromEntries(Object.keys(v).sort().map((k) => [k, sortKeys(v[k])]));
  return v;
}
