import Foundation
import CryptoKit

// Folio Sync: keeps reading progress and library state in step between the
// Mac and iPhone apps through a free public text store over plain HTTPS
// (textdb.dev). No account, key or server of our own: devices that share a
// sync code share one document, where each device keeps its own entry. The
// sync code picks the document and is the encryption key, so the store only
// ever sees ciphertext. Every book entry carries the time it last changed,
// and the newest wins.

// MARK: - Wire format

struct CloudSyncRecord: Codable, Equatable {
    /// Ways to recognise the same book on another device, best first:
    /// "hc:<Hardcover id>", "isbn:<isbn>", "t:<author+title key>".
    var keys: [String]
    var title: String
    var author: String
    var progress: Double
    var chapter: Int
    var fraction: Double
    var pdfPage: Int
    var status: String
    var finishedAt: Date?
    var lastOpenedAt: Date?
    var collections: [String]
    var updatedAt: Date
    /// The file's format ("epub", "pdf"...), so another device knows what it
    /// can fetch. Absent from versions before 1.0.143, which only sent books
    /// with some reading state.
    var format: String? = nil
    /// Which copy of the book's file this device has (1.0.150): every device
    /// ends up with the one copy that wins (see `CloudSyncMerge.fileBeats`).
    var file: CloudSyncFileID? = nil
    /// The book's language, so a device fetching it asks for the same one.
    var language: String? = nil
    /// Details the reader edited by hand, with their own time.
    var meta: CloudSyncMeta? = nil
    /// Optional v2 fields; older clients still read the original snapshot.
    var fieldClocks: CloudReadingClocks? = nil

    var positionKey: String {
        String(format: "%.4f|%d|%.4f|%d", progress, chapter, fraction, pdfPage)
    }
    var statusKey: String { status + "|" + (finishedAt.map { String(Int($0.timeIntervalSince1970)) } ?? "-") }
    var collectionKey: String { collections.sorted().joined(separator: "\u{1F}") }
    var fieldFingerprints: [String] { [positionKey, statusKey, collectionKey] }

    /// What a change is measured by: rounded, so a value that went through
    /// JSON and back still compares equal.
    var fingerprint: String {
        [
            String(format: "%.4f", progress),
            String(chapter),
            String(format: "%.4f", fraction),
            String(pdfPage),
            status,
            finishedAt.map { String(Int($0.timeIntervalSince1970)) } ?? "-",
            collections.sorted().joined(separator: "\u{1F}"),
        ].joined(separator: "|")
    }
}

/// A deterministic order for concurrent changes made at the same instant.
struct CloudFieldClock: Codable, Equatable, Comparable {
    var at: Date
    var writer: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.at == rhs.at ? lhs.writer < rhs.writer : lhs.at < rhs.at
    }
}

struct CloudReadingClocks: Codable, Equatable {
    var position: CloudFieldClock
    var status: CloudFieldClock
    var collections: CloudFieldClock

    var latest: Date { max(position.at, status.at, collections.at) }
}

/// A book's details as edited in Edit Details. Only edited books carry them,
/// so the shared document stays small. The newest edit wins.
struct CloudSyncMeta: Codable, Equatable {
    var title: String
    var author: String
    var summary: String?
    var publisher: String?
    var language: String?
    var isbn: String?
    var series: String?
    var seriesIndex: Double?
    var year: Int?
    var pages: Int?
    var genres: [String]?
    /// A web address for the chosen cover. A cover picked from Files stays
    /// on its device, since images don't fit in the shared document.
    var cover: String?
    var editedAt: Date
    /// The Hardcover book and edition chosen by hand (or unlinked), since 1.0.146.
    var hardcoverBookID: Int? = nil
    var hardcoverEditionID: Int? = nil
    var unlinked: Bool? = nil
    /// The details were written into the EPUB itself, so other devices write them into theirs.
    var inFile: Bool? = nil
}

/// One whole setting kept in step between devices (your ratings, followed
/// authors...): its JSON and when it last changed. The newest copy wins.
struct CloudSyncValue: Codable, Equatable {
    var json: String
    var updatedAt: Date
}

