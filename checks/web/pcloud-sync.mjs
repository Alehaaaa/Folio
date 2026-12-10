// Two browsers sync through a fake pCloud API (same methods and answers as
// api.pcloud.com): sign-in by digest, Folio/library.json, Folio/Books files,
// an EPUB dropped into the folder by hand. node pcloud-sync.mjs <app url>
import { chromium } from "playwright";
import crypto from "crypto";
const base = process.argv[2] || "http://localhost:8099/";
let failed = 0; const check = (name, ok, detail = "") => { console.log((ok ? "PASS  " : "FAIL  ") + name + "  " + detail); if (!ok) failed++; };

// The fake pCloud: path → Buffer (files) or true (folders).
const fsys = new Map([["/", true]]);
const sha1 = (s) => crypto.createHash("sha1").update(s).digest("hex");
const digests = new Set(); const tokens = new Set(); const tfa = new Set(); const calls = [];
const parent = (p) => p.replace(/\/[^/]+$/, "") || "/";
async function api(route) {
  const req = route.request(), u = new URL(req.url());
  const method = u.pathname.slice(1);
  let params = Object.fromEntries(u.searchParams);
  const ct = req.headers()["content-type"] || "";
  // Like the real pCloud: parameters only count in the query string.
  calls.push(method);
  const json = (o) => route.fulfill({ status: 200, contentType: "application/json", headers: { "access-control-allow-origin": "*" }, body: JSON.stringify(o) });
  if (method === "getdigest") { const d = crypto.randomBytes(8).toString("hex"); digests.add(d); return json({ result: 0, digest: d }); }
  if (method === "userinfo" && ct.startsWith("multipart/form-data")) {
    // Fields of a multipart body count too.
    const boundary = ct.split("boundary=")[1];
    for (const part of req.postDataBuffer().toString("utf8").split("--" + boundary)) {
      const m = /name="([^"]+)"\r\n\r\n([\s\S]*)\r\n$/.exec(part);
      if (m) params[m[1]] = m[2];
    }
  }
  if (method === "userinfo" && params.getauth) {
    if (params.passworddigest) return json({ result: 1000, error: "Log in required." }); // as the real pCloud does now
    const ok = params.password === "secret";
    // A new device: pCloud emails a code and wants it before signing in.
    // Two-factor accounts: userinfo never takes the code (as the real pCloud).
    if (ok && params.username.startsWith("coded")) return json({ result: 1022, error: "Please provide 'code'." });
    if (!ok) return json({ result: 2000, error: "Log in failed." });
    if (u.host !== "eapi.pcloud.com") return json({ result: 2321, error: "This user is on another location." });
    const t = crypto.randomBytes(8).toString("hex"); tokens.add(t); return json({ result: 0, auth: t, email: params.username });
  }
  if (["login", "tfa_login"].includes(method)) {
    if (ct.startsWith("multipart/form-data")) {
      const boundary = ct.split("boundary=")[1];
      for (const part of req.postDataBuffer().toString("utf8").split("--" + boundary)) {
        const m = /name="([^"]+)"\r\n\r\n([\s\S]*)\r\n$/.exec(part);
        if (m) params[m[1]] = m[2];
      }
    }
    if (method === "login") {
      if (params.password !== "secret") return json({ result: 2000, error: "Log in failed." });
      if (u.host !== "eapi.pcloud.com") return json({ result: 2321, error: "This user is on another location." });
      if (!params.os) return json({ result: 1149, error: "Please provide 'os'." }); // as the real pCloud
      if (!params.someday) return json({ result: 1150, error: "Please provide 'someday'." }); // a field nobody knows yet
      if (params.username.startsWith("coded")) { const t = "tfa" + crypto.randomBytes(4).toString("hex"); tfa.add(t); return json({ result: 2297, error: "Two-factor authentication required.", token: t }); }
      const t = crypto.randomBytes(8).toString("hex"); tokens.add(t); return json({ result: 0, auth: t, email: params.username });
    }
    if (!tfa.has(params.token)) return json({ result: 2064, error: "Expired token." });
    if (params.code !== "424242" || params.trustdevice !== "1" || !params.deviceid) return json({ result: 2012, error: "Invalid 'code' provided." });
    const t = crypto.randomBytes(8).toString("hex"); tokens.add(t); return json({ result: 0, auth: t });
  }
  if (!tokens.has(params.auth)) return json({ result: 1000, error: "Log in required." });
  if (method === "userinfo") return json({ result: 0, email: "x" });
  if (method === "createfolderifnotexists") { if (!fsys.has(parent(params.path))) return json({ result: 2005, error: "Directory does not exist." }); fsys.set(params.path, true); return json({ result: 0 }); }
  if (method === "uploadfile") {
    if (fsys.get(params.path) !== true) return json({ result: 2005, error: "Directory does not exist." });
    const body = req.postDataBuffer(); const boundary = ct.split("boundary=")[1];
    const part = body.toString("latin1").split("--" + boundary)[1];
    const start = part.indexOf("\r\n\r\n") + 4, data = Buffer.from(part.slice(start, part.length - 2), "latin1");
    fsys.set(params.path.replace(/\/$/, "") + "/" + params.filename, data); return json({ result: 0, metadata: [{}] });
  }
  if (method === "listfolder") {
    if (fsys.get(params.path) !== true) return json({ result: 2005, error: "Directory does not exist." });
    const contents = [...fsys].filter(([p]) => p !== params.path && parent(p) === params.path).map(([p, v]) => ({ name: p.split("/").pop(), isfolder: v === true, size: v === true ? 0 : v.length, modified: new Date().toUTCString() }));
    return json({ result: 0, metadata: { contents } });
  }
  if (method === "getfilelink" && req.headers()["referer"]) return json({ result: 7010, error: "Invalid link referer." }); // as the real pCloud
  if (method === "getfilelink") { if (!Buffer.isBuffer(fsys.get(params.path))) return json({ result: 2009, error: "File not found." }); return json({ result: 0, hosts: ["c1.pcloud.com"], path: "/dl" + params.path }); }
  if (method === "deletefile") { fsys.delete(params.path); return json({ result: 0 }); }
  return json({ result: 2000, error: "unknown " + method });
}
async function file(route) {
  const p = decodeURIComponent(new URL(route.request().url()).pathname.slice(3));
  const v = fsys.get(p);
  return route.fulfill({ status: v ? 200 : 404, headers: { "access-control-allow-origin": "*" }, body: v || "" });
}

