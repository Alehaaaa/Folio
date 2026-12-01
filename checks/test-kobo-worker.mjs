// Folio Kobo Worker: Folio sends a book and progress, a Kobo syncs, reads it,
// reports progress back, and Folio sees it. The Kobo store is faked.
import worker, { FolioLibrary } from "../server/kobo/worker.js";

let failures = 0;
const check = (ok, what) => { console.log((ok ? "ok   " : "FAIL ") + what); if (!ok) failures++; };

const kv = new Map();
const env = {
  FOLIO_TOKEN: "secret",
  KV: {
    async get(key, type) {
      if (!kv.has(key)) return null;
      const v = kv.get(key);
      return type === "json" ? JSON.parse(v) : type === "arrayBuffer" ? v : v;
    },
    async put(key, value) { kv.set(key, value); },
    async delete(key) { kv.delete(key); },
  },
};
// One Durable Object, with storage that hands out copies like the real one.
const stored = new Map();
const libraryObject = new FolioLibrary({ storage: {
  async get(key) { return stored.has(key) ? structuredClone(stored.get(key)) : undefined; },
  async put(key, value) { stored.set(key, structuredClone(value)); },
} });
env.LIBRARY = {
  idFromName: (name) => name,
  get: () => ({ fetch: (url, init) => libraryObject.fetch(new Request(url, init)) }),
};
const storeCalls = [];
globalThis.fetch = async (url, init = {}) => {
  storeCalls.push({ url: String(url), token: init.headers?.get?.("x-kobo-synctoken") });
  if (String(url).includes("/v1/library/sync")) {
    return new Response(JSON.stringify([{ NewEntitlement: { BookMetadata: { Title: "Bought on Kobo" } } }]),
      { headers: { "x-kobo-synctoken": "store-token-2", "content-type": "application/json" } });
  }
  if (String(url).includes("/v1/initialization")) {
    return Response.json({ Resources: { library_sync: "https://storeapi.kobo.com/v1/library/sync",
      image_url_template: "https://cdn.kobo.com/book-images/{ImageId}/{Width}/{Height}/false/image.jpg",
      store_home: "https://www.kobo.com" } });
  }
  return Response.json({ proxied: String(url) });
};

const host = "https://folio-kobo.example.workers.dev";
const call = (path, init = {}) => worker.fetch(new Request(host + path, init), env);
const folio = (path, init = {}) => call(path, { ...init, headers: { authorization: "Bearer secret", ...(init.headers || {}) } });
const id = "6f1c1c0e-2f1a-4d7e-9a43-3b2c9e2b1a10";

check((await call("/folio/library")).status === 401, "Folio's side needs the token");
check((await call("/kobo/wrong/v1/library/sync")).status === 404, "the Kobo's side needs the token in its address");

await folio(`/folio/books/${id}`, { method: "PUT", body: JSON.stringify({ title: "Mistborn", author: "Brandon Sanderson", series: "Mistborn", seriesIndex: 1 }) });
await folio(`/folio/books/${id}/file`, { method: "PUT", body: new Uint8Array([80, 75, 3, 4, 1, 2, 3]) });
await folio(`/folio/books/${id}/cover`, { method: "PUT", body: new Uint8Array([255, 216, 255]) });
await folio(`/folio/states/${id}`, { method: "PUT", body: JSON.stringify({ percent: 12.5, status: "Reading" }) });

const init = await (await call("/kobo/secret/v1/initialization")).json();
check(init.Resources.library_sync === `${host}/kobo/secret/v1/library/sync`, "initialization points library sync at the Worker");
check(init.Resources.image_url_template.startsWith(`${host}/kobo/secret/`), "covers come from the Worker");
check(init.Resources.store_home === "https://www.kobo.com", "other store resources stay");

let response = await call("/kobo/secret/v1/library/sync");
let entries = await response.json();
let token = response.headers.get("x-kobo-synctoken");
const mine = entries.find((e) => e.NewEntitlement?.BookEntitlement?.Id === id);
check(!!mine, "the first sync brings Folio's book as new");
check(mine?.NewEntitlement.BookMetadata.DownloadUrls[0].Url === `${host}/kobo/secret/download/${id}/epub`, "with a download address on the Worker");
check(mine?.NewEntitlement.BookMetadata.DownloadUrls[0].Size === 7, "and the file's size");
check(mine?.NewEntitlement.ReadingState?.CurrentBookmark.ProgressPercent === 12.5, "and Folio's progress");
check(entries.some((e) => e.NewEntitlement?.BookMetadata?.Title === "Bought on Kobo"), "Kobo store purchases still sync");
check(JSON.parse(atob(token)).store === "store-token-2", "the store's sync token is kept inside Folio's");

