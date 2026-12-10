// Two browsers sync through a local WebDAV server (wsgidav with CORS):
// library.json, Folio/Books files, an EPUB dropped into the folder.
// node webdav-sync.mjs <app url> <dav url> <dav folder on disk>
import { chromium } from "playwright";
const base = process.argv[2] || "http://localhost:8099/"; const dav = process.argv[3] || "http://127.0.0.1:8098/dav/"; const root = process.argv[4] || "/tmp/davroot";
const b = await chromium.launch();
let failed = 0; const check = (name, ok, detail = "") => { console.log((ok ? "PASS  " : "FAIL  ") + name + "  " + detail); if (!ok) failed++; };
const errs = [];
const mkEpub = (title, author) => `(async () => {
  const z = new JSZip(); z.file("mimetype", "application/epub+zip");
  z.file("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>');
  z.file("OPS/package.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>${title}</dc:title><dc:creator>${author}</dc:creator><dc:language>en</dc:language></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>');
  z.file("OPS/c1.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>' + "Words here. ".repeat(500) + '</p></body></html>');
  return z.generateAsync({ type: "blob", mimeType: "application/epub+zip" });
})()`;
async function device(name) {
  const ctx = await b.newContext({ viewport: { width: 1100, height: 900 } });
  const p = await ctx.newPage();
  p.on("pageerror", (e) => errs.push(name + ": " + e));
  p.on("console", (m) => { if (m.type() === "warning" || m.type() === "error") console.log(name, m.type(), m.text().slice(0, 200)); });
  await p.goto(base + "#/settings/sync"); await p.waitForTimeout(1500);
  return p;
}
const A = await device("A");
await A.evaluate(async (src) => { const lib = await import("./js/library.js"); const blob = await eval(src); await lib.importEPUB(blob, { fileName: "persuasion.epub", quiet: true }); }, mkEpub("Persuasion", "Jane Austen"));
// Connect through the UI.
await A.click("[data-b=webdav]"); await A.waitForTimeout(300);
await A.fill("[name=address]", dav); await A.fill("[name=user]", "ale"); await A.fill("[name=password]", "wrong");
await A.click("[data-go]"); await A.waitForTimeout(1500);
check("A wrong password is refused", /refused/.test(await A.textContent("[data-err]")));
await A.fill("[name=password]", "secret"); await A.click("[data-go]"); await A.waitForTimeout(6000);
await A.screenshot({ path: "dav-settings.png" });
const fs = await import("fs");
const lj = JSON.parse(fs.readFileSync(root + "/Folio/library.json", "utf8"));
const devA = Object.values(lj.devices)[0];
check("library.json is plain JSON with the book and its file path", devA.platform === "web" && devA.books[0]?.title === "Persuasion" && !!devA.files?.["t:austenpersuasion"]?.path, JSON.stringify(devA.files));
check("The book file is in Folio/Books", fs.readdirSync(root + "/Folio/Books").some((f) => f.endsWith("persuasion.epub")));

// An EPUB dropped into the Folio folder by hand joins A's library.
const drop = await A.evaluate(async (src) => { const blob = await eval(src); return [...new Uint8Array(await blob.arrayBuffer())]; }, mkEpub("Emma", "Jane Austen"));
fs.writeFileSync(root + "/Folio/Emma.epub", Buffer.from(drop));
await A.evaluate(async () => (await import("./js/sync.js")).syncNow()); await A.waitForTimeout(3000);
check("An EPUB dropped in the folder joins the library", (await A.evaluate(async () => (await import("./js/library.js")).library.books.map((x) => x.title))).includes("Emma"));

// Device B on the same server sees both, and opening fetches the file.
const B = await device("B");
await B.click("[data-b=webdav]"); await B.waitForTimeout(300);
await B.fill("[name=address]", dav.replace(/\/$/, "")); await B.fill("[name=user]", "ale"); await B.fill("[name=password]", "secret");
await B.click("[data-go]"); await B.waitForTimeout(6000);
const remote = await B.evaluate(async () => [...(await import("./js/sync.js")).sync.remote.keys()]);
check("Device B lists both books", remote.length === 2, remote.join(", "));
for (const n of remote) await B.evaluate(async (n) => (await import("./js/sync.js")).want(n), n);
await B.waitForTimeout(2000);
check("Device B takes both files from the server", (await B.evaluate(async () => (await import("./js/library.js")).library.books.filter((x) => !x.cloudOnly).length)) === 2);
console.log("peers B sees:", JSON.stringify(await B.evaluate(async () => (await import("./js/sync.js")).sync.peers)));
check("No uncaught page errors", !errs.length, errs.join("; "));
await b.close();
process.exit(failed ? 1 : 0);
