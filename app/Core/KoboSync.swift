import Foundation
import Observation

/// Folio Kobo: books in the Kobo collection go to your Kobo through your own
/// free Worker (server/kobo), and reading progress moves both ways. The Kobo
/// syncs with the Worker by itself; Folio does its half here.
@Observable
@MainActor
final class FolioKoboSync {
    static let shared = FolioKoboSync()

    static let collectionName = "Kobo"
    private static let addressKey = "folio.kobo.address"

    /// The address setup.sh prints: https://<worker>/kobo/<token>.
    var address: String {
        didSet {
            UserDefaults.standard.set(address, forKey: Self.addressKey)
            if isConfigured { ensureCollection(); requestSync(after: 0) }
        }
    }

    private(set) var syncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    /// Books on the Kobo, and progress moved in the last round.
    private(set) var booksOnKobo = 0
    private(set) var lastMoved = 0

    @ObservationIgnored private var memos: [String: KoboMemo] = [:]
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var started = false

    private var memoURL: URL { LibraryStore.shared.baseDir.appendingPathComponent("kobo-sync.json") }

    private init() {
        address = UserDefaults.standard.string(forKey: Self.addressKey) ?? ""
        if let raw = try? Data(contentsOf: memoURL),
           let saved = try? JSONDecoder.folioSync.decode([String: KoboMemo].self, from: raw) {
            memos = saved
        }
    }

