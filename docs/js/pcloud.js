// pCloud through its own API (api.pcloud.com / eapi.pcloud.com), which lets
// web pages connect (CORS), unlike pCloud's WebDAV. It reads and writes the
// very same Folio folder the app uses over pCloud WebDAV: Folio/library.json,
// Folio/Books, Folio/Covers. No relay: the password goes only to pCloud,
// over HTTPS, and only the sign-in token pCloud returns is kept here.

import { DAVError } from "./webdav.js";
import { request } from "./net.js";

const ROOT = "Folio";
const HOSTS = ["eapi.pcloud.com", "api.pcloud.com"]; // Europe, United States

// Only simple requests (GET, or POST with a multipart file), so pCloud's CORS
// answer covers them. Parameters go in the query string: pCloud doesn't read
// them from a urlencoded body ("Log in required").
async function call(host, method, params = {}, body) {
  const q = new URLSearchParams(Object.entries(params).filter(([, v]) => v != null).map(([k, v]) => [k, String(v)]));
  let r;
  try {
    r = await fetch(`https://${host}/${method}?${q}`, {
      // No Referer: pCloud refuses file links asked for from another site ("Invalid link referer").
      method: body ? "POST" : "GET", body, credentials: "omit", cache: "no-store", referrerPolicy: "no-referrer",
    });
  } catch { throw new DAVError(0, "pCloud didn't answer. Check your connection and try again"); }
  if (!r.ok) throw new DAVError(r.status, `pCloud answered ${r.status}`);
  return r.json();
}

class PCloudError extends DAVError {
  constructor(j) {
    const status = j.result === 2000 || j.result === 1000 || j.result === 2094 ? 401 : j.result === 2008 ? 507 : 500;
    super(status, j.error || `pCloud error ${j.result}`);
    this.code = j.result;
  }
}

/** Signs in and returns { auth, host, email }; the password isn't kept.
 * pCloud no longer accepts its digest sign-in (always "Log in required"), so
 * the password goes to pCloud itself over HTTPS, as its docs allow, first in a
 * form body and, if pCloud doesn't read that, in the request. */
export class NeedsCode extends DAVError {
  constructor(message) { super(401, message); this.needsCode = true; }
}

const send = async (host, method, fields) => {
  const form = new FormData();
  for (const [k, v] of Object.entries(fields)) if (v != null && v !== "") form.append(k, String(v));
  let j = await call(host, method, {}, form);
  if (j.result === 1000) j = await call(host, method, fields);
  return j;
};

// The device pCloud trusts after a two-factor sign-in: one per browser.
function deviceID() {
  let id = localStorage.getItem("folio.pcloud.deviceid");
  if (!id) { id = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join(""); localStorage.setItem("folio.pcloud.deviceid", id); }
  return id;
}

/** Signs in as pCloud's own clients do: "login", and with two-factor on, pCloud
 * answers 2297 with a token that "tfa_login" exchanges, with the code, for the
 * sign-in. ("userinfo" only says "Please provide 'code'" and never takes it.) */
export async function signIn(email, password, code = "") {
  let last = null;
  code = String(code || "").replace(/\s+/g, "");
  // pCloud checks these only once the password is right, so all of them go up front:
  // os as pCloud's own SDKs number it (Windows 5, Mac 6, Linux 7).
  const ua = navigator.userAgent;
  const os = /Windows/.test(ua) ? "5" : /Mac OS X|iPhone|iPad/.test(ua) ? "6" : "7";
  const device = { device: "Folio Web", deviceid: deviceID(), os, osversion: "1", appversion: "1.0" };
  // Any other field pCloud asks for by name is added and the request sent again.
  const login = async (host, method, fields) => {
    let j;
    for (let i = 0; i < 6; i++) {
      j = await send(host, method, fields);
      const missing = /provide '([^']+)'/.exec(j.error || "")?.[1];
      if (!missing || missing === "code" || missing in fields) break;
      fields = { ...fields, [missing]: "1" };
    }
    return j;
  };
  for (const host of HOSTS) {
    let j = await login(host, "login", { getauth: 1, logout: 1, username: email, password, ...device });
    if (j.result === 2297 || /\bcode\b/i.test(j.error || "")) {
      if (!j.token) {
        // Some accounts still only answer on userinfo.
        const u = await send(host, "userinfo", { getauth: 1, logout: 1, username: email, password, ...device });
        if (u.token || u.result === 0) j = u;
      }
      if (j.result !== 0) {
        if (!code) throw new NeedsCode("Type the 6-digit code from your two-factor app (or the one pCloud texted or emailed you)");
        if (!j.token) throw new PCloudError({ ...j, error: `${j.error} (pCloud didn't start a two-factor sign-in)` });
        j = await login(host, "tfa_login", { token: j.token, code, trustdevice: 1, getauth: 1, logout: 1, ...device });
        if (j.result === 2012) throw new NeedsCode("pCloud didn't accept that code. Type the current one");
        if (j.result === 2064) throw new NeedsCode("That sign-in expired. Type a fresh code and press Sign In again");
      }
    }
    if (j.result === 0 && j.auth) return { auth: j.auth, host, email: j.email || email };
    last = j;
    // 2000 on one location can mean the account lives on the other one.
    if (j.result !== 2000 && j.result !== 2321) break;
  }
  if (last?.result === 2000) throw new DAVError(401, "pCloud refused that email or password");
  if (last?.result === 4000) throw new DAVError(429, "pCloud saw too many sign-in attempts. Wait a few minutes and try again");
  throw new PCloudError({ ...(last || { result: -1 }), error: `${last?.error || "pCloud error"} (${last?.result ?? "?"})` });
}

