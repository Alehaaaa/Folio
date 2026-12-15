#!/bin/bash
# The production OPF editor and package reader, fed a tiny offline EPUB 2 and 3.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
python3 - "$tmp/main.swift" <<'PY'
from pathlib import Path
import sys
src=Path("app/Core/EPUB.swift").read_text()
models=src[src.index("struct TOCEntry:"):src.index("#if os(iOS)\n/// Readium")]
parser=src[src.index("private extension XMLNode"):src.index("// MARK: - Turning other formats")]
enrich=Path("app/Core/EPUBHardcoverEnricher.swift").read_text()
target=Path(sys.argv[1])
stubs='''
struct HCBook { var id: Int; var title = ""; var authors = ""; var description: String?; var year: Int? }
enum BookAutoMatch { static func isbn(in value: String) -> String? { nil } }
extension String {
    var plainText: String { self }
    var decodingHTMLEntities: String { self }
}
'''
target.write_text("import Foundation\n#if canImport(FoundationXML)\nimport FoundationXML\n#endif\n"+stubs+models+parser+enrich+'''
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
func run(_ program: String, _ args: [String], in directory: URL) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: program)
    task.currentDirectoryURL = directory
    task.arguments = args
    try task.run()
    task.waitUntilExit()
    precondition(task.terminationStatus == 0)
}
for version in ["2.0", "3.0"] {
    let root = dir.appendingPathComponent(version)
    let fm = FileManager.default
    try fm.createDirectory(at: root.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
    try """
    <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
    """.write(to: root.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
    let property = version == "3.0" ? "properties='cover-image'" : ""
    try """
    <package version="\\(version)" xmlns="http://www.idpf.org/2007/opf" unique-identifier="id">
      <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:folio:test</dc:identifier><dc:title>Title</dc:title><dc:creator>Writer</dc:creator><dc:language>es</dc:language><meta name="cover" content="old"/></metadata>
      <manifest><item id="chapter" href="chapter.xhtml" media-type="application/xhtml+xml"/><item id="old" href="cover.png" media-type="image/png" \\(property)/></manifest>
      <spine><itemref idref="chapter"/></spine>
    </package>
    """.write(to: root.appendingPathComponent("book.opf"), atomically: true, encoding: .utf8)
    try "<html xmlns='http://www.w3.org/1999/xhtml'><body>Test</body></html>".write(to: root.appendingPathComponent("chapter.xhtml"), atomically: true, encoding: .utf8)
    let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aXioAAAAASUVORK5CYII=")!
    let old = try Data(contentsOf: root.appendingPathComponent("book.opf"))
    do {
        try EPUBHardcoverEnricher.apply(in: root, book: HCBook(id: 77), coverData: Data([0]))
        fatalError("Bad cover should fail")
    } catch {}
    let unchanged = try Data(contentsOf: root.appendingPathComponent("book.opf"))
    precondition(unchanged == old)
    try EPUBHardcoverEnricher.apply(in: root, book: HCBook(id: 77), coverData: png)
    // Verify the manifest and image still agree after a portable EPUB round trip.
    try "application/epub+zip".write(to: root.appendingPathComponent("mimetype"), atomically: true, encoding: .utf8)
    let archive = dir.appendingPathComponent(version + ".epub")
    try run("/usr/bin/zip", ["-q", "-X", "-0", archive.path, "mimetype"], in: root)
    try run("/usr/bin/zip", ["-q", "-X", "-r", "-9", archive.path, "META-INF", "book.opf", "chapter.xhtml", "folio-hardcover-77-cover.png"], in: root)
    let roundtrip = dir.appendingPathComponent(version + "-unpacked")
    try run("/usr/bin/unzip", ["-q", archive.path, "-d", roundtrip.path], in: dir)
    let parsed = try EPUBPackage.load(root: roundtrip)
    precondition(parsed.title == "Title" && parsed.author == "Writer" && parsed.language == "es")
    precondition(parsed.content.chapters.count == 1)
    precondition(parsed.coverURL?.lastPathComponent == "folio-hardcover-77-cover.png")
    let actual = try Data(contentsOf: parsed.coverURL!)
    precondition(actual == png)
    print("PASS: EPUB \\(version) points at the replacement cover and retains title, author, language and spine")
}
''')
PY
swiftc -module-cache-path "$tmp/clang" "$tmp/main.swift" -o "$tmp/test"
"$tmp/test" "$tmp"
