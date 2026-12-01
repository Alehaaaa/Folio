// Folio Kobo: a free Kobo sync server on Cloudflare Workers.
//
// A stock Kobo pointed at this Worker (api_endpoint in "Kobo eReader.conf")
// gets the books Folio sends here as if they were in your Kobo account, and
// reports its reading progress back; Folio reads that progress and sends its
// own. Everything else the Kobo asks for (the store, your purchases, sign-in)
// is passed through to Kobo unchanged, so the store keeps working.
//
// Storage: the library and reading progress live in one Durable Object
// (binding LIBRARY), which takes one change at a time, so quick updates from
// the Kobo and Folio never overwrite each other. Book files and covers, which
// are written once, go in Workers KV (binding KV): file:<id>, cover:<id>.
// The secret FOLIO_TOKEN guards both doors: the Kobo's endpoint is
// /kobo/<token>, and Folio sends "Authorization: Bearer <token>" to /folio/.

const STORE = "https://storeapi.kobo.com";
const IMAGES = "https://cdn.kobo.com/book-images";
const PAGE = 100;

export default {
  async fetch(request, env) {
    try {
      return await route(request, env);
    } catch (error) {
      return json({ error: String(error && error.message || error) }, 500);
    }
  },
};

async function route(request, env) {
  const url = new URL(request.url);
  const parts = url.pathname.split("/").filter(Boolean);
  if (!env.FOLIO_TOKEN) return json({ error: "Set the FOLIO_TOKEN secret first" }, 500);
  if (parts[0] === "folio") {
    if (request.headers.get("authorization") !== `Bearer ${env.FOLIO_TOKEN}`) return json({ error: "Wrong token" }, 401);
    return folio(request, env, parts.slice(1));
  }
  if (parts[0] === "kobo" && parts[1] === env.FOLIO_TOKEN) {
    const base = `${url.origin}/kobo/${env.FOLIO_TOKEN}`;
    return kobo(request, env, parts.slice(2), base, url);
  }
  if (parts.length === 0) return new Response("Folio Kobo is running.\n");
  return json({ error: "Not found" }, 404);
}

// MARK: - Storage

/// The library and progress. Each call runs alone, so a read and its write
/// can't interleave with another request's.
export class FolioLibrary {
  constructor(ctx) { this.storage = ctx.storage; }

  async fetch(request) {
    const { op, id, value } = await request.json();
    const books = (await this.storage.get("books")) || {};
    const states = (await this.storage.get("states")) || {};
    let result = null;
    switch (op) {
      case "snapshot":
        return Response.json({ books, states });
      case "details": {
        const old = books[id] || {};
        books[id] = { ...old, ...value, id, created: old.created || now(), modified: now(),
                      removed: false, removedBy: null, size: old.size || 0, hasCover: old.hasCover || false };
        result = books[id];
        break;
      }
      case "patch":
        if (!books[id]) return Response.json(null, { status: 404 });
        books[id] = { ...books[id], ...value, modified: now() };
        result = books[id];
        break;
      case "state":
        states[id] = { ...(states[id] || {}), ...value, modified: now() };
        await this.storage.put("states", states);
        return Response.json(states[id]);
      default:
        return Response.json({ error: "Unknown op" }, { status: 400 });
    }
    await this.storage.put("books", books);
    return Response.json(result);
  }
}

async function library(env, op, id, value) {
  const stub = env.LIBRARY.get(env.LIBRARY.idFromName("folio"));
  const response = await stub.fetch("https://library/", { method: "POST", body: JSON.stringify({ op, id, value }) });
  return response.status === 404 ? null : response.json();
}

async function snapshot(env) { return library(env, "snapshot"); }
const now = () => new Date().toISOString();
const ms = (iso) => (iso ? Date.parse(iso) : 0);

// MARK: - Folio's side

