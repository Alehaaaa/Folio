// The Downloads queue: find a book's copies in the enabled sources, pick the
// best (exact title and author, EPUB first, source order), fetch the file
// and import it. Mirrors ExtensionStore.findCopies and download on iOS.

import { prefs, emit } from "./db.js";
import { extStore, ordered, isEnabled, invoke, normalizeResult, supportsLanguage, configFor } from "./extensions.js";
import { getBytes } from "./net.js";
import { matchKey, importEPUB, update } from "./library.js";
import { isZip } from "./epub.js";

export const queue = {
  jobs: prefs.get("downloads.jobs", []),
};
const persist = () => { prefs.set("downloads.jobs", queue.jobs.slice(0, 60)); emit("downloads"); };
// A job left half-way by a closed tab starts again.
for (const j of queue.jobs) if (!["done", "failed", "cancelled"].includes(j.state)) { j.state = "queued"; j.status = "Waiting"; }

const simpleTitle = (t) => String(t || "").split(":")[0].split(";")[0].toLowerCase().normalize("NFD").replace(/\p{M}/gu, "").replace(/[^\p{L}\p{N}]/gu, "");

/** Every enabled source's matching copies, best first. events(name, {log|status}) */
export async function findCopies(title, author, language, events = () => {}) {
  const wanted = matchKey(author, title);
  const wantedTitle = simpleTitle(title);
  const lastName = (String(author || "").split(/,|&| and /)[0].trim().split(" ").pop() || "").toLowerCase();
  const shortTitle = String(title).split(":")[0];
  const query = `${shortTitle} ${lastName}`.trim();
  const sources = ordered("source").filter((e) => isEnabled(e.id) && e.manifest.canSearch && supportsLanguage(e.manifest, language)
    && !(e.manifest.settings.some((s) => s.kind === "list") && !Object.values(configFor(e.id)).some((v) => String(v).trim())));
  const copies = [], problems = [], searched = [];
  await Promise.all(sources.map(async (e, index) => {
    const name = e.manifest.name;
    events(name, { status: "Searching " + name + "…" });
    try {
      const raw = await invoke(e.id, "search", [query, 0, language || "", title, author], {
        log: (m) => events(name, { log: m }), status: (m) => events(name, { status: m }),
      });
      searched.push(name);
      let kept = 0;
      for (const d of raw || []) {
        const r = normalizeResult(d, name);
        if (!r || !preferred(r)) continue;
        const rAuthor = r.authors.join(", ");
        const exact = matchKey(rAuthor, r.title) === wanted;
        const st = simpleTitle(r.title);
        const close = st.startsWith(wantedTitle) || wantedTitle.startsWith(st);
        const authorOK = !lastName || rAuthor.toLowerCase().includes(lastName);
        if (exact || (close && authorOK)) { copies.push({ sourceID: e.id, sourceName: name, index, result: r, exact }); kept++; }
      }
      events(name, { log: kept ? `${kept} matching listing(s)` : `Not found (${(raw || []).length} unrelated result(s))` });
    } catch (err) {
      const msg = String(err?.message || err).replace(/^(Error: )+/, "");
      problems.push(`${name}: ${msg}`);
      events(name, { log: "Search failed: " + msg });
    }
  }));
  const rank = { epub: 0, pdf: 1, cbz: 2, txt: 3 };
  copies.sort((a, b) => (b.exact - a.exact) || ((rank[preferred(a.result).format] ?? 9) - (rank[preferred(b.result).format] ?? 9))
    || (a.sourceID === b.sourceID && a.result.downloadCount != null && b.result.downloadCount != null ? b.result.downloadCount - a.result.downloadCount : 0)
    || a.index - b.index);
  return { copies, problems, searched };
}

export function preferred(r) {
  for (const f of ["epub", "pdf", "cbz", "txt", "md", "rtf", "html"]) { const d = r.downloads.find((x) => x.format === f); if (d) return d; }
  return null;
}

