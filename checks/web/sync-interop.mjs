// Folio Sync between the apps and Folio Web: the browser side. Opens what
// the Swift side sealed, then seals a document of its own with a real
// library record for the Swift side to open. Run by sync-interop.sh.
import { chromium } from "playwright";
import fs from "node:fs";
import path from "node:path";

const [, , docs, swiftFile, webFile] = process.argv;
const BASE = "https://alehaaaa.github.io/Folio/";
const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png" };
const browser = await chromium.launch();
const ctx = await browser.newContext({ serviceWorkers: "block" });
// No network: the store and every other host are cut off, so only the format is tested.
await ctx.route("**", (route) => {
  const url = new URL(route.request().url());
  if (url.origin + "/" !== "https://alehaaaa.github.io/" || !url.pathname.startsWith("/Folio/")) return route.abort();
  const file = path.join(docs, url.pathname.replace(/^\/Folio\//, "") || "index.html");
  if (!fs.existsSync(file)) return route.fulfill({ status: 404, body: "" });
  route.fulfill({ status: 200, contentType: types[path.extname(file)] || "application/octet-stream", body: fs.readFileSync(file) });
});
const page = await ctx.newPage();
page.on("pageerror", (e) => console.log("pageerror", e.message));
await page.goto(BASE);
await page.waitForSelector(".bookcase");
const epub = fs.readFileSync(process.argv[5] ? path.join(path.dirname(webFile), "emma.epub") : "");
const out = await page.evaluate(async ({ swiftText, piece, epubB64 }) => {
  const s = await import("./js/sync.js");
  const lib = await import("./js/library.js");
  const code = "WEBCHECK2345ABCD";
  const ch = await s.open(swiftText, code);
  const phone = ch.devices["PHONE-ID"];
  const r = phone.books[0];
  const pieceText = new TextDecoder().decode(await s.openData(piece, code));
  const checks = {
    slot: await s.slot(code),
    record: [r.title, r.progress, r.chapter, r.fraction, r.status, r.updatedAt, r.meta?.hardcoverBookID, r.keys.join(",")].join(" | "),
    nook: phone.values?.nook?.json,
    files: JSON.stringify(phone.files),
    piece: pieceText,
  };
  // A real book through the library, read to a spot, then sealed as this browser's entry.
  const bytes = Uint8Array.from(atob(epubB64), (c) => c.charCodeAt(0));
  const b = await lib.importEPUB(new Blob([bytes]), { fileName: "emma.epub", quiet: true });
  await lib.update(b.id, (x) => { x.status = "reading"; x.chapter = 3; x.fraction = 0.5; x.progress = 0.31; });
  s.values.set("readerLook", JSON.stringify({ appearance: "system", prefs: { theme: "calm" } }));
  const doc = s._deviceDocForTest();
  ch.devices["WEB-ID"] = doc;
  return { checks, sealed: await s.seal(ch, code), piece: await s.sealData(new TextEncoder().encode("piece from the web"), code), doc: JSON.stringify(doc).slice(0, 400) };
}, { swiftText: fs.readFileSync(swiftFile, "utf8"), piece: fs.readFileSync(swiftFile + ".piece", "utf8"), epubB64: epub.toString("base64") });
console.log(JSON.stringify(out.checks, null, 1));
console.log("web doc:", out.doc);
const ok = out.checks.record.startsWith("Dune | 0.42 | 7 | 0.25 | reading | 1800000000123 | 312460") && out.checks.piece === "hello piece" && out.checks.nook?.includes("hc-312460");
console.log(ok ? "ok   Folio Web opened the iPhone's document and file piece" : "FAIL Folio Web read the iPhone's document wrong");
fs.writeFileSync(webFile, out.sealed);
fs.writeFileSync(webFile + ".piece", out.piece);
await browser.close();
if (!ok) process.exit(1);
