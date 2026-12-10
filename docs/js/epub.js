// Reads an EPUB's own details (title, author, language, series, cover...)
// with JSZip, like LibraryStore's import on iOS.

const text = (el) => (el?.textContent || "").trim();

export async function readEPUB(blob) {
  const zip = await JSZip.loadAsync(blob);
  const container = await zip.file("META-INF/container.xml")?.async("string");
  if (!container) throw new Error("This isn't an EPUB (no container.xml).");
  const parser = new DOMParser();
  const c = parser.parseFromString(container, "application/xml");
  const opfPath = c.getElementsByTagNameNS("*", "rootfile")[0]?.getAttribute("full-path");
  const opfText = opfPath && await zip.file(opfPath)?.async("string");
  if (!opfText) throw new Error("This EPUB has no package file.");
  const opf = parser.parseFromString(opfText, "application/xml");
  const base = opfPath.includes("/") ? opfPath.slice(0, opfPath.lastIndexOf("/") + 1) : "";
  const tags = (root, name) => [...(root?.getElementsByTagNameNS("*", name) ?? [])];
  const meta = tags(opf, "metadata")[0];
  const metas = tags(meta, "meta");
  const dc = (name) => tags(meta, name);
  const metaNamed = (name) => metas.find((m) => m.getAttribute("name") === name)?.getAttribute("content")
    || metas.find((m) => m.getAttribute("property") === name)?.textContent?.trim();

  const title = text(dc("title")[0]) || "Untitled";
  const author = dc("creator").map(text).filter(Boolean).join(", ");
  const language = text(dc("language")[0]) || null;
  let isbn = null;
  for (const id of dc("identifier")) {
    const v = text(id).replace(/^urn:isbn:/i, "");
    const digits = v.replace(/[^0-9X]/gi, "");
    if (/^(97[89])?\d{9}[\dX]$/i.test(digits)) { isbn = digits.toUpperCase(); break; }
  }
  const series = metaNamed("calibre:series") || metaNamed("belongs-to-collection") || null;
  const seriesIndexRaw = metaNamed("calibre:series_index") || metaNamed("group-position");
  const seriesIndex = seriesIndexRaw ? parseFloat(seriesIndexRaw) || null : null;
  const summary = (text(dc("description")[0]) || "").replace(/<[^>]+>/g, " ").replace(/\s+\n/g, "\n").trim() || null;
  const publisher = text(dc("publisher")[0]) || null;
  const year = parseInt(text(dc("date")[0]).slice(0, 4), 10) || null;
  const genres = dc("subject").map(text).filter(Boolean);

  // Cover: EPUB 3 properties, EPUB 2 meta name=cover, then a guess by name.
  const items = tags(tags(opf, "manifest")[0], "item");
  const coverID = metas.find((m) => m.getAttribute("name") === "cover")?.getAttribute("content");
  let coverItem = items.find((i) => (i.getAttribute("properties") || "").split(" ").includes("cover-image"))
    || items.find((i) => i.getAttribute("id") === coverID)
    || items.find((i) => /image/.test(i.getAttribute("media-type") || "") && /cover/i.test(i.getAttribute("href") + i.getAttribute("id")));
  let cover = null;
  if (coverItem) {
    const href = decodeURIComponent(coverItem.getAttribute("href"));
    const f = zip.file(resolve(base, href));
    if (f) cover = new Blob([await f.async("uint8array")], { type: coverItem.getAttribute("media-type") || "image/jpeg" });
  }

  // Pages: about 1,500 characters of text a page, from the spine's documents.
  let chars = 0;
  const spineIDs = tags(tags(opf, "spine")[0], "itemref").map((r) => r.getAttribute("idref"));
  for (const id of spineIDs) {
    const it = items.find((i) => i.getAttribute("id") === id);
    const f = it && zip.file(resolve(base, decodeURIComponent(it.getAttribute("href"))));
    if (f) chars += ((await f.async("string")).replace(/<[^>]+>/g, "").replace(/\s+/g, " ").length);
  }
  const pages = chars ? Math.max(1, Math.round(chars / 1500)) : null;

  return { title, author, language, isbn, series, seriesIndex, summary, publisher, year, genres, cover, pages, chapters: spineIDs.length };
}

function resolve(base, href) {
  const parts = (base + href).split("/");
  const out = [];
  for (const p of parts) { if (p === "..") out.pop(); else if (p !== ".") out.push(p); }
  return out.join("/");
}

export function isZip(bytes) {
  return bytes[0] === 0x50 && bytes[1] === 0x4b;
}