/** Downloads one result from a source and imports it. Returns the book. */
export async function downloadResult(result, sourceID, events = () => {}, extra = {}) {
  const e = extStore.installed.get(sourceID);
  const d = preferred(result);
  if (!e || !d) throw new Error("No format Folio can read.");
  if (d.format !== "epub") throw new Error(`Only EPUBs can be read in the browser for now (this copy is ${d.format.toUpperCase()}).`);
  const candidates = result.downloads.filter((x) => x.format === d.format);
  let last = new Error("No download link.");
  for (const [i, c] of candidates.entries()) {
    try {
      let url = c.url;
      if (e.manifest.canPrepareDownload) {
        events({ status: `Preparing free download · link ${i + 1} of ${candidates.length}` });
        const resolved = await invoke(sourceID, "prepareDownload", [c.url], { log: (m) => events({ log: m }), status: (m) => events({ status: m }) });
        if (!resolved || !/^https:\/\//i.test(String(resolved))) throw new Error("The extension could not resolve this landing page into a file URL.");
        url = String(resolved);
      }
      const host = new URL(url).host;
      events({ status: `Downloading EPUB from ${host}…` });
      const bytes = await getBytes(url, { timeout: 180 }, (got, total) => events({ progress: total ? got / total : null, got }));
      if (!isZip(bytes)) {
        const head = new TextDecoder().decode(bytes.slice(0, 400));
        throw new Error(/<html|<!doctype/i.test(head) ? "The source returned a web page instead of an EPUB. A free partner countdown or verification may still be required." : "That file isn't an EPUB.");
      }
      events({ status: "Importing…" });
      const name = (result.title + (result.authors[0] ? " - " + result.authors[0] : "")).replace(/[\\/:*?"<>|]/g, " ") + ".epub";
      const b = await importEPUB(new Blob([bytes], { type: "application/epub+zip" }), { fileName: name, quiet: true });
      // An EPUB without its own title or author takes the listing's.
      const named = { ...extra };
      if (!b.title || b.title === "Untitled") named.title = result.title;
      if (!b.author && result.authors.length) named.author = result.authors.join(", ");
      if (Object.keys(named).length) await update(b.id, (x) => Object.assign(x, named));
      return b;
    } catch (err) {
      last = err;
      events({ log: `Link ${i + 1}: ${err.message || err}` });
    }
  }
  throw last;
}

// ---------- Jobs ----------

let running = false;

/** Adds a book to the queue: Folio finds a copy and downloads it. */
export function enqueue({ title, author, language, cover, hardcoverBookID }) {
  const job = { id: crypto.randomUUID(), title, author, language: language || prefs.get("bookLanguage", "") || null, cover,
    hardcoverBookID, state: "queued", status: "Waiting", log: [], createdAt: Date.now() };
  queue.jobs.unshift(job);
  persist();
  run();
  return job;
}

/** Downloads a copy the person picked in Find Source. */
export function enqueuePicked(result, sourceID, extra = {}) {
  const job = { id: crypto.randomUUID(), title: result.title, author: result.authors.join(", "), cover: result.cover,
    state: "queued", status: "Waiting", log: [], createdAt: Date.now(), picked: { result, sourceID }, extra };
  queue.jobs.unshift(job);
  persist();
  run();
  return job;
}

export function cancel(id) {
  const j = queue.jobs.find((x) => x.id === id);
  if (j && !["done", "failed"].includes(j.state)) { j.state = "cancelled"; j.status = "Cancelled"; persist(); }
}
export function retry(id) {
  const j = queue.jobs.find((x) => x.id === id);
  if (j) { j.state = "queued"; j.status = "Waiting"; j.log = []; persist(); run(); }
}
export function dismiss(id) { queue.jobs = queue.jobs.filter((x) => x.id !== id); persist(); }
export function clearFinished() { queue.jobs = queue.jobs.filter((x) => !["done", "failed", "cancelled"].includes(x.state)); persist(); }

const log = (job, m) => { job.log.push(`${new Date().toLocaleTimeString()}  ${m}`); if (job.log.length > 120) job.log.shift(); };

export async function run() {
  if (running) return;
  running = true;
  try {
    for (;;) {
      const job = queue.jobs.slice().reverse().find((j) => j.state === "queued");
      if (!job) break;
      await runJob(job);
    }
  } finally { running = false; }
}

async function runJob(job) {
  const cancelled = () => job.state === "cancelled";
  const set = (state, status) => { if (!cancelled()) { job.state = state; job.status = status; persist(); } };
  try {
    if (!extStore.installed.size) throw new Error("No sources yet. Turn some on in Settings › Extensions.");
    let picks;
    if (job.picked) {
      picks = [{ result: job.picked.result, sourceID: job.picked.sourceID, sourceName: extStore.installed.get(job.picked.sourceID)?.manifest.name }];
    } else {
      set("searching", "Searching your sources…");
      const { copies, problems, searched } = await findCopies(job.title, job.author, job.language, (name, ev) => {
        if (ev.log) log(job, `${name}: ${ev.log}`);
        if (ev.status) { job.status = ev.status; persist(); }
      });
      if (cancelled()) return;
      if (!copies.length) {
        throw new Error(problems.length && !searched.length ? problems.join(" · ") : `No source has an EPUB of this book (${searched.join(", ") || "no sources answered"}).`);
      }
      picks = copies.filter((c) => preferred(c.result).format === "epub");
      if (!picks.length) throw new Error("Only PDF or other formats were found; the browser reader opens EPUBs.");
    }
    for (const c of picks.slice(0, 6)) {
      if (cancelled()) return;
      set("downloading", `Downloading from ${c.sourceName}…`);
      log(job, `Trying ${c.sourceName}: ${c.result.title}`);
      try {
        const extra = { ...(job.extra || {}) };
        if (job.hardcoverBookID) extra.hardcoverBookID = job.hardcoverBookID;
        const b = await downloadResult(c.result, c.sourceID, (ev) => {
          if (cancelled()) return;
          if (ev.log) log(job, `${c.sourceName}: ${ev.log}`);
          if (ev.status) job.status = ev.status;
          if (ev.progress != null) job.progress = ev.progress;
          persist();
        }, extra);
        job.bookID = b.id; job.progress = 1;
        set("done", "In your library");
        emit("imported", b);
        return;
      } catch (e) {
        log(job, `${c.sourceName}: ${e.message || e}`);
        job.lastError = String(e.message || e);
      }
    }
    throw new Error(job.lastError || "Every copy failed.");
  } catch (e) {
    if (cancelled()) return;
    log(job, "Failed: " + (e.message || e));
    set("failed", String(e.message || e));
  }
}