    /// origin and token from the pasted address.
    var endpoint: (origin: URL, token: String)? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https", let host = url.host else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "kobo", !parts[1].isEmpty,
              let origin = URL(string: "https://\(host)\(url.port.map { ":\($0)" } ?? "")") else { return nil }
        return (origin, parts[1])
    }

    var isConfigured: Bool { endpoint != nil }

    func start() {
        guard !started else { return }
        started = true
        requestSync(after: 3)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                await self?.syncNow()
            }
        }
    }

    func requestSync(after seconds: Double) {
        guard isConfigured else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.pending = nil
            await self?.syncNow()
        }
    }

    /// The Kobo collection, when there is one.
    var collectionID: UUID? {
        LibraryStore.shared.data.collections.first { $0.name.caseInsensitiveCompare(Self.collectionName) == .orderedSame }?.id
    }

    /// The collection whose books go to the Kobo, made when Kobo is set up.
    @discardableResult
    func ensureCollection() -> UUID {
        let store = LibraryStore.shared
        if let c = store.data.collections.first(where: { $0.name.caseInsensitiveCompare(Self.collectionName) == .orderedSame }) {
            return c.id
        }
        return store.addCollection(Self.collectionName)
    }

    static func syncKey(_ b: LocalBook) -> String {
        b.syncKey ?? "t:\(BookMatch.key(author: b.author, title: b.title))"
    }

    // MARK: One round

    func syncNow() async {
        guard let endpoint, !syncing, FolioNetworkStatus.shared.isOnline else { return }
        syncing = true
        defer { syncing = false }
        let store = LibraryStore.shared
        do {
            let library: KoboServerLibrary = try await request("GET", "library", endpoint: endpoint)
            let collection = ensureCollection()
            var moved = 0
            let local = store.books.filter { $0.format == .epub }
            var wanted: [String: LocalBook] = [:]
            for b in local where b.collections.contains(collection) { wanted[KoboSyncPlan.serverID(syncKey: Self.syncKey(b))] = b }

            // Books: send new ones and changed details; follow removals made elsewhere.
            for (id, book) in wanted {
                var memo = memos[id] ?? KoboMemo()
                let server = library.books[id]
                if server?.removed == true, memo.onServer {
                    // Removed on the Kobo or from another device: out of the collection here too.
                    store.toggle(book.id, in: collection)
                    memos[id] = KoboMemo()
                    continue
                }
                let details = Self.details(book)
                if server == nil || server?.removed == true || memo.details != details.fingerprint {
                    let _: KoboServerBook = try await request("PUT", "books/\(id)", endpoint: endpoint, json: details)
                    memo.details = details.fingerprint
                }
                if (server?.size ?? 0) == 0 || server?.removed == true {
                    let data = try Data(contentsOf: store.fileURL(book))
                    let _: KoboServerBook = try await request("PUT", "books/\(id)/file", endpoint: endpoint, body: data, type: "application/epub+zip")
                    memo.coverSent = false
                }
                if !memo.coverSent, let cover = store.coverURL(book), let jpeg = FolioCoverThumbnail.jpeg(cover, maxPixels: 1400, quality: 0.85) {
                    let _: KoboServerBook = try await request("PUT", "books/\(id)/cover", endpoint: endpoint, body: jpeg, type: "image/jpeg")
                    memo.coverSent = true
                }
                memo.onServer = true
                memos[id] = memo
            }
            // Out of the collection (or the library) here: off the Kobo.
            for (id, server) in library.books where server.removed != true && wanted[id] == nil && memos[id]?.onServer == true {
                try await requestEmpty("DELETE", "books/\(id)", endpoint: endpoint)
                memos[id] = KoboMemo()
            }

            // Progress, both ways.
            for (id, book) in wanted {
                guard var memo = memos[id], memo.onServer, let current = store.book(book.id),
                      !FolioCloudSync.shared.openBooks.contains(book.id) else { continue }
                let localPercent = current.progress * 100
                let localStatus = KoboSyncPlan.koboStatus(current.status.rawValue, progress: current.progress)
                switch KoboSyncPlan.progress(localPercent: localPercent, localStatus: localStatus,
                                             localChangedAt: current.lastOpenedAt ?? current.statusChangedAt,
                                             server: library.states[id], memo: memo) {
                case .none:
                    continue
                case .seen:
                    memo.stateModified = library.states[id]?.modified
                    memo.known = localPercent
                    memo.knownStatus = localStatus
                case .take(let state):
                    take(state, into: current, store: store)
                    memo.stateModified = state.modified
                    if let after = store.book(book.id) {
                        memo.known = after.progress * 100
                        memo.knownStatus = KoboSyncPlan.koboStatus(after.status.rawValue, progress: after.progress)
                    }
                    moved += 1
                case .send:
                    let body = StateUpload(percent: localPercent, status: localStatus, location: location(of: current, store: store))
                    let saved: KoboServerState = try await request("PUT", "states/\(id)", endpoint: endpoint, json: body)
                    memo.stateModified = saved.modified
                    memo.known = localPercent
                    memo.knownStatus = localStatus
                    moved += 1
                }
                memos[id] = memo
            }
            memos = memos.filter { $0.value.onServer || $0.value.details != nil }
            saveMemos()
            booksOnKobo = wanted.count
            lastMoved = moved
            lastSync = Date()
            lastError = nil
            if moved > 0 { FolioLog.log("Kobo: moved progress for \(moved) book(s)", "sync") }
        } catch {
            saveMemos()
            lastError = (error as? KoboError)?.message ?? (error is URLError ? "Offline" : error.localizedDescription)
            FolioLog.log("Kobo sync failed: \(error.localizedDescription)", "sync")
        }
    }

    private static func details(_ b: LocalBook) -> KoboBookDetails {
        KoboBookDetails(title: b.title, author: b.author, description: b.summary, language: b.language,
                        publisher: b.publisher, year: b.publishedYear, series: b.series, seriesIndex: b.seriesIndex, isbn: b.isbn)
    }

    /// The Kobo's progress into Folio: its chapter when it names one, the
    /// percentage within it otherwise.
    private func take(_ state: KoboServerState, into book: LocalBook, store: LibraryStore) {
        let percent = state.percent ?? 0
        var position = book.position
        if let content = try? store.webContent(book) {
            let paths = content.chapters.map { Self.relativePath($0, root: content.root) }
            let p = KoboSyncPlan.position(percent: percent, chapterSizes: content.chapterSizes, chapterPaths: paths, source: state.location?.source)
            position = ReadingPosition(chapter: p.chapter, fraction: p.fraction, pdfPage: book.position.pdfPage)
        }
        let modified = state.modified.flatMap(KoboSyncPlan.isoDate) ?? Date()
        store.update(book.id) { b in
            b.progress = min(max(percent / 100, 0), 1)
            b.position = position
            switch state.status {
            case "Finished":
                if b.status != .finished { b.status = .finished; b.finishedAt = modified; b.statusChangedAt = modified }
            case "Reading":
                if b.status != .reading { b.status = .reading; b.statusChangedAt = modified }
            default: break
            }
            if (b.lastOpenedAt ?? .distantPast) < modified { b.lastOpenedAt = modified }
        }
    }

    /// Folio's chapter, for the Kobo to open at (it keeps positions by chapter).
    private func location(of book: LocalBook, store: LibraryStore) -> KoboLocation? {
        guard let content = try? store.webContent(book), content.chapters.indices.contains(book.position.chapter) else { return nil }
        return KoboLocation(value: "kobo.1.1", type: "KoboSpan",
                            source: Self.relativePath(content.chapters[book.position.chapter], root: content.root))
    }

    static func relativePath(_ url: URL, root: URL) -> String {
        let r = root.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        return p.hasPrefix(r) ? String(p.dropFirst(r.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : url.lastPathComponent
    }

    private func saveMemos() {
        if let raw = try? JSONEncoder.folioSync.encode(memos) { try? raw.write(to: memoURL, options: .atomic) }
    }

    // MARK: HTTP

    private struct StateUpload: Encodable {
        var percent: Double
        var status: String
        var location: KoboLocation?
    }

    struct KoboError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 300
        return URLSession(configuration: c)
    }()

    private func makeRequest(_ method: String, _ path: String, endpoint: (origin: URL, token: String)) -> URLRequest {
        var r = URLRequest(url: endpoint.origin.appendingPathComponent("folio").appendingPathComponent(path))
        r.httpMethod = method
        r.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        return r
    }

    private func send(_ r: URLRequest) async throws -> Data {
        let (data, response) = try await Self.session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw KoboError(message: status == 401 ? "Wrong Kobo address" : (message ?? "Kobo server error (\(status))"))
        }
        return data
    }

    private func request<T: Decodable>(_ method: String, _ path: String, endpoint: (origin: URL, token: String),
                                       body: Data? = nil, type: String? = nil) async throws -> T {
        var r = makeRequest(method, path, endpoint: endpoint)
        if let body {
            r.httpBody = body
            r.setValue(type ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return try JSONDecoder().decode(T.self, from: try await send(r))
    }

    private func request<T: Decodable, B: Encodable>(_ method: String, _ path: String, endpoint: (origin: URL, token: String),
                                                     json: B) async throws -> T {
        try await request(method, path, endpoint: endpoint, body: try JSONEncoder().encode(json), type: "application/json")
    }

    private func requestEmpty(_ method: String, _ path: String, endpoint: (origin: URL, token: String)) async throws {
        _ = try await send(makeRequest(method, path, endpoint: endpoint))
    }
}
