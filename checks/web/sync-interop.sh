#!/bin/bash
# Folio Sync interop: the iPhone/Mac code (CloudSyncCore.swift) and Folio Web
# open each other's sealed documents and file pieces. Needs macOS (CryptoKit),
# Node and Playwright's Chromium.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp "$ROOT/checks/web/sync-interop.swift" "$TMP/main.swift"
swiftc -O -o "$TMP/interop" "$ROOT/app/Core/CloudSyncCore.swift" "$TMP/main.swift"
"$TMP/interop" seal "$TMP/swift.txt"
python3 - "$TMP/emma.epub" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1], "w")
z.writestr("mimetype", "application/epub+zip")
z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
z.writestr("content.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Emma</dc:title><dc:creator>Jane Austen</dc:creator><dc:language>en</dc:language></metadata><manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c"/></spine></package>')
z.writestr("c.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Emma Woodhouse, handsome, clever, and rich.</p></body></html>')
z.close()
PY
(cd "$ROOT/checks/web" && node sync-interop.mjs "$ROOT/docs" "$TMP/swift.txt" "$TMP/web.txt" with-epub)
"$TMP/interop" open "$TMP/web.txt"
echo "Folio Sync interop passed"