async function folio(request, env, parts) {
  const method = request.method;
  // GET /folio/library: everything Folio needs to sync in one read.
  if (parts[0] === "library" && method === "GET") return json(await snapshot(env));
  if (parts[0] === "books" && parts[1]) {
    const id = parts[1].toLowerCase();
    if (parts.length === 2 && method === "PUT") {
      const body = await request.json();
      const details = pick(body, ["title", "author", "description", "language", "publisher", "year", "series", "seriesIndex", "isbn"]);
      return json(await library(env, "details", id, details));
    }
    if (parts.length === 2 && method === "DELETE") {
      await library(env, "patch", id, { removed: true, removedBy: "folio" });
      await Promise.all([env.KV.delete(`file:${id}`), env.KV.delete(`cover:${id}`)]);
      return new Response(null, { status: 204 });
    }
    if (parts[2] === "file" && method === "PUT") {
      const data = await request.arrayBuffer();
      if (data.byteLength > 25 * 1024 * 1024) return json({ error: "Books over 25 MB don't fit" }, 413);
      await env.KV.put(`file:${id}`, data);
      const book = await library(env, "patch", id, { size: data.byteLength });
      return book ? json(book) : json({ error: "Send the book's details first" }, 404);
    }
    if (parts[2] === "cover" && method === "PUT") {
      await env.KV.put(`cover:${id}`, await request.arrayBuffer());
      const book = await library(env, "patch", id, { hasCover: true });
      return book ? json(book) : json({ error: "Send the book's details first" }, 404);
    }
  }
  // PUT /folio/states/<id>: Folio's progress, for the Kobo to pick up.
  if (parts[0] === "states" && parts[1] && method === "PUT") {
    const id = parts[1].toLowerCase();
    const body = await request.json();
    return json(await library(env, "state", id, {
      percent: clampPercent(body.percent),
      status: ["ReadyToRead", "Reading", "Finished"].includes(body.status) ? body.status : "Reading",
      location: body.location || null,
      by: "folio",
    }));
  }
  return json({ error: "Not found" }, 404);
}

// MARK: - The Kobo's side

async function kobo(request, env, parts, base, url) {
  const method = request.method;
  const path = parts.join("/");

  if (path === "v1/initialization") return initialization(request, base, url);
  if (path === "v1/library/sync" && method === "GET") return librarySync(request, env, base, url);
  if (parts[0] === "download" && parts[1]) {
    const file = await env.KV.get(`file:${parts[1].toLowerCase()}`, "arrayBuffer");
    if (!file) return json({ error: "No such book" }, 404);
    return new Response(file, { headers: { "content-type": "application/epub+zip", "content-length": String(file.byteLength) } });
  }
  // Covers: <id>/<w>/<h>[/<quality>]/<greyscale>/image.jpg
  if (parts[parts.length - 1] === "image.jpg" && (parts.length === 5 || parts.length === 6)) {
    const cover = await env.KV.get(`cover:${parts[0].toLowerCase()}`, "arrayBuffer");
    if (cover) return new Response(cover, { headers: { "content-type": "image/jpeg", "cache-control": "public, max-age=86400" } });
    return Response.redirect(`${IMAGES}/${parts[0]}/${parts[1]}/${parts[2]}/false/image.jpg`, 307);
  }
  if (parts[0] === "v1" && parts[1] === "library" && parts[2] && parts[2] !== "tags" && parts[2] !== "sync") {
    const id = parts[2].toLowerCase();
    const { books, states } = await snapshot(env);
    const book = books[id];
    if (book && !book.removed) {
      if (parts[3] === "metadata" && method === "GET") return json([metadata(book, base)]);
      if (parts[3] === "state" && method === "GET") return json([readingState(book, states[id])]);
      if (parts[3] === "state" && method === "PUT") return putState(request, env, book, states[id]);
      if (parts.length === 3 && method === "DELETE") {
        // Removed on the Kobo: Folio takes it out of its Kobo collection.
        await library(env, "patch", id, { removed: true, removedBy: "kobo" });
        return new Response(null, { status: 204 });
      }
    }
  }
  if (path === "v1/auth/device" && method === "POST") {
    try {
      const response = await proxy(request, parts, url);
      if (response.ok) return response;
    } catch {}
    const body = await request.clone().json().catch(() => ({}));
    return json({ AccessToken: randomToken(), RefreshToken: randomToken(), TokenType: "Bearer",
                  TrackingId: crypto.randomUUID(), UserKey: body.UserKey || "" });
  }
  if (path === "") return json({});
  return proxy(request, parts, url);
}