const b = await chromium.launch(); const errs = [];
const mkEpub = (title) => `(async () => { const z = new JSZip(); z.file("mimetype", "application/epub+zip");
  z.file("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>');
  z.file("OPS/package.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>${title}</dc:title><dc:creator>Jane Austen</dc:creator><dc:language>en</dc:language></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>');
  z.file("OPS/c1.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>' + "Words here. ".repeat(500) + '</p></body></html>');
  return z.generateAsync({ type: "blob", mimeType: "application/epub+zip" }); })()`;
async function device(name) {
  const ctx = await b.newContext({ viewport: { width: 1100, height: 900 } });
  await ctx.route(/https:\/\/e?api\.pcloud\.com\/.*/, api);
  await ctx.route("https://c1.pcloud.com/**", file);
  const p = await ctx.newPage(); p.on("pageerror", (e) => errs.push(name + ": " + e));
  await p.goto(base + "#/settings/sync"); await p.waitForTimeout(1500);
  return p;
}
const signIn = async (p, password) => {
  if (!(await p.$("[name=email]"))) { await p.click("[data-b=pcloud]"); await p.waitForTimeout(300); }
  await p.fill("[name=email]", "Reader@Example.com"); await p.fill("[name=password]", password); await p.click("[data-go]"); await p.waitForTimeout(password === "secret" ? 6000 : 1500);
};
const A = await device("A");
await A.evaluate(async (src) => { const lib = await import("./js/library.js"); await lib.importEPUB(await eval(src), { fileName: "persuasion.epub", quiet: true }); }, mkEpub("Persuasion"));
await signIn(A, "wrong");
check("A wrong password is refused", /refused/.test(await A.textContent("[data-err]")));
await signIn(A, "secret");
check("Signs in on the European location and keeps no password", await A.evaluate(() => { const c = JSON.parse(localStorage.getItem("folio.sync.pcloud")); return c.host === "eapi.pcloud.com" && !!c.auth && !JSON.stringify(c).includes("secret"); }));
const doc = fsys.get("/Folio/library.json");
const devA = doc && Object.values(JSON.parse(doc.toString()).devices)[0];
check("Folio/library.json is plain JSON with the book and its file path", devA?.books?.[0]?.title === "Persuasion" && !!devA?.files?.["t:austenpersuasion"]?.path, JSON.stringify(devA?.files));
check("The book file is in Folio/Books", [...fsys.keys()].some((p) => p.startsWith("/Folio/Books/") && p.endsWith("persuasion.epub")));
const drop = await A.evaluate(async (src) => [...new Uint8Array(await (await eval(src)).arrayBuffer())], mkEpub("Emma"));
fsys.set("/Folio/Emma.epub", Buffer.from(drop));
await A.evaluate(async () => (await import("./js/sync.js")).syncNow()); await A.waitForTimeout(3000);
check("An EPUB dropped in the folder joins the library", (await A.evaluate(async () => (await import("./js/library.js")).library.books.map((x) => x.title))).includes("Emma"));
const B = await device("B");
await signIn(B, "secret");
const C = await device("C");
await C.click("[data-b=pcloud]"); await C.waitForTimeout(300);
await C.fill("[name=email]", "coded@example.com"); await C.fill("[name=password]", "secret"); await C.click("[data-go]"); await C.waitForTimeout(1500);
const asked = await C.isVisible("[name=code]");
await C.fill("[name=code]", "424 242"); await C.click("[data-go]"); await C.waitForTimeout(4000);
check("A two-factor account is asked for the code and signs in through tfa_login", asked && await C.evaluate(() => !!JSON.parse(localStorage.getItem("folio.sync.pcloud") || "null")?.auth));
const remote = await B.evaluate(async () => [...(await import("./js/sync.js")).sync.remote.keys()]);
check("Device B lists both books", remote.length === 2, remote.join(", "));
for (const n of remote) await B.evaluate(async (n) => (await import("./js/sync.js")).want(n), n);
await B.waitForTimeout(2000);
check("Device B takes both files from pCloud", (await B.evaluate(async () => (await import("./js/library.js")).library.books.filter((x) => !x.cloudOnly).length)) === 2);
check("No uncaught page errors", !errs.length, errs.join("; "));
await b.close();
process.exit(failed ? 1 : 0);
