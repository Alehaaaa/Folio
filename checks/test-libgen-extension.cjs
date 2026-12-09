const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
require("./async-folio.cjs");

(async () => {
const hash = "0123456789abcdef0123456789abcdef";
const otherHash = "ffffffffffffffffffffffffffffffff";
const row = (format, url) => `<tr>
  <td><a href="/edition.php?id=12">Pride &amp; Prejudice</a><i>series label</i></td>
  <td><a href="/author.php?id=1">Jane Austen</a></td>
  <td>Publisher</td><td>1813</td><td>English</td><td>300</td><td>1 MB</td>
  <td>${format}</td><td><a href="${url}">LibGen</a></td>
</tr>`;
const search = `<table id="tablelibgen">
  ${row("EPUB", "ads.php?md5=" + hash)}
  ${row("EPUB", "/ads.php?md5=" + hash)}
  ${row("MOBI", "/ads.php?md5=" + otherHash)}
  ${row("PDF", "https://example.org/ads.php?md5=" + otherHash)}
</table>`;
const requests = [];
const context = { folio: { fetchText(url) {
  requests.push(url);
  if (url.includes("/index.php?")) return search;
  return `<a href="https://example.org/get.php?md5=${hash}&amp;key=blocked">GET</a>
          <a href="/get.php?md5=${otherHash}&amp;key=wrong">GET</a>
          <a href="get.php?md5=${hash}&amp;key=published">GET</a>`;
}} };
vm.runInNewContext(fs.readFileSync(path.join(__dirname, "../extensions/libgen.js"), "utf8"), context);
const source = context.source;
const results = await source.search("Pride and Prejudice Jane Austen", 1, "en", "Pride and Prejudice");
assert.equal(results.length, 1);
assert.equal(results[0].title, "Pride & Prejudice");
assert.equal(results[0].authors[0], "Jane Austen");
assert.equal(results[0].language, "English");
assert.equal(results[0].downloads[0].format, "epub");
assert.match(requests[0], /req=Pride%20and%20Prejudice.*page=2$/);
assert.equal(await source.prepareDownload(results[0].downloads[0].url),
  `https://libgen.li/get.php?md5=${hash}&key=published`);
await assert.rejects(async () => await source.prepareDownload(`https://example.org/ads.php?md5=${hash}`), /Invalid/);
context.folio.fetchText = () => "<title>Site Unavailable</title>";
await assert.rejects(async () => await source.search("Pride"), /unavailable/);
console.log("PASS LibGen catalogue, pagination, link validation and unavailable-source handling");

// A blocked mirror (403) falls through to the next official mirror, and the
// download page is then read on the mirror that served it.
const tried = [];
context.folio.fetchText = (url) => {
  tried.push(url);
  if (url.startsWith("https://libgen.li/") || url.startsWith("https://libgen.gl/")) throw new Error("libgen.li answered 403");
  if (url.includes("/index.php?")) return search;
  return `<a href="get.php?md5=${hash}&amp;key=mirror">GET</a>`;
};
source.host = "https://libgen.li";
const mirrored = await source.search("Pride and Prejudice", 0, "en", "Pride and Prejudice");
assert.equal(mirrored.length, 1);
assert.equal(source.host, "https://libgen.vg");
assert.ok(mirrored[0].downloads[0].url.startsWith("https://libgen.vg/ads.php?md5="));
assert.equal(await source.prepareDownload(mirrored[0].downloads[0].url), `https://libgen.vg/get.php?md5=${hash}&key=mirror`);
context.folio.fetchText = () => { throw new Error("answered 403"); };
await assert.rejects(async () => await source.search("Pride"), /No mirror answered.*403/);
console.log("PASS LibGen mirror failover after a 403 and a clear error when every mirror is blocked");

// With folio.fetchFirst, every mirror is asked at once; the first readable
// answer wins and later requests go straight to that mirror.
source.host = "https://libgen.li";
source.confirmed = false;
const raced = [];
context.folio.fetchFirst = (urlsJSON, optionsJSON) => {
  const urls = JSON.parse(urlsJSON);
  raced.push({ urls, options: JSON.parse(optionsJSON) });
  const url = urls.find((u) => u.startsWith("https://libgen.gl/"));
  return JSON.stringify({ url, text: search });
};
context.folio.fetchText = (url) => {
  if (url.includes("/index.php?")) return search;
  return `<a href="get.php?md5=${hash}&amp;key=raced">GET</a>`;
};
const fast = await source.search("Pride and Prejudice", 0, "en", "Pride and Prejudice");
assert.equal(fast.length, 1);
assert.equal(raced.length, 1);
assert.equal(raced[0].urls.length, 5);
assert.equal(raced[0].options.timeout, 12);
assert.equal(source.host, "https://libgen.gl");
await source.search("Pride and Prejudice", 0, "en", "Pride and Prejudice");
assert.equal(raced.length, 1, "a confirmed mirror is used directly");
source.confirmed = false;
context.folio.fetchFirst = () => { throw new Error("libgen.li: Timed out | libgen.gl: Timed out"); };
await assert.rejects(async () => await source.search("Pride"), /No mirror answered \(li, gl: timed out\)/);
console.log("PASS LibGen races its mirrors and keeps the fastest");

// libgen.li's title cell (seen on a phone, 2026-11-26): a series link, a
// tooltip whose title attribute holds "<br>" and ">", the edition link, then
// format badges and the file id. Only the edition link's text is the title.
{
  const md5 = "686de11f0d38fe80f9bbfd9c4d6eff16";
  const cell = `<td><b><a href="series.php?id=7">Standalone</a></b><br>` +
    `<a data-toggle="tooltip" title="Add/Edit : 2025-01-02/2025-01-03<br>The Calamity Club - Kathryn Stockett" href="edition.php?id=208485630">The Calamity Club<br><font color="green"><i>A Novel</i></font></a> ` +
    `<nobr><span class="badge badge-primary">b</span> <span class="badge badge-secondary">f</span> 10094557</nobr></td>`;
  const table = `<table id="tablelibgen"><tr>${cell}
    <td><a href="/author.php?id=1" title="x > y">Kathryn Stockett</a></td><td>Putnam</td><td>2025</td><td>English</td>
    <td>400</td><td>1 MB</td><td>epub</td><td><a title="mirror <b>1</b>" href="/ads.php?md5=${md5}">LibGen</a></td></tr></table>`;
  context.folio.fetchFirst = undefined;
  context.folio.fetchText = () => table;
  source.confirmed = true;
  const found = await source.search("The Calamity Club stockett", 0, "en", "The Calamity Club");
  assert.equal(found.length, 1);
  assert.equal(found[0].title, "The Calamity Club");
  assert.deepEqual([...found[0].authors], ["Kathryn Stockett"]);
  assert.equal(found[0].id, md5);
  console.log("PASS LibGen titles ignore tooltip markup, series links and badges");
}

// Every result offers the download page on every mirror, the answering one
// first, so Folio can switch mirrors when a transfer stalls or crawls.
{
  source.host = "https://libgen.la";
  const links = source.mirrorLinks("epub", "https://libgen.la/ads.php?md5=" + hash);
  assert.deepEqual([...links].map((l) => l.url.split("/ads.php")[0]),
    ["https://libgen.la", "https://libgen.li", "https://libgen.gl", "https://libgen.vg", "https://libgen.bz"]);
  assert.ok(links.every((l) => l.url.endsWith("/ads.php?md5=" + hash) && l.format === "epub"));
  console.log("PASS LibGen offers every mirror's download page, fastest first");
}
})().catch((error) => { console.error(error); process.exit(1); });