async function initialization(request, base, url) {
  let resources = null;
  try {
    const response = await proxy(request, ["v1", "initialization"], url);
    if (response.ok) resources = (await response.json()).Resources || null;
  } catch {}
  resources = resources || fallbackResources();
  // Point every store address at this Worker, which passes on what isn't Folio's.
  for (const [key, value] of Object.entries(resources)) {
    if (typeof value === "string") {
      resources[key] = value.replace(STORE, base).replace(IMAGES, base);
    }
  }
  resources.image_host = base;
  resources.image_url_template = `${base}/{ImageId}/{Width}/{Height}/false/image.jpg`;
  resources.image_url_quality_template = `${base}/{ImageId}/{Width}/{Height}/{Quality}/{IsGreyscale}/image.jpg`;
  resources.library_sync = `${base}/v1/library/sync`;
  return json({ Resources: resources }, 200, { "x-kobo-apitoken": "e30=" });
}

function fallbackResources() {
  const s = STORE;
  return {
    library_sync: `${s}/v1/library/sync`,
    library_metadata: `${s}/v1/library/{Ids}/metadata`,
    reading_state: `${s}/v1/library/{Ids}/state`,
    delete_entitlement: `${s}/v1/library/{Ids}`,
    add_entitlement: `${s}/v1/library/{RevisionIds}`,
    tags: `${s}/v1/library/tags`,
    tag_items: `${s}/v1/library/tags/{TagId}/Items`,
    delete_tag: `${s}/v1/library/tags/{TagId}`,
    delete_tag_items: `${s}/v1/library/tags/{TagId}/items/delete`,
    rename_tag: `${s}/v1/library/tags/{TagId}`,
    device_auth: `${s}/v1/auth/device`,
    device_refresh: `${s}/v1/auth/refresh`,
    user_profile: `${s}/v1/user/profile`,
    get_tests_request: `${s}/v1/analytics/gettests`,
    post_analytics_event: `${s}/v1/analytics/event`,
    kobo_subscriptions_enabled: "False",
    use_one_store: "True",
  };
}

// The sync token is ours: where the library and progress were last sent up
// to, plus Kobo's own token for the store's half of the sync.
function readToken(request) {
  const raw = request.headers.get("x-kobo-synctoken") || "";
  try {
    const token = JSON.parse(atob(raw));
    if (token && token.folio === 1) return token;
  } catch {}
  return { folio: 1, books: 0, states: 0, store: raw || null };
}

const writeToken = (token) => btoa(JSON.stringify(token));