/// A book file this device put in the store for another device that
/// couldn't download it from a source: sealed pieces in their own slots.
/// One copy of a book's file: its hash, and when and how it came to be.
struct CloudSyncFileID: Codable, Equatable, Sendable {
    var sha: String
    var size: Int
    /// Details or a cover were written into it by hand.
    var custom: Bool? = nil
    /// When this copy was made: imported, downloaded or edited.
    var at: Date
}

struct CloudSyncFile: Codable, Equatable {
    var chunks: Int
    var size: Int
    var sha: String
    var fileName: String
    var offeredAt: Date
    /// On a WebDAV server: the file's place there, instead of sealed pieces.
    var path: String? = nil
}

struct CloudSyncDeviceDoc: Codable, Equatable {
    var deviceName: String
    var platform: String
    var savedAt: Date
    var books: [CloudSyncRecord]
    /// Settings by name. Absent in documents from versions before 1.0.134.
    var values: [String: CloudSyncValue]? = nil
    /// Books removed here, by key, with when: other devices remove them too.
    var removed: [String: Date]? = nil
    /// Books this device needs the file of, by sync name.
    var wants: [String]? = nil
    /// Files this device has put in the store, by sync name.
    var files: [String: CloudSyncFile]? = nil
    var readingMergeVersion: Int? = nil

    /// Equal apart from when it was saved.
    func sameContent(as other: CloudSyncDeviceDoc) -> Bool {
        deviceName == other.deviceName && platform == other.platform && books == other.books
            && readingMergeVersion == other.readingMergeVersion
            && (values ?? [:]) == (other.values ?? [:])
            && (removed ?? [:]) == (other.removed ?? [:])
            && (wants ?? []) == (other.wants ?? [])
            && (files ?? [:]) == (other.files ?? [:])
    }
}

/// What the server holds for one sync code.
struct CloudSyncChannel: Codable {
    var devices: [String: CloudSyncDeviceDoc] = [:]
}

/// Seals a channel for the public store: JSON, zlib, then AES-GCM with a key
/// derived from the sync code. The slot name is a hash of the code, so
/// neither the code nor the library can be read from the store.
enum CloudSyncBox {
    static let prefix = "folio1:"

    static func slot(for code: String) -> String {
        let digest = SHA256.hash(data: Data("folio-sync-slot|\(code)".utf8))
        return "folio-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func key(for code: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
            salt: Data("folio-sync".utf8),
            info: Data("folio-sync-key-v1".utf8),
            outputByteCount: 32
        )
    }

    static func seal(_ channel: CloudSyncChannel, code: String) throws -> String {
        let json = try JSONEncoder.folioSync.encode(channel)
        let packed = try (json as NSData).compressed(using: .zlib) as Data
        guard let box = try AES.GCM.seal(packed, using: key(for: code)).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return prefix + box.base64EncodedString()
    }

    /// Reading a slot. No Accept header: textdb.dev answers 406 to "text/plain".
    static func readRequest(_ url: URL) -> URLRequest {
        URLRequest(url: url)
    }

    static func writeRequest(_ channel: CloudSyncChannel, to url: URL, code: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(try seal(channel, code: code).utf8)
        return request
    }

    /// Book files go in pieces small enough for the store, each sealed alone.
    static let chunkSize = 120_000

    static func fileSlot(code: String, name: String, index: Int) -> String {
        slot(for: "\(code)|file|\(name)|\(index)")
    }

    static func coverSlot(code: String, id: String) -> String {
        slot(for: "\(code)|cover|\(id)")
    }

    static func sealData(_ data: Data, code: String) throws -> String {
        guard let box = try AES.GCM.seal(data, using: key(for: code)).combined else {
            throw CocoaError(.coderInvalidValue)
        }
        return prefix + box.base64EncodedString()
    }

    static func openData(_ text: String, code: String) throws -> Data {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix), let raw = Data(base64Encoded: String(text.dropFirst(prefix.count))) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: key(for: code))
    }

    static func chunks(of data: Data, code: String) throws -> [String] {
        try stride(from: 0, to: max(data.count, 1), by: chunkSize).map { start in
            try sealData(data.subdata(in: start..<min(start + chunkSize, data.count)), code: code)
        }
    }

    static func join(_ chunks: [String], code: String) throws -> Data {
        try chunks.reduce(into: Data()) { $0.append(try openData($1, code: code)) }
    }

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// An empty slot is an empty channel.
    static func open(_ text: String, code: String) throws -> CloudSyncChannel {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return CloudSyncChannel() }
        guard text.hasPrefix(prefix), let raw = Data(base64Encoded: String(text.dropFirst(prefix.count))) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let packed = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: key(for: code))
        let json = try (packed as NSData).decompressed(using: .zlib) as Data
        return try JSONDecoder.folioSync.decode(CloudSyncChannel.self, from: json)
    }
}

