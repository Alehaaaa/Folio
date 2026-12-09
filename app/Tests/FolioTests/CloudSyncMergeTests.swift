// Ported from checks/test-cloud-sync.swift; run with `swift test` in app/.
import Foundation
import Testing
@testable import Folio

@Suite("Folio Sync merge rules") struct CloudSyncMergeTests {
    @Test func mergeRules() {
        func check(_ ok: Bool, _ what: String) { #expect(ok, Comment(rawValue: what)) }
        func rec(_ keys: [String], progress: Double, status: String = "reading", opened: Date? = nil, updated: Date = .distantPast, collections: [String] = []) -> CloudSyncRecord {
            CloudSyncRecord(keys: keys, title: "T", author: "A", progress: progress, chapter: Int(progress * 10), fraction: 0.5, pdfPage: 0,
                            status: status, finishedAt: nil, lastOpenedAt: opened, collections: collections, updatedAt: updated)
        }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let mac = UUID(), phone = UUID()

        // First sight: a book is as old as its last opening.
        var state = CloudSyncState()
        var local = CloudSyncMerge.stamp([(mac, rec(["hc:1", "t:a"], progress: 0.3, opened: t0))], state: &state, now: t0.addingTimeInterval(500))
        check(local[mac]?.updatedAt == t0, "unseen book is stamped with its last-opened time")

        // No change: the stamp stays.
        local = CloudSyncMerge.stamp([(mac, rec(["hc:1", "t:a"], progress: 0.3, opened: t0))], state: &state, now: t0.addingTimeInterval(900))
        check(local[mac]?.updatedAt == t0, "unchanged book keeps its stamp")

        // A change is stamped when noticed.
        let later = t0.addingTimeInterval(1000)
        local = CloudSyncMerge.stamp([(mac, rec(["hc:1", "t:a"], progress: 0.4, opened: t0))], state: &state, now: later)
        check(local[mac]?.updatedAt == later, "changed book is stamped now")

        // A newer entry from another device applies; an older one doesn't.
        let newer = CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later,
            books: [rec(["t:a"], progress: 0.7, opened: later.addingTimeInterval(50), updated: later.addingTimeInterval(60))])
        var incoming = CloudSyncMerge.incoming(local: local, peers: [newer])
        check(incoming[mac]?.record?.progress == 0.7, "newer progress from another device applies (matched by title key)")

        let older = CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later,
            books: [rec(["hc:1"], progress: 0.1, updated: t0)])
        incoming = CloudSyncMerge.incoming(local: local, peers: [older])
        check(incoming[mac] == nil, "older progress from another device is ignored")

        // A book open in the reader isn't moved.
        incoming = CloudSyncMerge.incoming(local: local, peers: [newer], skipping: [mac])
        check(incoming[mac] == nil, "open book is skipped")

