// Runs in CI: opens a page that claims the GitHub Pages origin and checks
// which free CORS proxies (and which APIs directly) answer a browser.
import { chromium } from "playwright";
import fs from "node:fs";

const ORIGIN = "https://alehaaaa.github.io";
const proxies = {
  "corsproxy.io": "https://corsproxy.io/?url={u}",
  "allorigins": "https://api.allorigins.win/raw?url={u}",
  "codetabs": "https://api.codetabs.com/v1/proxy?quest={u}",
  "cors.eu.org": "https://cors.eu.org/{raw}",
  "cors.lol": "https://api.cors.lol/?url={u}",
  "corsproxy.org": "https://corsproxy.org/?url={u}",
  "thingproxy": "https://thingproxy.freeboard.io/fetch/{raw}",
  "cors-anywhere.com": "https://cors-anywhere.com/{raw}",
  "test.cors.workers.dev": "https://test.cors.workers.dev/?{raw}",
  "everyorigin": "https://everyorigin.jwvbremen.nl/api/get?url={u}",
  "whateverorigin": "https://whateverorigin.org/get?url={u}",
  "corsfix": "https://proxy.corsfix.com/?{raw}",
  "yacdn": "https://yacdn.org/proxy/{raw}",
  "gobetween": "https://gobetween.oklabs.org/{raw}",
  "cors.dev": "https://proxy.cors.dev/{raw}",
  "cors.x2u.in": "https://cors.x2u.in/{raw}",
  "cors.hyoo.ru": "https://cors.hyoo.ru/{raw}",
  "htmldriven": "https://cors-proxy.htmldriven.com/?url={u}",
  "afeld": "https://jsonp.afeld.me/?url={u}",
  "herokuapp": "https://cors-anywhere.herokuapp.com/{raw}",
  "allorigins-get": "https://api.allorigins.win/get?url={u}",
  "whateverorigin-www": "https://www.whateverorigin.org/get?url={u}",
  "corsproxy.io-old": "https://corsproxy.io/?{u}",
};
const targets = {
  html: "https://example.com/",
  annas: "https://annas-archive.org/search?q=dune",
  libgen: "https://libgen.li/index.php?req=dune",
  lectulandia: "https://ww3.lectulandia.com/search/dune",
  epub: "https://www.gutenberg.org/ebooks/84.epub3.images",
  json: "https://openlibrary.org/search.json?q=dune&limit=1",
};
const direct = {
  textdbGet: { url: "https://textdb.dev/api/data/folio-web-probe-x" },
  textdbPost: { url: "https://textdb.dev/api/data/folio-web-probe-x", method: "POST", body: "probe", headers: { "Content-Type": "text/plain" } },
  hardcover: { url: "https://api.hardcover.app/v1/graphql", method: "POST", body: JSON.stringify({ query: "{ __typename }" }), headers: { "Content-Type": "application/json", Authorization: "Bearer x" } },
  openlibrary: { url: "https://openlibrary.org/search.json?q=dune&limit=1" },
  olTrending: { url: "https://openlibrary.org/trending/daily.json?limit=1" },
  googleBooks: { url: "https://www.googleapis.com/books/v1/volumes?q=dune&maxResults=1" },
  rawGithub: { url: "https://raw.githubusercontent.com/Alehaaaa/Folio/main/extensions/versions-v2.json" },
  archive: { url: "https://archive.org/advancedsearch.php?q=dune&fl[]=identifier&rows=1&output=json" },
  gutenbergEpub: { url: "https://www.gutenberg.org/ebooks/84.epub3.images" },
  itunes: { url: "https://itunes.apple.com/search?term=dune&entity=ebook&limit=1" },
};

// Without a browser: what each proxy answers, and whether it allows our origin.
const nodeSide = {};
for (const [name, tpl] of Object.entries(proxies)) {
  const url = tpl.replace("{u}", encodeURIComponent(targets.html)).replace("{raw}", targets.html);
  try {
    const r = await fetch(url, { headers: { Origin: ORIGIN }, signal: AbortSignal.timeout(15000) });
    const body = (await r.text()).slice(0, 100).replace(/\s+/g, " ");
    nodeSide[name] = `${r.status} acao=${r.headers.get("access-control-allow-origin")} ${body}`;
  } catch (e) { nodeSide[name] = "ERR " + (e.cause?.code || e.message); }
}
console.log("NODE SIDE"); for (const [k, v] of Object.entries(nodeSide)) console.log(k.padEnd(22), v);

const browser = await chromium.launch();
const page = await browser.newPage();
await page.route(ORIGIN + "/**", r => r.fulfill({ status: 200, contentType: "text/html", body: "<!doctype html><title>probe</title>" }));
await page.goto(ORIGIN + "/folio/probe.html");

const results = await page.evaluate(async ({ proxies, targets, direct }) => {
  async function probe(url, init = {}) {
    const t0 = performance.now();
    try {
      const ctl = new AbortController();
      const timer = setTimeout(() => ctl.abort(), 20000);
      const r = await fetch(url, { ...init, signal: ctl.signal });
      const buf = new Uint8Array(await r.arrayBuffer());
      clearTimeout(timer);
      const head = new TextDecoder().decode(buf.slice(0, 120)).replace(/\s+/g, " ");
      return { ok: r.ok, status: r.status, bytes: buf.length, zip: buf[0] === 0x50 && buf[1] === 0x4b, ms: Math.round(performance.now() - t0), head };
    } catch (e) {
      return { ok: false, error: String(e), ms: Math.round(performance.now() - t0) };
    }
  }
  const out = { direct: {}, proxies: {} };
  await Promise.all(Object.entries(direct).map(async ([k, v]) => {
    out.direct[k] = await probe(v.url, { method: v.method || "GET", body: v.body, headers: v.headers });
  }));
  for (const [name, tpl] of Object.entries(proxies)) {
    const row = {};
    for (const [k, t] of Object.entries(targets)) {
      row[k] = await probe(tpl.replace("{u}", encodeURIComponent(t)).replace("{raw}", t));
    }
    // POST with headers through the proxy (Hardcover-like and textdb write)
    row.post = await probe(tpl.replace("{u}", encodeURIComponent("https://httpbin.org/anything")).replace("{raw}", "https://httpbin.org/anything"),
      { method: "POST", body: "hello-body", headers: { "Content-Type": "text/plain", "X-Probe": "yes", Authorization: "Bearer probe" } });
    out.proxies[name] = row;
  }
  return out;
}, { proxies, targets, direct });

await browser.close();
fs.writeFileSync("proxy-probe.json", JSON.stringify(results, null, 2));
let md = "## Direct from the browser\n\n| API | result |\n|---|---|\n";
for (const [k, v] of Object.entries(results.direct)) md += `| ${k} | ${v.ok ? "OK " + v.status : (v.status ? "HTTP " + v.status : v.error)} (${v.bytes ?? 0} B, ${v.ms} ms) |\n`;
md += "\n## Proxies\n\n| proxy | " + Object.keys(targets).join(" | ") + " | post |\n|---|" + Object.keys(targets).map(() => "---").join("|") + "|---|\n";
for (const [name, row] of Object.entries(results.proxies)) {
  md += `| ${name} | ` + Object.values(row).map(v => v.ok ? `OK ${v.zip ? "zip " : ""}${v.bytes}B` : (v.status ? `HTTP ${v.status}` : "fail")).join(" | ") + " |\n";
}
fs.writeFileSync("proxy-probe.md", md);
console.log(md);
console.log(JSON.stringify(results.proxies, null, 1).slice(0, 20000));