/// What this device remembers between syncs.
struct CloudSyncState: Codable {
    struct Stamp: Codable, Equatable {
        var fingerprint: String
        var updatedAt: Date
        var fieldClocks: CloudReadingClocks? = nil
        var fieldFingerprints: [String]? = nil
    }

    var deviceID = UUID().uuidString
    var stamps: [UUID: Stamp] = [:]
    /// The same for synced settings, by name. Optional so older saved states still load.
    var valueStamps: [String: Stamp]? = nil
    /// Keys of books from other devices that this device already tried to
    /// fetch, or that were removed here: neither is fetched again.
    var skipKeys: Set<String>? = nil
    /// Downloads started for other devices' books: job → that book's sync name.
    var fetchJobs: [UUID: String]? = nil
    /// Books removed here, by key, for other devices to remove too.
    var tombstones: [String: Date]? = nil
    /// Sync names of books whose file this device needs from another device.
    var wants: Set<String>? = nil
    /// Files this device put in the store for others, by sync name.
    var offers: [String: CloudSyncFile]? = nil
    /// When each want was first asked, so a book nobody sends comes from the sources instead.
    var wantSince: [String: Date]? = nil
    /// Sync names already asked of the download sources, which aren't asked twice.
    var sourceTried: Set<String>? = nil
    /// Pictures picked from Files (covers of books you don't own) already in the store.
    var sentPictures: Set<String>? = nil
    /// WebDAV: each book's file as last uploaded (name, size, date), by sync name.
    var davUploads: [String: String]? = nil
    /// Hashes of library files, by "id|size|date", so each is read once.
    var fileShas: [String: String]? = nil
    /// Books whose file here is being replaced by the copy that wins, by sync name.
    var replacing: [String: CloudSyncFileID]? = nil
    /// WebDAV: files found in the Folio folder that weren't put there by a
    /// device (dropped in by hand), by path, with their size, once taken in.
    var davSeen: [String: Int]? = nil
    /// 1 once skipKeys were trimmed to removals and pending asks (1.0.159):
    /// before, a book asked for in a round that saw no other device was
    /// never asked for again.
    var skipsVersion: Int? = nil
}

// MARK: - Merging (pure, so checks can run it without the app)