async function librarySync(request, env, base, url) {
  const token = readToken(request);
  const { books, states } = await snapshot(env);
  // Ordered by (time, id), so books changed in the same millisecond page cleanly.
  const after = (b) => ms(b.modified) > token.books || (ms(b.modified) === token.books && b.id > (token.bookId || ""));
  const changed = Object.values(books)
    .filter((b) => after(b) && (b.size > 0 || b.removed))
    .sort((a, b) => ms(a.modified) - ms(b.modified) || (a.id < b.id ? -1 : 1));
  const page = changed.slice(0, PAGE);
  const more = changed.length > PAGE;
  const entries = [];
  const sent = new Set();
  for (const book of page) {
    const state = states[book.id];
    const entry = { BookEntitlement: entitlement(book), BookMetadata: metadata(book, base) };
    if (state && ms(state.modified) > token.states) entry.ReadingState = readingState(book, state);
    entries.push(ms(book.created) > (token.created ?? token.books) ? { NewEntitlement: entry } : { ChangedEntitlement: entry });
    sent.add(book.id);
  }
  for (const [id, state] of Object.entries(states)) {
    const book = books[id];
    if (!book || book.removed || sent.has(id) || ms(state.modified) <= token.states) continue;
    entries.push({ ChangedReadingState: { ReadingState: readingState(book, state) } });
  }
  const next = { ...token };
  const headers = {};
  if (more) {
    const last = page[page.length - 1];
    next.books = ms(last.modified);
    next.bookId = last.id;
    // Books are new against where this whole sync started.
    next.created = token.created ?? token.books;
    headers["x-kobo-sync"] = "continue";
  } else {
    const latest = Object.values(books).sort((a, b) => ms(b.modified) - ms(a.modified) || (a.id < b.id ? 1 : -1))[0];
    if (latest && after(latest)) { next.books = ms(latest.modified); next.bookId = latest.id; }
    delete next.created;
    next.states = Math.max(token.states, ...Object.values(states).map((s) => ms(s.modified)));
    // Then the store's half: your Kobo purchases.
    try {
      const storeHeaders = new Headers(request.headers);
      storeHeaders.delete("host");
      if (token.store) storeHeaders.set("x-kobo-synctoken", token.store); else storeHeaders.delete("x-kobo-synctoken");
      const response = await fetch(`${STORE}/v1/library/sync${url.search}`, { headers: storeHeaders });
      if (response.ok) {
        const items = await response.json();
        if (Array.isArray(items)) entries.push(...items);
        next.store = response.headers.get("x-kobo-synctoken") || token.store;
        for (const name of ["x-kobo-sync", "x-kobo-sync-mode", "x-kobo-recent-reads"]) {
          const value = response.headers.get(name);
          if (value) headers[name] = value;
        }
      }
    } catch {}
  }
  headers["x-kobo-synctoken"] = writeToken(next);
  return json(entries, 200, headers);
}

function entitlement(book) {
  return {
    Accessibility: "Full",
    ActivePeriod: { From: now() },
    Created: book.created,
    CrossRevisionId: book.id,
    Id: book.id,
    IsRemoved: !!book.removed,
    IsHiddenFromArchive: false,
    IsLocked: false,
    LastModified: book.modified,
    OriginCategory: "Imported",
    RevisionId: book.id,
    Status: "Active",
  };
}

function metadata(book, base) {
  const meta = {
    Categories: ["00000000-0000-0000-0000-000000000001"],
    CoverImageId: book.id,
    CrossRevisionId: book.id,
    CurrentDisplayPrice: { CurrencyCode: "USD", TotalAmount: 0 },
    CurrentLoveDisplayPrice: { TotalAmount: 0 },
    Description: book.description || null,
    DownloadUrls: ["EPUB3", "EPUB"].map((Format) => ({
      Format, Size: book.size || 0, Url: `${base}/download/${book.id}/epub`, Platform: "Generic",
    })),
    EntitlementId: book.id,
    ExternalIds: [],
    Genre: "00000000-0000-0000-0000-000000000001",
    IsEligibleForKoboLove: false,
    IsInternetArchive: false,
    IsPreOrder: false,
    IsSocialEnabled: true,
    Language: (book.language || "en").slice(0, 2),
    PhoneticPronunciations: {},
    PublicationDate: book.year ? `${book.year}-01-01T00:00:00Z` : null,
    Publisher: { Imprint: "", Name: book.publisher || null },
    RevisionId: book.id,
    Title: book.title || "Untitled",
    WorkId: book.id,
    ContributorRoles: book.author ? [{ Name: book.author }] : [],
    Contributors: book.author ? [book.author] : null,
  };
  if (book.series) {
    const number = Number(book.seriesIndex) || 1;
    meta.Series = { Name: book.series, Number: String(number), NumberFloat: number, Id: book.series };
  }
  return meta;
}

