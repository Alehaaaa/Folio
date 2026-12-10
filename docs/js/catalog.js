// The book catalogue for Discover, search and book pages: Hardcover when a
// token is set (the same account as the apps), with Open Library and Google
// Books, which need no account.

import { getJSON } from "./net.js";
import { prefs } from "./db.js";
import { hardcoverRaw } from "./extensions.js";

const OL = "https://openlibrary.org";
const olCover = (id, size = "M") => (id ? `https://covers.openlibrary.org/b/id/${id}-${size}.jpg` : null);

/** A catalogue book: { key, title, author, cover, year, pages, source, olKey, hcID, isbn, summary, rating } */
function fromOLDoc(d) {
  return {
    key: "ol:" + d.key, olKey: d.key, title: d.title, author: (d.author_name || []).join(", "),
    cover: olCover(d.cover_i), year: d.first_publish_year || null, pages: d.number_of_pages_median || null,
    isbn: (d.isbn || [])[0] || null, rating: d.ratings_average || null, source: "Open Library",
    language: (d.language || [])[0] || null,
  };
}

export const hasHardcover = () => !!prefs.get("hardcover.token", "");

async function hc(query, variables = {}) {
  const text = await hardcoverRaw(query, variables);
  const j = JSON.parse(text);
  if (j.errors) throw new Error(j.errors[0]?.message || "Hardcover error");
  return j.data;
}

function fromHC(b) {
  if (!b) return null;
  const author = (b.cached_contributors || b.contributions || []).map((c) => c.author?.name || c.name).filter(Boolean).slice(0, 3).join(", ");
  return {
    key: "hc:" + b.id, hcID: b.id, title: b.title, author, cover: b.image?.url || b.cached_image?.url || null,
    year: b.release_year || null, pages: b.pages || null, rating: b.rating || null, summary: b.description || null,
    slug: b.slug, source: "Hardcover",
  };
}

export async function search(q) {
  q = q.trim();
  if (!q) return [];
  const tasks = [
    getJSON(`${OL}/search.json?q=${encodeURIComponent(q)}&limit=24&fields=key,title,author_name,cover_i,first_publish_year,number_of_pages_median,isbn,ratings_average,language`)
      .then((j) => (j.docs || []).map(fromOLDoc)).catch(() => []),
  ];
  if (hasHardcover()) {
    tasks.unshift(hc(`query S($q: String!) { search(query: $q, query_type: "Book", per_page: 20) { results } }`, { q })
      .then((d) => (d.search?.results?.hits || []).map((h) => {
        const x = h.document || {};
        return { key: "hc:" + x.id, hcID: Number(x.id), title: x.title, author: (x.author_names || []).join(", "), cover: x.image?.url || null,
          year: x.release_year || null, pages: x.pages || null, rating: x.rating || null, slug: x.slug, source: "Hardcover" };
      })).catch(() => []));
  }
  const lists = await Promise.all(tasks);
  const seen = new Set(), out = [];
  for (const list of lists) for (const b of list) {
    const k = (b.title + "|" + b.author).toLowerCase().replace(/[^\p{L}\p{N}|]/gu, "");
    if (!b.title || seen.has(k)) continue;
    seen.add(k); out.push(b);
  }
  return out;
}

/** Discover rows: [{ title, books }] */
export async function discoverRows() {
  const year = new Date().getFullYear();
  const rows = [
    ["Trending now", `${OL}/trending/daily.json?limit=24`, "works"],
    ["Popular this week", `${OL}/trending/weekly.json?limit=24`, "works"],
    ["New this year", `${OL}/search.json?q=first_publish_year:${year}&sort=readinglog&limit=24&fields=key,title,author_name,cover_i,first_publish_year,number_of_pages_median`, "docs"],
    ["Fantasy", `${OL}/subjects/fantasy.json?limit=24&sort=rating`, "subject"],
    ["Mystery & thrillers", `${OL}/subjects/thriller.json?limit=24`, "subject"],
    ["Science fiction", `${OL}/subjects/science_fiction.json?limit=24`, "subject"],
    ["Romance", `${OL}/subjects/romance.json?limit=24`, "subject"],
    ["Classics", `${OL}/subjects/classic_literature.json?limit=24`, "subject"],
  ];
  return Promise.all(rows.map(async ([title, url, kind]) => {
    try {
      const j = await getJSON(url);
      let books;
      if (kind === "subject") {
        books = (j.works || []).map((w) => ({ key: "ol:" + w.key, olKey: w.key, title: w.title, author: (w.authors || []).map((a) => a.name).join(", "),
          cover: olCover(w.cover_id), year: w.first_publish_year || null, source: "Open Library" }));
      } else {
        books = (j[kind] || []).map(fromOLDoc);
      }
      return { title, books: books.filter((b) => b.cover) };
    } catch { return { title, books: [] }; }
  }));
}

/** More about one catalogue book: description, pages, subjects. */
export async function details(b) {
  const out = { ...b };
  try {
    if (b.hcID && hasHardcover()) {
      const d = await hc(`query B($id: Int!) { books(where: {id: {_eq: $id}}) { id title description pages release_year rating slug cached_tags image { url } cached_contributors } }`, { id: b.hcID });
      const x = d.books?.[0];
      if (x) Object.assign(out, { summary: x.description, pages: x.pages, year: x.release_year, rating: x.rating, slug: x.slug,
        cover: x.image?.url || out.cover, genres: Object.values(x.cached_tags?.Genre || {}).map((t) => t.tag).slice(0, 6) });
    } else if (b.olKey) {
      const w = await getJSON(`${OL}${b.olKey}.json`);
      const desc = typeof w.description === "string" ? w.description : w.description?.value;
      Object.assign(out, { summary: desc || out.summary, genres: (w.subjects || []).slice(0, 6) });
      if (!out.cover && w.covers?.[0]) out.cover = olCover(w.covers[0]);
    }
  } catch (e) { console.warn("details", e); }
  if (!out.summary) {
    try {
      const q = `intitle:${b.title.split(":")[0]}${b.author ? " inauthor:" + b.author.split(",")[0].split(" ").pop() : ""}`;
      const g = await getJSON(`https://www.googleapis.com/books/v1/volumes?maxResults=3&q=${encodeURIComponent(q)}`);
      const v = (g.items || []).find((i) => i.volumeInfo?.description)?.volumeInfo;
      if (v) { out.summary = v.description; out.pages ||= v.pageCount || null; }
    } catch {}
  }
  if (out.cover) out.coverLarge = out.cover.replace(/-M\.jpg$/, "-L.jpg");
  return out;
}

/** Books by the same author, for the book page. */
export async function byAuthor(author, exceptTitle) {
  if (!author) return [];
  try {
    const j = await getJSON(`${OL}/search.json?author=${encodeURIComponent(author.split(",")[0])}&limit=20&sort=readinglog&fields=key,title,author_name,cover_i,first_publish_year`);
    const seen = new Set([String(exceptTitle).toLowerCase()]);
    return (j.docs || []).map(fromOLDoc).filter((b) => b.cover && !seen.has(b.title.toLowerCase()) && seen.add(b.title.toLowerCase()));
  } catch { return []; }
}