enum CloudSyncMerge {
    /// Dates go over the wire as whole milliseconds.
    static func wire(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// Gives each book the time it last changed: the time a change is first
    /// noticed, or, for a book never seen before, when it was last opened.
    static func stamp(
        _ current: [(id: UUID, record: CloudSyncRecord)],
        state: inout CloudSyncState,
        now: Date
    ) -> [UUID: CloudSyncRecord] {
        var out: [UUID: CloudSyncRecord] = [:]
        for (id, var record) in current {
            let previous = state.stamps[id]
            let fp = record.fingerprint
            let baseline = wire(previous?.updatedAt ?? record.lastOpenedAt ?? Date(timeIntervalSince1970: 0))
            let oldValues = previous?.fieldFingerprints
            let newValues = record.fieldFingerprints
            let baselineClock = CloudFieldClock(at: baseline, writer: state.deviceID)

            func clock(_ index: Int, previousClock: CloudFieldClock?) -> CloudFieldClock {
                let old = previousClock ?? baselineClock
                let changed = oldValues.map { $0.count == 3 && $0[index] != newValues[index] }
                    ?? (previous.map { $0.fingerprint != fp } ?? false)
                guard changed else { return old }
                return CloudFieldClock(at: max(wire(now), old.at.addingTimeInterval(0.001)), writer: state.deviceID)
            }
            let clocks = CloudReadingClocks(
                position: clock(0, previousClock: previous?.fieldClocks?.position),
                status: clock(1, previousClock: previous?.fieldClocks?.status),
                collections: clock(2, previousClock: previous?.fieldClocks?.collections)
            )
            record.fieldClocks = clocks
            record.updatedAt = clocks.latest
            state.stamps[id] = .init(fingerprint: fp, updatedAt: record.updatedAt,
                                     fieldClocks: clocks, fieldFingerprints: newValues)
            out[id] = record
        }
        let live = Set(current.map(\.id))
        state.stamps = state.stamps.filter { live.contains($0.key) }
        return out
    }

    struct Incoming: Equatable {
        /// A newer state of the book from another device, to apply.
        var record: CloudSyncRecord?
        /// A later "last opened" time, for Continue Reading order.
        var lastOpenedAt: Date?
        /// Newer hand-edited details from another device.
        var meta: CloudSyncMeta? = nil
    }

    /// For each local book, the newest entry other devices have for it.
    static func incoming(
        local: [UUID: CloudSyncRecord],
        peers: [CloudSyncDeviceDoc],
        skipping: Set<UUID> = []
    ) -> [UUID: Incoming] {
        var byKey: [String: CloudSyncRecord] = [:]
        var metaByKey: [String: CloudSyncMeta] = [:]
        // Do not mix field clocks and whole-record changes from older clients.
        let useFields = !peers.isEmpty && peers.allSatisfy { ($0.readingMergeVersion ?? 1) >= 2 }
        var fieldCandidates: [String: [CloudSyncRecord]] = [:]
        for doc in peers {
            for record in doc.books {
                for key in record.keys {
                    if let incumbent = byKey[key] {
                        if record.updatedAt > incumbent.updatedAt ||
                            (record.updatedAt == incumbent.updatedAt && record.fingerprint > incumbent.fingerprint) {
                            byKey[key] = record
                        }
                    } else { byKey[key] = record }
                    if useFields { fieldCandidates[key, default: []].append(record) }
                }
                if let meta = record.meta {
                    for key in record.keys where (metaByKey[key]?.editedAt ?? .distantPast) < meta.editedAt {
                        metaByKey[key] = meta
                    }
                }
            }
        }
        var out: [UUID: Incoming] = [:]
        for (id, mine) in local where !skipping.contains(id) {
            // A book's first key that another device knows decides the match.
            guard let theirs = mine.keys.lazy.compactMap({ byKey[$0] }).first else { continue }
            var result = Incoming()
            if let meta = mine.keys.lazy.compactMap({ metaByKey[$0] }).first,
               meta.editedAt > (mine.meta?.editedAt ?? .distantPast), meta != mine.meta {
                result.meta = meta
            }
            let candidates = useFields ? mine.keys.lazy.compactMap { fieldCandidates[$0] }.first : nil
            if let candidates, let combined = mergeFields(mine, candidates: candidates) {
                if combined.fieldClocks != mine.fieldClocks || combined.fingerprint != mine.fingerprint {
                    result.record = combined
                }
                if let opened = candidates.filter({ compatiblePosition(mine, $0) }).compactMap(\.lastOpenedAt).max(),
                   opened > (mine.lastOpenedAt ?? .distantPast).addingTimeInterval(1) {
                    result.lastOpenedAt = opened
                }
            } else {
                if theirs.updatedAt > mine.updatedAt, theirs.fingerprint != mine.fingerprint {
                    var compatible = theirs
                    if !compatiblePosition(mine, theirs) {
                        compatible.progress = mine.progress
                        compatible.chapter = mine.chapter
                        compatible.fraction = mine.fraction
                        compatible.pdfPage = mine.pdfPage
                    }
                    // Preserve locally known field provenance for unchanged
                    // fields. Legacy peers supply only a whole-record clock.
                    if var clocks = mine.fieldClocks {
                        let legacy = CloudFieldClock(at: theirs.updatedAt, writer: "legacy")
                        if compatible.positionKey != mine.positionKey { clocks.position = max(clocks.position, legacy) }
                        if compatible.statusKey != mine.statusKey { clocks.status = max(clocks.status, legacy) }
                        if compatible.collectionKey != mine.collectionKey { clocks.collections = max(clocks.collections, legacy) }
                        compatible.fieldClocks = clocks
                    } else {
                        compatible.fieldClocks = nil
                    }
                    result.record = compatible
                }
                if compatiblePosition(mine, theirs), let opened = theirs.lastOpenedAt,
                   opened > (mine.lastOpenedAt ?? .distantPast).addingTimeInterval(1) {
                    result.lastOpenedAt = opened
                }
            }
            if result != Incoming() { out[id] = result }
        }
        return out
    }

    /// A shared work does not make chapter indices interchangeable.
    private static func compatiblePosition(_ lhs: CloudSyncRecord, _ rhs: CloudSyncRecord) -> Bool {
        if let l = lhs.format, let r = rhs.format, l != r { return false }
        if let l = lhs.language, let r = rhs.language, l != r { return false }
        let lhsISBN = Set(lhs.keys.filter { $0.hasPrefix("isbn:") })
        let rhsISBN = Set(rhs.keys.filter { $0.hasPrefix("isbn:") })
        return lhsISBN.isEmpty || rhsISBN.isEmpty || !lhsISBN.isDisjoint(with: rhsISBN)
    }

    private static func mergeFields(_ mine: CloudSyncRecord, candidates: [CloudSyncRecord]) -> CloudSyncRecord? {
        guard var clocks = mine.fieldClocks, candidates.allSatisfy({ $0.fieldClocks != nil }) else { return nil }
        var merged = mine
        func wins(_ next: CloudFieldClock, _ old: CloudFieldClock, _ value: String, _ current: String) -> Bool {
            next > old || (next == old && value > current)
        }
        for record in candidates {
            guard let next = record.fieldClocks else { continue }
            if compatiblePosition(mine, record), wins(next.position, clocks.position, record.positionKey, merged.positionKey) {
                merged.progress = record.progress
                merged.chapter = record.chapter
                merged.fraction = record.fraction
                merged.pdfPage = record.pdfPage
                clocks.position = next.position
            }
            if wins(next.status, clocks.status, record.statusKey, merged.statusKey) {
                merged.status = record.status
                merged.finishedAt = record.finishedAt
                clocks.status = next.status
            }
            if wins(next.collections, clocks.collections, record.collectionKey, merged.collectionKey) {
                merged.collections = record.collections
                clocks.collections = next.collections
            }
        }
        merged.fieldClocks = clocks
        merged.updatedAt = clocks.latest
        return merged
    }

    /// Books other devices have that this one doesn't: one record per book
    /// (the newest), leaving out any whose key is known here or skipped.
    static func missing(
        localKeys: Set<String>,
        peers: [CloudSyncDeviceDoc],
        skipping: Set<String> = []
    ) -> [CloudSyncRecord] {
        var seen = localKeys.union(skipping)
        var out: [CloudSyncRecord] = []
        let all = peers.flatMap(\.books).sorted { $0.updatedAt > $1.updatedAt }
        for record in all where !record.keys.isEmpty && !record.keys.contains(where: seen.contains) {
            out.append(record)
            seen.formUnion(record.keys)
        }
        return out
    }

    /// Wanted books to get from the download sources instead: the devices
    /// that have one can't send it (chunks 0), or nobody sent it in `patience`.
    /// Only EPUBs, since other files are usually the reader's own.
    static func fallbacks(
        wants: Set<String>,
        since: [String: Date],
        tried: Set<String>,
        peers: [CloudSyncDeviceDoc],
        now: Date,
        patience: TimeInterval = 6 * 3600
    ) -> [CloudSyncRecord] {
        var out: [CloudSyncRecord] = []
        for name in wants.sorted() where !tried.contains(name) {
            guard let record = peers.flatMap(\.books).first(where: { $0.keys.contains(name) }),
                  (record.format ?? "epub") == "epub" else { continue }
            let offers = peers.compactMap { $0.files?[name] }
            if offers.contains(where: { $0.chunks > 0 }) { continue }
            let refused = !offers.isEmpty
            let waited = now.timeIntervalSince(since[name] ?? now) >= patience
            if refused || waited { out.append(record) }
        }
        return out
    }

    /// Which copy of a book's file every device keeps: one edited by hand
    /// beats one that wasn't; among edited copies the newest wins, among the
    /// others the first one (so a later download doesn't replace it); the hash
    /// settles ties.
    static func fileBeats(_ a: CloudSyncFileID, _ b: CloudSyncFileID) -> Bool {
        let ac = a.custom == true, bc = b.custom == true
        if ac != bc { return ac }
        if a.at != b.at { return ac ? a.at > b.at : a.at < b.at }
        return a.sha > b.sha
    }

    /// The winning copy other devices hold of the book with this sync name.
    static func bestFile(name: String, peers: [CloudSyncDeviceDoc]) -> CloudSyncFileID? {
        var best: CloudSyncFileID?
        for record in peers.flatMap(\.books) where record.keys.contains(name) {
            guard let f = record.file else { continue }
            if best.map({ fileBeats(f, $0) }) ?? true { best = f }
        }
        return best
    }

    struct LocalBookDates {
        var id: UUID
        var keys: [String]
        var addedAt: Date
        var lastOpenedAt: Date?
    }

    /// Books another device removed after this device last added or opened
    /// them: those go here too. A book read here since stays.
    static func removals(local: [LocalBookDates], peers: [CloudSyncDeviceDoc]) -> [UUID] {
        var removedAt: [String: Date] = [:]
        for doc in peers {
            // A key that device still has on another book (a second copy) doesn't count.
            let kept = Set(doc.books.flatMap(\.keys))
            for (key, when) in doc.removed ?? [:] where !kept.contains(key) && (removedAt[key] ?? .distantPast) < when {
                removedAt[key] = when
            }
        }
        guard !removedAt.isEmpty else { return [] }
        return local.compactMap { b in
            guard let when = b.keys.compactMap({ removedAt[$0] }).max() else { return nil }
            let touched = max(b.addedAt, b.lastOpenedAt ?? .distantPast)
            return when > touched ? b.id : nil
        }
    }

    /// Gives each synced setting the time it last changed. A setting never
    /// seen before counts as older than any other device's copy when it is
    /// empty, and only just newer than that when it holds something, so a new
    /// device takes what the others have.
    static func stampValues(
        _ current: [String: String],
        state: inout CloudSyncState,
        now: Date
    ) -> [String: CloudSyncValue] {
        var stamps = state.valueStamps ?? [:]
        var out: [String: CloudSyncValue] = [:]
        for (name, json) in current {
            if let s = stamps[name], s.fingerprint == json {
                out[name] = CloudSyncValue(json: json, updatedAt: s.updatedAt)
                continue
            }
            let when: Date
            if stamps[name] == nil {
                when = Date(timeIntervalSince1970: isEmpty(json) ? 0 : 1)
            } else {
                when = wire(now)
            }
            stamps[name] = .init(fingerprint: json, updatedAt: when)
            out[name] = CloudSyncValue(json: json, updatedAt: when)
        }
        state.valueStamps = stamps.filter { current[$0.key] != nil }
        return out
    }

    static func isEmpty(_ json: String) -> Bool {
        ["", "{}", "[]", "null"].contains(json.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// For each local setting, another device's copy when it is newer and different.
    static func incomingValues(
        local: [String: CloudSyncValue],
        peers: [CloudSyncDeviceDoc]
    ) -> [String: CloudSyncValue] {
        var newest: [String: CloudSyncValue] = [:]
        for doc in peers {
            for (name, value) in doc.values ?? [:] where (newest[name]?.updatedAt ?? .distantPast) < value.updatedAt {
                newest[name] = value
            }
        }
        var out: [String: CloudSyncValue] = [:]
        for (name, mine) in local {
            guard let theirs = newest[name], theirs.updatedAt > mine.updatedAt, theirs.json != mine.json else { continue }
            out[name] = theirs
        }
        return out
    }

    /// Sync codes: 16 letters and digits, shown in groups of four.
    static let codeAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func newCode() -> String {
        var g = SystemRandomNumberGenerator()
        return String((0..<16).map { _ in codeAlphabet.randomElement(using: &g)! })
    }

    /// Accepts a typed or pasted code in any case, with or without dashes and spaces.
    static func normalizedCode(_ raw: String) -> String? {
        let code = String(raw.uppercased().filter { $0.isLetter || $0.isNumber })
        guard (12...64).contains(code.count), code.allSatisfy({ $0.isASCII }) else { return nil }
        return code
    }

    static func display(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 4).map { i in
            let start = code.index(code.startIndex, offsetBy: i)
            let end = code.index(start, offsetBy: 4, limitedBy: code.endIndex) ?? code.endIndex
            return String(code[start..<end])
        }.joined(separator: "-")
    }
}

extension JSONEncoder {
    static var folioSync: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var folioSync: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }
}
