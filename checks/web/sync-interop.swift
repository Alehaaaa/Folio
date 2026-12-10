// Folio Sync between the apps and Folio Web: the Swift side of the check.
//   seal <file>  writes a sealed document as the iPhone would
//   open <file>  opens a document Folio Web sealed and checks its fields
// Built with app/Core/CloudSyncCore.swift by checks/web/sync-interop.sh.
import Foundation

let code = "WEBCHECK2345ABCD"
let args = CommandLine.arguments
let path = args[2]
let t0 = Date(timeIntervalSince1970: 1_800_000_000.123)

if args[1] == "seal" {
    var meta = CloudSyncMeta(title: "Dune", author: "Frank Herbert", summary: "Spice.", publisher: nil, language: "en",
                             isbn: nil, series: "Dune", seriesIndex: 1, year: 1965, pages: 600, genres: ["SF"],
                             cover: "https://example.com/dune.jpg", editedAt: t0)
    meta.hardcoverBookID = 312460
    var record = CloudSyncRecord(keys: ["hc:312460", "t:herbertdune"], title: "Dune", author: "Frank Herbert",
                                 progress: 0.42, chapter: 7, fraction: 0.25, pdfPage: 0, status: "reading",
                                 finishedAt: nil, lastOpenedAt: t0, collections: ["Favourites"], updatedAt: t0)
    record.format = "epub"
    record.meta = meta
    var doc = CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: t0, books: [record])
    doc.values = ["nook": CloudSyncValue(json: #"{"hidden":{},"order":["hc-312460"],"pinned":[]}"#, updatedAt: t0)]
    doc.wants = ["t:austenemma"]
    doc.files = ["t:herbertdune": CloudSyncFile(chunks: 2, size: 200_000, sha: "abc", fileName: "Dune.epub", offeredAt: t0)]
    doc.removed = ["t:oldbook": t0]
    var channel = CloudSyncChannel()
    channel.devices["PHONE-ID"] = doc
    try CloudSyncBox.seal(channel, code: code).write(toFile: path, atomically: true, encoding: .utf8)
    // A file piece, as the app uploads one.
    try CloudSyncBox.sealData(Data("hello piece".utf8), code: code).write(toFile: path + ".piece", atomically: true, encoding: .utf8)
    print("sealed slot \(CloudSyncBox.slot(for: code))")
} else {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    let channel = try CloudSyncBox.open(text, code: code)
    guard let web = channel.devices.values.first(where: { $0.platform == "web" }) else { fatalError("FAIL no web device in the document") }
    guard let b = web.books.first(where: { $0.keys.contains("t:austenemma") }) else { fatalError("FAIL web book missing: \(web.books.map(\.keys))") }
    print("web device:", web.deviceName, "books:", web.books.count, "values:", (web.values ?? [:]).keys.sorted())
    print("record:", b.title, b.author, b.progress, b.chapter, b.fraction, b.status, b.updatedAt)
    guard b.status == "reading", b.chapter == 3, abs(b.fraction - 0.5) < 0.0001 else { fatalError("FAIL record fields") }
    guard web.values?["readerLook"] != nil else { fatalError("FAIL readerLook value missing") }
    let piece = try CloudSyncBox.openData(try String(contentsOfFile: path + ".piece", encoding: .utf8), code: code)
    guard String(decoding: piece, as: UTF8.self) == "piece from the web" else { fatalError("FAIL file piece") }
    print("ok   Swift opened Folio Web's document and file piece")
}
