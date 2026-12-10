// Many EPUBs (converters, "index_split_003.html") cut the text into small
// files at arbitrary points, even mid-sentence. A reader starts every file
// on a new page, so a page ends half-empty and the next one starts with a
// stray indent. Before reading, files that continue one another are joined
// into one (in memory: the stored file stays the same, so sync and the
// other devices see the same book), and a sentence cut in two is rejoined.
//
// Each original file's content keeps a wrapper <div id="folio-part-N">, so a
// position is still told as the original spine index the apps use.

const TERMINAL = /[.!?…"”»’'）)\]*]\s*$/u;
const HEADING = /^h[1-6]$/i;
const SPLIT_NAME = /(_split_|split_)\d+/i;

const parse = (text) => {
  let doc = new DOMParser().parseFromString(text, "application/xhtml+xml");
  if (doc.getElementsByTagName("parsererror").length) doc = new DOMParser().parseFromString(text, "text/html");
  return doc;
};
const dirOf = (p) => (p.includes("/") ? p.slice(0, p.lastIndexOf("/") + 1) : "");
function resolve(base, rel) {
  const parts = (dirOf(base) + rel).split("/");
  const out = [];
  for (const x of parts) { if (x === "..") out.pop(); else if (x !== ".") out.push(x); }
  return out.join("/");
}
function relative(fromFile, target) {
  const from = dirOf(fromFile).split("/").filter(Boolean), to = target.split("/");
  let i = 0;
  while (i < from.length && i < to.length - 1 && from[i] === to[i]) i++;
  return "../".repeat(from.length - i) + to.slice(i).join("/");
}
const textOf = (el) => (el?.textContent || "").replace(/\s+/g, " ").trim();
const bodyOf = (doc) => doc.body || doc.getElementsByTagName("body")[0];

/** The first element with text in it, skipping wrappers. */
function firstBlock(el) {
  for (const c of el.children) { if (!textOf(c)) continue; return c.children.length && !/^p$/i.test(c.localName) && !HEADING.test(c.localName) ? firstBlock(c) : c; }
  return null;
}
function lastBlock(el) {
  for (const c of [...el.children].reverse()) { if (!textOf(c)) continue; return c.children.length && !/^p$/i.test(c.localName) ? lastBlock(c) : c; }
  return null;
}

/** Joins split files. Returns null when the book has none, else { buffer, parts } where
 * parts[mergedIndex] = [original spine indices]. */
export async function joinSplits(buffer) {
  const zip = await JSZip.loadAsync(buffer);
  const container = await zip.file("META-INF/container.xml")?.async("string");
  const opfPath = container && /full-path="([^"]+)"/.exec(container)?.[1];
  const opfText = opfPath && await zip.file(opfPath)?.async("string");
  if (!opfText) return null;
  const opf = new DOMParser().parseFromString(opfText, "application/xml");
  const byTag = (root, name) => [...root.getElementsByTagNameNS("*", name)];
  const manifest = new Map(byTag(opf, "item").map((i) => [i.getAttribute("id"), { href: resolve(opfPath, decodeURIComponent(i.getAttribute("href") || "")), type: i.getAttribute("media-type") || "", props: i.getAttribute("properties") || "" }]));
  const refs = byTag(opf, "itemref");
  const spine = [];
  for (const ref of refs) {
    const it = manifest.get(ref.getAttribute("idref"));
    if (!it || !/x?html/.test(it.type)) { spine.push(null); continue; }
    const text = await zip.file(it.href)?.async("string");
    spine.push(text == null ? null : { ref, path: it.href, text, doc: parse(text) });
  }

  // Which files continue the one before.
  const continues = spine.map((s, i) => {
    const prev = spine[i - 1];
    if (!s || !prev || prev.ref.getAttribute("linear") === "no" || s.ref.getAttribute("linear") === "no") return false;
    const pb = bodyOf(prev.doc), nb = bodyOf(s.doc);
    if (!pb || !nb) return false;
    const pt = textOf(pb), nt = textOf(nb);
    if (!pt || !nt || pt.length < 400) return false;
    const first = firstBlock(nb);
    if (!first || HEADING.test(first.localName) || /chapter|title|heading/i.test(first.getAttribute("class") || "")) return false;
    const midSentence = !TERMINAL.test(pt) || /^\p{Ll}/u.test(nt);
    return midSentence || (SPLIT_NAME.test(prev.path) && SPLIT_NAME.test(s.path));
  });
  if (!continues.some(Boolean)) return null;

  // Groups of original spine indices; the first file of each group holds them all.
  const groups = [];
  spine.forEach((s, i) => { if (continues[i]) groups[groups.length - 1].push(i); else groups.push([i]); });
  const movedTo = new Map(); // merged-away path → { path, part }

  for (const g of groups) {
    if (g.length < 2) continue;
    const head = spine[g[0]], doc = head.doc, body = bodyOf(doc);
    const wrap = (i, nodes) => {
      const div = doc.createElementNS(body.namespaceURI || "http://www.w3.org/1999/xhtml", "div");
      div.setAttribute("id", "folio-part-" + i); div.setAttribute("data-folio-part", String(i));
      for (const n of nodes) div.appendChild(n);
      return div;
    };
    body.appendChild(wrap(g[0], [...body.childNodes]));
    const heads = new Set([...doc.querySelectorAll("link[href], style")].map((n) => n.getAttribute("href") || n.textContent));
    for (const i of g.slice(1)) {
      const s = spine[i], sb = bodyOf(s.doc);
      for (const n of s.doc.querySelectorAll("head link[rel~=stylesheet], head style")) {
        const key = n.getAttribute("href") || n.textContent;
        if (heads.has(key)) continue;
        heads.add(key);
        const c = doc.importNode(n, true);
        if (c.getAttribute("href")) c.setAttribute("href", relative(head.path, resolve(s.path, c.getAttribute("href"))));
        (doc.head || doc.getElementsByTagName("head")[0])?.appendChild(c);
      }
      const nodes = [...sb.childNodes].map((n) => doc.importNode(n, true));
      // Relative links inside the moved file now count from the head file.
      for (const n of nodes) if (n.querySelectorAll) for (const el of [n, ...n.querySelectorAll("[src], [href]")]) {
        for (const attr of ["src", "href"]) {
          const v = el.getAttribute?.(attr);
          if (!v || /^[a-z]+:|^#|^\//i.test(v)) continue;
          const [file, frag] = v.split("#");
          el.setAttribute(attr, relative(head.path, resolve(s.path, decodeURIComponent(file))) + (frag != null ? "#" + frag : ""));
        }
      }
      const part = wrap(i, nodes);
      // A sentence cut in two becomes one paragraph again.
      // The moved words keep their part in a span, so positions stay exact.
      const a = lastBlock(body), bEl = firstBlock(part);
      if (a && bEl && /^p$/i.test(a.localName) && /^p$/i.test(bEl.localName) && (!TERMINAL.test(textOf(a)) || /^\p{Ll}/u.test(textOf(bEl)))) {
        const tail = a.textContent, lead = bEl.textContent;
        if (!/[\s\-‐]$/.test(tail) && !/^[\s,.;:!?)]/.test(lead)) a.appendChild(doc.createTextNode(" "));
        const span = doc.createElementNS(body.namespaceURI || "http://www.w3.org/1999/xhtml", "span");
        span.setAttribute("data-folio-part", String(i));
        while (bEl.firstChild) span.appendChild(bEl.firstChild);
        a.appendChild(span);
        bEl.remove();
      }
      body.appendChild(part);
      movedTo.set(s.path, { path: head.path, part: i });
      s.ref.parentNode.removeChild(s.ref);
    }
  }

  // Links anywhere that point at a merged-away file now point into its group.
  const fix = (fromPath, v) => {
    if (!v || /^[a-z]+:|^#/i.test(v)) return null;
    const [file, frag] = v.split("#");
    const target = movedTo.get(resolve(fromPath, decodeURIComponent(file)));
    if (!target) return null;
    return relative(fromPath, target.path) + "#" + (frag || "folio-part-" + target.part);
  };
  const rewrite = (doc, fromPath) => {
    let changed = false;
    for (const el of doc.querySelectorAll("[href], [src]")) for (const attr of ["href", "src"]) {
      const nv = fix(fromPath, el.getAttribute(attr));
      if (nv) { el.setAttribute(attr, nv); changed = true; }
    }
    return changed;
  };
  const serialize = (doc, original) => {
    const out = new XMLSerializer().serializeToString(doc);
    const decl = /^<\?xml[^>]*\?>/.exec(original)?.[0];
    return decl && !out.startsWith("<?xml") ? decl + "\n" + out : out;
  };
  for (const g of groups) {
    const s = spine[g[0]];
    if (!s) continue;
    const changed = rewrite(s.doc, s.path);
    if (g.length > 1 || changed) zip.file(s.path, serialize(s.doc, s.text));
  }
  for (const [, it] of manifest) {
    if (/ncx/.test(it.type) || it.props.split(" ").includes("nav")) {
      const text = await zip.file(it.href)?.async("string");
      if (!text) continue;
      const doc = new DOMParser().parseFromString(text, "application/xml");
      if (doc.getElementsByTagName("parsererror").length) continue;
      if (rewrite(doc, it.href)) zip.file(it.href, serialize(doc, text));
    }
  }
  zip.file(opfPath, new XMLSerializer().serializeToString(opf));
  const parts = groups.filter((g) => spine[g[0]] !== undefined).map((g) => g);
  return { buffer: await zip.generateAsync({ type: "arraybuffer" }), parts };
}
