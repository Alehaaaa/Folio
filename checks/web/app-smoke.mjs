// End-to-end check of Folio Web in a real browser, on the GitHub Pages
// origin (the page is served from docs/ through a route): the app starts,
// extensions install from the repository, Discover loads, sources find and
// download a public-domain EPUB through the CORS proxies, and Folio Sync
// writes and reads its sealed document on textdb.dev.
import { chromium } from "playwright";
import fs from "node:fs";
import path from "node:path";

const ORIGIN = "https://alehaaaa.github.io";
const BASE = ORIGIN + "/Folio/";
const ROOT = path.resolve(process.argv[2] || "../../docs");
const MODE = process.argv[3] || "platform"; // "platform" or "sources"
const within = (ms, p) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`no answer in ${ms / 1000} s`)), ms))]);
const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".webmanifest": "application/manifest+json" };
const results = [];
const check = (name, ok, detail = "") => { results.push({ name, ok, detail }); console.log(`${ok ? "PASS" : "FAIL"}  ${name}  ${detail}`); };

const browser = await chromium.launch();
const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, serviceWorkers: "block" });
await ctx.route(BASE + "**", (route) => {
  let rel = new URL(route.request().url()).pathname.replace(/^\/Folio\//, "") || "index.html";
  const file = path.join(ROOT, rel);
  if (!fs.existsSync(file)) return route.fulfill({ status: 404, body: "not found" });
  route.fulfill({ status: 200, contentType: types[path.extname(file)] || "application/octet-stream", body: fs.readFileSync(file) });
});
const page = await ctx.newPage();
const errors = [];
page.on("pageerror", (e) => errors.push(e.message));
await page.goto(BASE);
await page.waitForSelector(".bookcase", { timeout: 20000 });
check("App starts and shows the nook", true);

// Extensions from the repository's manifest.
const exts = await page.evaluate(async () => {
  const x = await import("./js/extensions.js");
  for (let i = 0; i < 60 && x.extStore.installed.size < 10; i++) await new Promise((r) => setTimeout(r, 500));
  return [...x.extStore.installed.values()].map((e) => `${e.id}@${e.manifest.version}`);
});
check("Extensions install from versions-v2.json", exts.length >= 10, exts.join(", "));

// A book made here goes into the library and opens in the reader.
const local = await within(60000, page.evaluate(async () => {
  const lib = await import("./js/library.js");
  const r = await import("./js/reader.js");
  const z = new JSZip();
  z.file("mimetype", "application/epub+zip");
  z.file("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/></rootfiles></container>');
  z.file("OPS/package.opf", '<?xml version="1.0"?><opf:package xmlns:opf="http://www.idpf.org/2007/opf" version="2.0"><opf:metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Persuasion</dc:title><dc:creator>Jane Austen</dc:creator><dc:language>en</dc:language></opf:metadata><opf:manifest><opf:item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/><opf:item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/></opf:manifest><opf:spine><opf:itemref idref="c1"/><opf:itemref idref="c2"/></opf:spine></opf:package>');
  const para = "<p>" + "Sir Walter Elliot, of Kellynch Hall, in Somersetshire, was a man who never took up any book but the Baronetage. ".repeat(20) + "</p>";
  z.file("OPS/c1.xhtml", `<html xmlns="http://www.w3.org/1999/xhtml"><body><h1>Chapter 1</h1>${para.repeat(10)}</body></html>`);
  z.file("OPS/c2.xhtml", `<html xmlns="http://www.w3.org/1999/xhtml"><body><h1>Chapter 2</h1>${para.repeat(10)}</body></html>`);
  const blob = await z.generateAsync({ type: "blob", mimeType: "application/epub+zip" });
  const b = await lib.importEPUB(blob, { fileName: "persuasion.epub", quiet: true });
  await r.openReader(b.id);
  await new Promise((res) => setTimeout(res, 2500));
  const shown = document.querySelector("#reader-view iframe")?.contentDocument?.body?.innerText?.length || 0;
  document.querySelector("[data-act=close]")?.click();
  await new Promise((res) => setTimeout(res, 500));
  return { title: b.title, author: b.author, pages: b.pages, shown, progress: lib.book(b.id).progress, chapter: lib.book(b.id).chapter };
})).catch((e) => ({ error: e.message }));
check("EPUB import reads prefixed OPF details", local.title === "Persuasion" && local.author === "Jane Austen", JSON.stringify(local));
check("Reader opens a library book and saves the spot", local.shown > 100 && local.progress > 0, JSON.stringify(local));

// Discover.
const rows = await page.evaluate(async () => {
  const c = await import("./js/catalog.js");
  return (await c.discoverRows()).map((r) => `${r.title}:${r.books.length}`);
});
check("Discover rows load", rows.some((r) => !r.endsWith(":0")), rows.join(", "));

if (MODE === "sources") {
// Each source searches for a public-domain book.
const perSource = await within(120000, page.evaluate(async () => {
  const x = await import("./js/extensions.js");
  const out = {};
  await Promise.all(x.ordered("source").map(async (e) => {
    const t0 = performance.now();
    try {
      const r = await Promise.race([
        x.invoke(e.id, "search", ["Pride and Prejudice Austen", 0, "", "Pride and Prejudice", "Jane Austen"]),
        new Promise((_, rej) => setTimeout(() => rej(new Error("no answer in 60 s")), 60000)),
      ]);
      out[e.id] = `${(r || []).length} results, ${(r || []).filter((d) => (d.downloads || []).some((f) => f.format === "epub")).length} with EPUB (${Math.round(performance.now() - t0)} ms)`;
    } catch (err) { out[e.id] = "ERROR " + String(err.message || err).slice(0, 300); }
  }));
  return out;
}));
for (const [id, v] of Object.entries(perSource)) check(`Source ${id} searches`, !v.startsWith("ERROR") && !v.startsWith("0 results"), v);

// Get Book: find + download + import, through the queue.
const got = await within(300000, page.evaluate(async () => {
  const d = await import("./js/downloads.js");
  const lib = await import("./js/library.js");
  const job = d.enqueue({ title: "Pride and Prejudice", author: "Jane Austen", language: "en" });
  for (let i = 0; i < 240; i++) {
    const j = d.queue.jobs.find((x) => x.id === job.id);
    if (j.state === "done" || j.state === "failed") {
      const b = j.bookID && lib.book(j.bookID);
      return { state: j.state, status: j.status, book: b ? `${b.title} / ${b.author} / ${b.fileSize} bytes` : null, log: j.log.slice(-25) };
    }
    await new Promise((r) => setTimeout(r, 1000));
  }
  return { state: "timeout", log: d.queue.jobs[0]?.log.slice(-25) };
})).catch((e) => ({ state: "timeout", status: e.message }));
check("Get Book downloads an EPUB into the library", got.state === "done", `${got.status || ""} ${got.book || ""}`);
if (got.state !== "done") console.log(got.log?.join("\n"));

// The reader opens it.
if (got.state === "done") {
  await page.evaluate(async () => { const lib = await import("./js/library.js"); const r = await import("./js/reader.js"); await r.openReader(lib.library.books[0].id); });
  await page.waitForTimeout(4000);
  const text = await page.evaluate(() => document.querySelector("#reader-view iframe")?.contentDocument?.body?.innerText?.length || 0);
  check("Reader shows the downloaded book", text > 100, `${text} characters on screen`);
  await page.screenshot({ path: "reader.png" });
  await page.evaluate(() => document.querySelector("[data-act=close]")?.click());
}

}

// Metadata extension.
const md = await within(60000, page.evaluate(async () => {
  const x = await import("./js/extensions.js");
  const e = x.ordered("metadata").find((m) => m.id === "metadata-open-library") || x.ordered("metadata")[0];
  if (!e) return "none installed";
  try { const r = await x.invoke(e.id, "metadata", [{ title: "Dune", author: "Frank Herbert", language: "en" }]); return `${e.id}: ${(r || []).length} records`; }
  catch (err) { return "ERROR " + err.message; }
})).catch((e) => "ERROR " + e.message);
check("Metadata extension answers", /: [1-9]/.test(md), md);

// Folio Sync: write a sealed document with a throwaway code and read it back.
const syncResult = await within(90000, page.evaluate(async () => {
  const s = await import("./js/sync.js");
  s.sync.code = s.newCode();
  s.sync.enabled = true;
  await s.syncNow();
  const err1 = s.sync.lastError;
  const r = await fetch("https://textdb.dev/api/data/" + await s.slot(s.sync.code));
  const doc = await s.open(await r.text(), s.sync.code);
  const mine = Object.values(doc.devices)[0];
  return { err1, devices: Object.keys(doc.devices).length, books: mine?.books?.length, platform: mine?.platform, keys: mine?.books?.[0]?.keys };
})).catch((e) => ({ err1: e.message }));
check("Folio Sync writes and reads its sealed document", !syncResult.err1 && syncResult.devices === 1, JSON.stringify(syncResult));

await page.goto(BASE + "#/home");
await page.waitForTimeout(1500);
await page.screenshot({ path: "home.png" });
check("No uncaught page errors", errors.length === 0, errors.join(" | "));
await browser.close();

let md2 = "## Folio Web smoke test (" + MODE + ")\n\n| check | result | detail |\n|---|---|---|\n";
for (const r of results) md2 += `| ${r.name} | ${r.ok ? "✅" : "❌"} | ${String(r.detail).replace(/\|/g, "/").slice(0, 300)} |\n`;
fs.writeFileSync("app-smoke.md", md2);
process.exitCode = MODE === "platform" && results.some((r) => !r.ok) ? 1 : 0;
fs.writeFileSync("app-smoke.json", JSON.stringify(results, null, 2));