        // Same values, newer time: nothing to apply.
        let same = CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later,
            books: [rec(["hc:1"], progress: 0.4, opened: t0, updated: later.addingTimeInterval(99))])
        incoming = CloudSyncMerge.incoming(local: local, peers: [same])
        check(incoming[mac] == nil, "identical state is not re-applied")

        // Newest among several devices wins.
        let ipad = CloudSyncDeviceDoc(deviceName: "iPad", platform: "ipad", savedAt: later,
            books: [rec(["hc:1"], progress: 0.9, updated: later.addingTimeInterval(120))])
        incoming = CloudSyncMerge.incoming(local: local, peers: [newer, ipad])
        check(incoming[mac]?.record?.progress == 0.9, "newest of several devices wins")

        // Only last-opened differs: it moves forward without touching progress.
        let opened = CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later,
            books: [rec(["hc:1"], progress: 0.1, opened: later.addingTimeInterval(300), updated: t0)])
        incoming = CloudSyncMerge.incoming(local: local, peers: [opened])
        check(incoming[mac]?.record == nil && incoming[mac]?.lastOpenedAt == later.addingTimeInterval(300), "later last-opened time comes over alone")

        // Round trip through JSON keeps fingerprints equal.
        let r = rec(["hc:1"], progress: 0.123456789, opened: t0, updated: t0, collections: ["B", "A"])
        let back = try! JSONDecoder.folioSync.decode(CloudSyncRecord.self, from: JSONEncoder.folioSync.encode(r))
        check(back.fingerprint == r.fingerprint, "fingerprint survives JSON")

        // Removed books are forgotten.
        _ = CloudSyncMerge.stamp([(phone, rec(["t:b"], progress: 0.2))], state: &state, now: later)
        check(state.stamps[mac] == nil && state.stamps[phone] != nil, "removed books leave the state")

        // Codes.
        let code = CloudSyncMerge.newCode()
        check(code.count == 16 && CloudSyncMerge.normalizedCode(CloudSyncMerge.display(code).lowercased()) == code, "codes survive display and lower case")
        check(CloudSyncMerge.normalizedCode("abc") == nil, "short codes are refused")

        // Sealing for the public store.
        var channel = CloudSyncChannel()
        channel.devices["dev-1"] = CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [r])
        let sealed = try! CloudSyncBox.seal(channel, code: code)
        check(sealed.hasPrefix(CloudSyncBox.prefix) && !sealed.contains("Mac"), "sealed document hides its contents")
        check((try? CloudSyncBox.open(sealed, code: code))?.devices["dev-1"] == channel.devices["dev-1"], "sealed document opens with its code")
        check((try? CloudSyncBox.open(sealed, code: CloudSyncMerge.newCode())) == nil, "another code can't open it")
        check((try? CloudSyncBox.open("", code: code))?.devices.isEmpty == true, "an empty slot is an empty channel")
        check(CloudSyncBox.slot(for: code) == CloudSyncBox.slot(for: code) && CloudSyncBox.slot(for: code) != CloudSyncBox.slot(for: CloudSyncMerge.newCode()), "each code has its own slot")
        check(!CloudSyncBox.slot(for: code).contains(code), "the slot doesn't reveal the code")

        // Synced settings: a new, empty device takes another device's copy; a change wins later.
        var phoneState = CloudSyncState()
        var phoneValues = CloudSyncMerge.stampValues(["ratings": "{}"], state: &phoneState, now: later)
        var macState = CloudSyncState()
        let macValues = CloudSyncMerge.stampValues(["ratings": "{\"hc-1\":4.5}"], state: &macState, now: later)
        let macDoc = CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [], values: macValues)
        check(CloudSyncMerge.incomingValues(local: phoneValues, peers: [macDoc])["ratings"]?.json == "{\"hc-1\":4.5}", "an empty device takes another device's settings")
        check(CloudSyncMerge.incomingValues(local: macValues, peers: [CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later, books: [], values: phoneValues)]).isEmpty, "an empty copy never replaces a full one")
        phoneValues = CloudSyncMerge.stampValues(["ratings": "{\"hc-2\":3}"], state: &phoneState, now: later.addingTimeInterval(60))
        check(CloudSyncMerge.incomingValues(local: macValues, peers: [CloudSyncDeviceDoc(deviceName: "iPhone", platform: "iphone", savedAt: later, books: [], values: phoneValues)])["ratings"]?.json == "{\"hc-2\":3}", "a later change on another device wins")
        let unchanged = CloudSyncMerge.stampValues(["ratings": "{\"hc-2\":3}"], state: &phoneState, now: later.addingTimeInterval(600))
        check(unchanged["ratings"]?.updatedAt == phoneValues["ratings"]?.updatedAt, "an unchanged setting keeps its stamp")
        check((try? JSONDecoder.folioSync.decode(CloudSyncDeviceDoc.self, from: Data(#"{"deviceName":"Old","platform":"mac","savedAt":0,"books":[]}"#.utf8)))?.values == nil, "documents from older versions still open")

        // Library downloads: books only another device has.
        let peerLib = CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [
            rec(["hc:1", "t:a"], progress: 0.2, updated: later),
            rec(["t:b"], progress: 0, updated: t0),
            rec(["t:c"], progress: 0, updated: t0),
        ])
        let peerLib2 = CloudSyncDeviceDoc(deviceName: "iPad", platform: "ipad", savedAt: later, books: [rec(["isbn:9", "t:b"], progress: 0.5, updated: later)])
        let lacking = CloudSyncMerge.missing(localKeys: ["t:a"], peers: [peerLib, peerLib2], skipping: ["t:c"])
        check(lacking.map(\.keys) == [["isbn:9", "t:b"]], "a book another device has is fetched once, the newest copy, skipping known and skipped keys")

        // Edited details: the newest edit wins, matched through the lasting sync key.
        func edited(_ title: String, at: Date) -> CloudSyncMeta {
            CloudSyncMeta(title: title, author: "A", summary: nil, publisher: nil, language: "es", isbn: nil, series: nil,
                          seriesIndex: nil, year: nil, pages: nil, genres: nil, cover: "https://example.com/c.jpg", editedAt: at)
        }
        var withMeta = rec(["t:orig", "t:renamed"], progress: 0.2, updated: t0)
        withMeta.meta = edited("Renamed", at: later)
        let mineMeta: [UUID: CloudSyncRecord] = [phone: rec(["t:orig"], progress: 0.2, updated: t0)]
        let metaIn = CloudSyncMerge.incoming(local: mineMeta, peers: [CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [withMeta])])
        check(metaIn[phone]?.meta?.title == "Renamed" && metaIn[phone]?.record == nil, "edited details arrive on their own, after a title change")
        var sameMeta = rec(["t:orig"], progress: 0.2, updated: t0)
        sameMeta.meta = edited("Renamed", at: later)
        check(CloudSyncMerge.incoming(local: [phone: sameMeta], peers: [CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [withMeta])]).isEmpty, "details already taken don't come back")
        let oldDoc = try! JSONDecoder.folioSync.decode(CloudSyncRecord.self, from: Data(#"{"keys":["t:a"],"title":"T","author":"A","progress":0,"chapter":0,"fraction":0,"pdfPage":0,"status":"none","collections":[],"updatedAt":0}"#.utf8))
        check(oldDoc.meta == nil && oldDoc.format == nil, "records from older versions still open")

        // Removals: a book removed elsewhere goes, unless read here since or still kept there.
        let gone = UUID(), readSince = UUID(), keptCopy = UUID()
        let removedDoc = CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later,
            books: [rec(["hc:7"], progress: 0)], removed: ["t:gone": later, "t:read": later, "hc:7": later])
        let removedIDs = CloudSyncMerge.removals(local: [
            .init(id: gone, keys: ["t:gone"], addedAt: t0, lastOpenedAt: t0),
            .init(id: readSince, keys: ["t:read"], addedAt: t0, lastOpenedAt: later.addingTimeInterval(10)),
            .init(id: keptCopy, keys: ["hc:7"], addedAt: t0, lastOpenedAt: nil),
        ], peers: [removedDoc])
        check(removedIDs == [gone], "a removal elsewhere removes the book, not one read since or one that device still has")

        // Files go through the store in sealed pieces and come back whole.
        let payload = Data((0..<300_000).map { UInt8($0 % 251) })
        let pieces = try! CloudSyncBox.chunks(of: payload, code: "ABCDEFGHJKLMNPQR")
        check(pieces.count == 3 && pieces.allSatisfy { $0.count < 200_000 }, "a 300 KB file goes in three pieces under 200 KB")
        check((try? CloudSyncBox.join(pieces, code: "ABCDEFGHJKLMNPQR")) == payload, "the pieces join back to the same file")
        check((try? CloudSyncBox.join(pieces, code: "ZZZZZZZZZZZZZZZZ")) == nil, "another sync code can't open them")

        // Missing books: the very same file first, the download sources only as a fallback.
        var epubRec = rec(["t:wanted"], progress: 0); epubRec.format = "epub"
        var pdfRec = rec(["t:mine.pdf"], progress: 0); pdfRec.format = "pdf"
        let holder = CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [epubRec, pdfRec])
        let asked: Set<String> = ["t:wanted", "t:mine.pdf"]
        check(CloudSyncMerge.fallbacks(wants: asked, since: ["t:wanted": t0, "t:mine.pdf": t0], tried: [], peers: [holder], now: t0.addingTimeInterval(60)).isEmpty,
              "a wanted book waits for the device that has it")
        check(CloudSyncMerge.fallbacks(wants: asked, since: ["t:wanted": t0, "t:mine.pdf": t0], tried: [], peers: [holder], now: t0.addingTimeInterval(7 * 3600)).map(\.keys) == [["t:wanted"]],
              "an EPUB nobody sends for hours comes from the sources, a PDF never does")
        var refusing = holder
        refusing.files = ["t:wanted": CloudSyncFile(chunks: 0, size: 0, sha: "", fileName: "big.epub", offeredAt: later)]
        check(CloudSyncMerge.fallbacks(wants: asked, since: ["t:wanted": t0], tried: [], peers: [refusing], now: t0.addingTimeInterval(60)).map(\.keys) == [["t:wanted"]],
              "a file the other device can't send comes from the sources at once")
        var sending = holder
        sending.files = ["t:wanted": CloudSyncFile(chunks: 2, size: 200_000, sha: "x", fileName: "b.epub", offeredAt: later)]
        check(CloudSyncMerge.fallbacks(wants: asked, since: ["t:wanted": t0], tried: [], peers: [refusing, sending], now: t0.addingTimeInterval(7 * 3600)).isEmpty,
              "a file being sent is never downloaded too")
        check(CloudSyncMerge.fallbacks(wants: asked, since: ["t:wanted": t0], tried: ["t:wanted"], peers: [refusing], now: t0.addingTimeInterval(60)).isEmpty,
              "the sources are asked once")

        // Hand-set Hardcover links and details written into the file travel with the details.
        var linked = edited("Linked", at: later)
        linked.hardcoverBookID = 42; linked.hardcoverEditionID = 7; linked.inFile = true
        let linkedBack = try! JSONDecoder.folioSync.decode(CloudSyncMeta.self, from: JSONEncoder.folioSync.encode(linked))
        check(linkedBack.hardcoverBookID == 42 && linkedBack.hardcoverEditionID == 7 && linkedBack.inFile == true && linkedBack.unlinked == nil,
              "the Hardcover link and written-into-file mark survive JSON")
        let oldMeta = try! JSONDecoder.folioSync.decode(CloudSyncMeta.self, from: Data(#"{"title":"T","author":"A","editedAt":0}"#.utf8))
        check(oldMeta.hardcoverBookID == nil && oldMeta.inFile == nil, "details from older versions still open")
        let oldState = try! JSONDecoder.folioSync.decode(CloudSyncState.self, from: Data(#"{"deviceID":"d","stamps":[]}"#.utf8))
        check(oldState.wantSince == nil && oldState.sentPictures == nil, "saved state from older versions still loads")

        // One copy of each file: edited by hand beats plain, newest edit wins, else the first copy.
        let plainOld = CloudSyncFileID(sha: "a", size: 1, custom: nil, at: t0)
        let plainNew = CloudSyncFileID(sha: "b", size: 1, custom: nil, at: later)
        let editedOld = CloudSyncFileID(sha: "c", size: 1, custom: true, at: t0)
        let editedNew = CloudSyncFileID(sha: "d", size: 1, custom: true, at: later)
        check(CloudSyncMerge.fileBeats(editedOld, plainNew) && !CloudSyncMerge.fileBeats(plainNew, editedOld), "a file edited by hand beats a plain copy")
        check(CloudSyncMerge.fileBeats(editedNew, editedOld), "the newest edited copy wins")
        check(CloudSyncMerge.fileBeats(plainOld, plainNew), "among plain copies the first one stays")
        var holderA = rec(["t:dune"], progress: 0); holderA.file = plainOld
        var holderB = rec(["t:dune"], progress: 0); holderB.file = editedOld
        var otherBook = rec(["t:other"], progress: 0); otherBook.file = editedNew
        let fileDocs = [CloudSyncDeviceDoc(deviceName: "Mac", platform: "mac", savedAt: later, books: [holderA, otherBook]),
                        CloudSyncDeviceDoc(deviceName: "iPad", platform: "ipad", savedAt: later, books: [holderB])]
        check(CloudSyncMerge.bestFile(name: "t:dune", peers: fileDocs)?.sha == "c", "the winning copy is found across devices, by sync name only")
    }
}