response = await call("/kobo/secret/v1/library/sync", { headers: { "x-kobo-synctoken": token } });
entries = await response.json();
check(!entries.some((e) => JSON.stringify(e).includes(id)), "an unchanged book isn't sent again");
check(storeCalls.at(-1).token === "store-token-2", "the store gets its own token back");
token = response.headers.get("x-kobo-synctoken");

const file = await call(`/kobo/secret/download/${id}/epub`);
check(file.status === 200 && (await file.arrayBuffer()).byteLength === 7, "the Kobo downloads the EPUB");
const cover = await call(`/kobo/secret/${id}/355/530/false/image.jpg`);
check(cover.headers.get("content-type") === "image/jpeg", "the Kobo gets the cover");
const other = await call(`/kobo/secret/abc/355/530/false/image.jpg`);
check(other.status === 307, "covers of store books go to Kobo's image server");

const put = await call(`/kobo/secret/v1/library/${id}/state`, { method: "PUT", body: JSON.stringify({ ReadingStates: [{
  CurrentBookmark: { ProgressPercent: 40, ContentSourceProgressPercent: 55, Location: { Value: "kobo.3.1", Type: "KoboSpan", Source: "OEBPS/ch05.xhtml" } },
  StatusInfo: { Status: "Reading" }, Statistics: { SpentReadingMinutes: 90, RemainingTimeMinutes: 200 } }] }) });
const putBody = await put.json();
check(putBody.RequestResult === "Success" && putBody.UpdateResults[0].CurrentBookmarkResult.Result === "Success", "the Kobo reports progress");
let lib = await (await folio("/folio/library")).json();
check(lib.states[id].percent === 40 && lib.states[id].by === "kobo" && lib.states[id].location.Source === "OEBPS/ch05.xhtml", "Folio sees the Kobo's progress");

await new Promise((r) => setTimeout(r, 5));
await folio(`/folio/states/${id}`, { method: "PUT", body: JSON.stringify({ percent: 70, status: "Reading", location: { Value: "kobo.1.1", Type: "KoboSpan", Source: "OEBPS/ch09.xhtml" } }) });
response = await call("/kobo/secret/v1/library/sync", { headers: { "x-kobo-synctoken": token } });
entries = await response.json();
const changed = entries.find((e) => e.ChangedReadingState?.ReadingState?.EntitlementId === id);
check(changed?.ChangedReadingState.ReadingState.CurrentBookmark.ProgressPercent === 70, "the Kobo gets Folio's newer progress");
check(changed?.ChangedReadingState.ReadingState.CurrentBookmark.Location.Source === "OEBPS/ch09.xhtml", "with the chapter to open at");
token = response.headers.get("x-kobo-synctoken");

const del = await call(`/kobo/secret/v1/library/${id}`, { method: "DELETE" });
check(del.status === 204, "removing it on the Kobo works");
lib = await (await folio("/folio/library")).json();
check(lib.books[id].removed && lib.books[id].removedBy === "kobo", "Folio hears it was removed on the Kobo");

await folio(`/folio/books/${id}`, { method: "PUT", body: JSON.stringify({ title: "Mistborn" }) });
await folio(`/folio/books/${id}`, { method: "DELETE" });
response = await call("/kobo/secret/v1/library/sync", { headers: { "x-kobo-synctoken": token } });
entries = await response.json();
check(entries.some((e) => e.ChangedEntitlement?.BookEntitlement?.Id === id && e.ChangedEntitlement.BookEntitlement.IsRemoved), "removing it in Folio removes it from the Kobo");
check(!kv.has(`file:${id}`), "and frees its space");

const proxied = await (await call("/kobo/secret/v1/user/profile")).json();
check(proxied.proxied === "https://storeapi.kobo.com/v1/user/profile", "anything else goes to the Kobo store");

// Paging: 150 books come in two syncs.
for (let i = 0; i < 150; i++) {
  const bid = `00000000-0000-0000-0000-${String(i).padStart(12, "0")}`;
  await folio(`/folio/books/${bid}`, { method: "PUT", body: JSON.stringify({ title: `Book ${i}` }) });
  await folio(`/folio/books/${bid}/file`, { method: "PUT", body: new Uint8Array([1]) });
}
response = await call("/kobo/secret/v1/library/sync");
const first = await response.json();
check(response.headers.get("x-kobo-sync") === "continue", "a large library asks the Kobo to continue");
response = await call("/kobo/secret/v1/library/sync", { headers: { "x-kobo-synctoken": response.headers.get("x-kobo-synctoken") } });
const second = await response.json();
const ids = new Set([...first, ...second].map((e) => (e.NewEntitlement || e.ChangedEntitlement)?.BookEntitlement?.Id).filter(Boolean));
check([...ids].filter((x) => x.startsWith("00000000")).length === 150, "and every book arrives across the pages");

if (failures) { console.log(`${failures} failed`); process.exit(1); }
console.log("All Kobo Worker checks passed");