function readingState(book, state) {
  const s = state || {};
  const modified = s.modified || book.created;
  const result = {
    EntitlementId: book.id,
    Created: book.created,
    LastModified: modified,
    PriorityTimestamp: modified,
    StatusInfo: { LastModified: modified, Status: s.status || "ReadyToRead", TimesStartedReading: s.status && s.status !== "ReadyToRead" ? 1 : 0 },
    Statistics: { LastModified: modified },
    CurrentBookmark: { LastModified: modified },
  };
  if (s.spentMinutes) result.Statistics.SpentReadingMinutes = s.spentMinutes;
  if (s.remainingMinutes) result.Statistics.RemainingTimeMinutes = s.remainingMinutes;
  if (s.percent != null) {
    result.CurrentBookmark.ProgressPercent = s.percent;
    result.CurrentBookmark.ContentSourceProgressPercent = s.sourcePercent ?? s.percent;
  }
  if (s.location && s.location.Value) result.CurrentBookmark.Location = s.location;
  return result;
}

async function putState(request, env, book, current) {
  let body;
  try { body = await request.json(); } catch { return json({ error: "Malformed request" }, 400); }
  const incoming = body && Array.isArray(body.ReadingStates) ? body.ReadingStates[0] : null;
  if (!incoming) return json({ error: "Malformed request data is missing 'ReadingStates' key" }, 400);
  const state = {};
  const result = { EntitlementId: book.id };
  if (incoming.CurrentBookmark) {
    const b = incoming.CurrentBookmark;
    state.percent = b.ProgressPercent != null ? clampPercent(b.ProgressPercent) : (current?.percent ?? 0);
    if (b.ContentSourceProgressPercent != null) state.sourcePercent = clampPercent(b.ContentSourceProgressPercent);
    state.location = b.Location || null;
    result.CurrentBookmarkResult = { Result: "Success" };
  }
  if (incoming.Statistics) {
    if (incoming.Statistics.SpentReadingMinutes != null) state.spentMinutes = parseInt(incoming.Statistics.SpentReadingMinutes, 10) || 0;
    if (incoming.Statistics.RemainingTimeMinutes != null) state.remainingMinutes = parseInt(incoming.Statistics.RemainingTimeMinutes, 10) || 0;
    result.StatisticsResult = { Result: "Success" };
  }
  if (incoming.StatusInfo && incoming.StatusInfo.Status) {
    if (!["ReadyToRead", "Reading", "Finished"].includes(incoming.StatusInfo.Status)) return json({ error: "Unknown status" }, 400);
    state.status = incoming.StatusInfo.Status;
    result.StatusInfoResult = { Result: "Success" };
  }
  state.by = "kobo";
  await library(env, "state", book.id, state);
  return json({ RequestResult: "Success", UpdateResults: [result] });
}

// Everything that isn't Folio's goes to the Kobo store as it came.
async function proxy(request, parts, url) {
  const headers = new Headers(request.headers);
  for (const name of [...headers.keys()]) {
    if (name === "host" || name.startsWith("cf-") || name.startsWith("x-forwarded") || name === "x-real-ip") headers.delete(name);
  }
  const init = { method: request.method, headers, redirect: "manual" };
  if (!["GET", "HEAD"].includes(request.method)) init.body = await request.clone().arrayBuffer();
  const response = await fetch(`${STORE}/${parts.join("/")}${url.search}`, init);
  const out = new Headers(response.headers);
  for (const name of ["connection", "content-encoding", "content-length", "transfer-encoding"]) out.delete(name);
  return new Response(response.body, { status: response.status, headers: out });
}

// MARK: - Helpers

function json(value, status = 200, headers = {}) {
  return new Response(JSON.stringify(value), {
    status, headers: { "content-type": "application/json; charset=utf-8", ...headers },
  });
}

function pick(object, keys) {
  const out = {};
  for (const key of keys) if (object && object[key] !== undefined) out[key] = object[key];
  return out;
}

function clampPercent(value) {
  const n = Number(value);
  return Number.isFinite(n) ? Math.max(0, Math.min(100, n)) : 0;
}

function randomToken() {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return btoa(String.fromCharCode(...bytes));
}
