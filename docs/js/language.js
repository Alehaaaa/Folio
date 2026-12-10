// Book languages, as BookLanguage in app/Core/BookAutoMatch.swift: the
// reading language (Settings, else the browser's), names shown in your own
// language, and the title a book has in that language (Hardcover editions,
// else Open Library editions), so downloads look for the right edition.

import { prefs } from "./db.js";
import { getJSON } from "./net.js";
import { hardcoverRaw } from "./extensions.js";

export const COMMON = ["en", "es", "fr", "de", "it", "pt", "ca", "nl", "sv", "no", "da", "fi", "pl",
  "cs", "ru", "uk", "tr", "el", "ja", "zh", "ko", "ar", "he", "hi"];

// ISO 639-2 (bibliographic and terminology) codes, as catalogues write them.
const ALPHA3 = { en: ["eng"], es: ["spa"], fr: ["fre", "fra"], de: ["ger", "deu"], it: ["ita"], pt: ["por"], ca: ["cat"],
  nl: ["dut", "nld"], sv: ["swe"], no: ["nor", "nob", "nno"], da: ["dan"], fi: ["fin"], pl: ["pol"], cs: ["cze", "ces"],
  ru: ["rus"], uk: ["ukr"], tr: ["tur"], el: ["gre", "ell"], ja: ["jpn"], zh: ["chi", "zho"], ko: ["kor"], ar: ["ara"],
  he: ["heb"], hi: ["hin"], eu: ["baq", "eus"], gl: ["glg"], ro: ["rum", "ron"], hu: ["hun"] };

let names = null;
function nameTable() {
  if (names) return names;
  names = {};
  for (const [c, list] of Object.entries(ALPHA3)) for (const a of list) names[a] = c;
  const letters = "abcdefghijklmnopqrstuvwxyz";
  const en = new Intl.DisplayNames(["en"], { type: "language", fallback: "none" });
  for (const a of letters) for (const b of letters) {
    const c = a + b;
    let n; try { n = en.of(c); } catch { continue; }
    if (!n) continue;
    names[n.toLowerCase()] ||= c;
    try { const own = new Intl.DisplayNames([c], { type: "language", fallback: "none" }).of(c); if (own) names[own.toLowerCase()] ||= c; } catch {}
  }
  return names;
}

/** "Spanish", "spa", "es-ES", "Español" → "es"; null when unclear. */
export function code(value) {
  if (value == null) return null;
  let t = String(value).trim().toLowerCase();
  if (t.startsWith("/languages/")) t = t.slice(11);
  if (t.includes(";")) t = t.split(";")[0].trim(); // "Spanish; Castilian"
  if (!t || /[,/]/.test(t) || ["und", "mul", "unknown", "none", "n/a", "-"].includes(t)) return null;
  const table = nameTable();
  if (table[t]) return table[t];
  const primary = t.replace(/_/g, "-").split("-")[0];
  if (!/^[a-z]{2,3}$/.test(primary)) return null;
  return table[primary] || (primary.length === 2 ? primary : null);
}

export const browserLanguage = () => code(navigator.language) || "en";
/** The language downloads and book pages use: Settings, else the browser's. */
export const readingLanguage = () => code(prefs.get("bookLanguage", "")) || browserLanguage();

/** "Español" style names, in the browser's language. */
export function displayName(c) {
  try {
    const n = new Intl.DisplayNames([navigator.language || "en"], { type: "language" }).of(c);
    return n ? n.charAt(0).toLocaleUpperCase() + n.slice(1) : c;
  } catch { return c; }
}

/** true / false when the copy's language is known, null when it isn't. */
export function matches(value, expected) {
  const c = code(value);
  if (!c || !expected) return null;
  return c === expected;
}

// ---------- The title in a language ----------

const cache = new Map();
let hcLanguages = null;

async function hardcoverTitle(hcID, lang) {
  if (!prefs.get("hardcover.token", "")) return null;
  if (!hcLanguages) {
    const j = JSON.parse(await hardcoverRaw("query { languages { language } }"));
    hcLanguages = (j.data?.languages || []).map((l) => l.language).filter(Boolean);
  }
  const wanted = hcLanguages.filter((n) => code(n) === lang);
  if (!wanted.length) return null;
  const j = JSON.parse(await hardcoverRaw(`query T($id: Int!, $names: [String!]!) { books(where: {id: {_eq: $id}}) {
    editions(where: {language: {language: {_in: $names}}}, order_by: [{users_count: desc}, {id: asc}], limit: 20) { title } } }`, { id: hcID, names: wanted }));
  return (j.data?.books?.[0]?.editions || []).map((e) => e.title).find(Boolean) || null;
}

async function openLibraryTitle(olKey, lang) {
  const work = String(olKey).replace(/^\/?works\//, "").replace(/^\//, "");
  const j = await getJSON(`https://openlibrary.org/works/${work}/editions.json?limit=200`);
  const counts = new Map();
  for (const e of j.entries || []) {
    if (!(e.languages || []).some((l) => code(l.key) === lang) || !e.title) continue;
    counts.set(e.title, (counts.get(e.title) || 0) + 1);
  }
  return [...counts].sort((a, b) => b[1] - a[1])[0]?.[0] || null;
}

/** The book's title in a language, or null when no edition in it is known. */
export async function titleIn(book, lang) {
  if (!lang) return null;
  const key = `${book.hcID || book.olKey || book.title}|${lang}`;
  if (cache.has(key)) return cache.get(key);
  let t = null;
  try { if (book.hcID) t = await hardcoverTitle(book.hcID, lang); } catch {}
  try { if (!t && book.olKey) t = await openLibraryTitle(book.olKey, lang); } catch {}
  cache.set(key, t);
  return t;
}