export class PCloud {
  constructor({ auth, host, folder = "" }) { this.auth = auth; this.host = host; this.folder = folder.replace(/^\/+|\/+$/g, ""); }

  full(path) { return "/" + [this.folder, ROOT, ...String(path).split("/")].filter(Boolean).join("/"); }

  async api(method, params = {}, body) {
    const j = await call(this.host, method, { auth: this.auth, ...params }, body);
    if (j.result === 2005 || j.result === 2009) return null; // no such folder / file
    if (j.result !== 0) throw new PCloudError(j);
    return j;
  }

  async get(path) {
    const j = await this.api("getfilelink", { path: this.full(path), forcedownload: 1 });
    if (!j) return null;
    const url = `https://${j.hosts[0]}${j.path}`;
    // The link is a short-lived anonymous one: if pCloud's file server ever
    // refuses a page, the shared proxy may fetch it (it carries no sign-in).
    const r = await request(url, { timeout: 600, noReferrer: true });
    if (!r.ok) throw new DAVError(r.status);
    return r.blob();
  }

  async put(path, blob, type = "application/octet-stream") {
    const parts = String(path).split("/").filter(Boolean);
    const name = parts.pop();
    await this.makeFolders(path);
    const form = new FormData();
    form.append("file", blob instanceof Blob ? blob : new Blob([blob], { type }), name);
    await this.api("uploadfile", { path: this.full(parts.join("/")), filename: name, nopartial: 1 }, form);
  }

  async delete(path) { await this.api("deletefile", { path: this.full(path) }); }

  async makeFolders(path) {
    const parts = String(path).split("/").filter(Boolean).slice(0, -1);
    const chain = [...(this.folder ? this.folder.split("/") : []), ROOT, ...parts];
    for (let i = 1; i <= chain.length; i++) {
      const j = await call(this.host, "createfolderifnotexists", { auth: this.auth, path: "/" + chain.slice(0, i).join("/") });
      if (j.result !== 0) throw new PCloudError(j);
    }
  }

  async check() {
    const j = await call(this.host, "userinfo", { auth: this.auth });
    if (j.result !== 0) throw new PCloudError(j);
    await this.makeFolders("Books/x");
  }

  async loadChannel() {
    const blob = await this.get("library.json");
    if (!blob) return { devices: {} };
    const text = await blob.text();
    if (!text.trim()) return { devices: {} };
    const channel = JSON.parse(text); // an unreadable one fails the round; the next reads again
    if (!channel || typeof channel.devices !== "object") throw new DAVError(-1);
    return channel;
  }

  async saveChannel(channel) {
    await this.put("library.json", new Blob([JSON.stringify(sortKeys(channel))], { type: "application/json" }), "application/json");
  }

  /** The files right inside a folder of the Folio folder, or null when it isn't there. */
  async list(folder) {
    const j = await this.api("listfolder", { path: this.full(folder) });
    if (!j) return null;
    return (j.metadata.contents || []).filter((m) => !m.isfolder).map((m) => ({
      path: [folder, m.name].filter(Boolean).join("/"), size: m.size || 0, modified: Date.parse(m.modified) || null,
    }));
  }
}

function sortKeys(v) {
  if (Array.isArray(v)) return v.map(sortKeys);
  if (v && typeof v === "object") return Object.fromEntries(Object.keys(v).sort().map((k) => [k, sortKeys(v[k])]));
  return v;
}
