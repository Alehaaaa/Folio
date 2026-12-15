import Foundation
import Observation

extension Notification.Name {
    /// A verified book has been added to the local library and can be opened.
    static let folioDownloadReady = Notification.Name("folio.download.ready")
    /// A background source attempt needs action; retain navigation in the user's control.
    static let folioDownloadFailed = Notification.Name("folio.download.failed")
}

/// A durable queue entry is independent of navigation views and extension
/// runtimes. All fields needed to resume are written to disk before work begins.
struct DownloadJob: Identifiable, Codable {
    enum Stage: String, Codable {
        case queued, searching, choosing, downloading, importing, completed, failed, cancelled

        var isActive: Bool {
            switch self {
            case .queued, .searching, .choosing, .downloading, .importing: true
            default: false
            }
        }
    }

    var id: UUID
    var title: String
    var author: String
    var cover: URL?
    var hardcoverBookID: Int?
    var hardcoverPages: Int?
    /// Optional so download-queue.json written by older Folio versions still decodes.
    /// A missing value in a resumed job uses the current preferred app language.
    var expectedLanguage: String?
    /// The title of the edition chosen for `expectedLanguage` ("Nacidos de la
    /// bruma"), when it was picked on a book page. `title` stays the work's own
    /// title, so both can be searched. Cleared when the language changes.
    var editionTitle: String?
    var sourceName: String? = nil
    var stage: Stage
    var statusText: String
    var detailLog: [String]
    var error: String?
    var importedBookID: UUID?
    var createdAt: Date
    var updatedAt: Date
    /// Live file-transfer progress while an EPUB streams in; not saved.
    var transferReceived: Int64? = nil
    var transferExpected: Int64? = nil

    private enum CodingKeys: String, CodingKey {
        case id, title, author, cover, hardcoverBookID, hardcoverPages, expectedLanguage, editionTitle,
             sourceName, stage, statusText, detailLog, error, importedBookID, createdAt, updatedAt
    }

    func displayTitle(importedTitle: String? = nil) -> String {
        if let importedTitle, !importedTitle.isEmpty {
            return EditionTitle.best(importedTitle, among: editionTitle.map { [$0] } ?? [])
        }
        return editionTitle ?? title
    }

    /// "42%" while a file of known size downloads, "1.2 MB" when the server
    /// gave no size, nil when nothing is streaming.
    var transferLabel: String? {
        guard stage == .downloading, let received = transferReceived else { return nil }
        if let expected = transferExpected, expected > 0 {
            return "\(min(100, Int(received * 100 / expected)))%"
        }
        return ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
    }

    /// The status line with the transfer amount appended while a file streams.
    var statusLine: String {
        guard let label = transferLabel else { return statusText }
        return statusText.isEmpty ? label : "\(statusText) \(label)"
    }

    /// 0...1 when the file size is known.
    var transferFraction: Double? {
        guard stage == .downloading, let received = transferReceived,
              let expected = transferExpected, expected > 0 else { return nil }
        return min(1, Double(received) / Double(expected))
    }
}

/// Jobs continue through their own Task even when the user leaves the screen.
/// A bounded pool keeps independent jobs moving even when one source is
/// waiting for a published partner countdown. Jobs resume after relaunch.
@Observable
@MainActor
final class DownloadQueue {
    static let shared = DownloadQueue()

    // Cache only validated translated work titles, never guessed equivalents.
    // Repeated retries should not trigger another metadata lookup during a
    // provider outage or Hardcover rate-limit window.
    private var localizedTitleCache: [String: (title: String?, expires: Date)] = [:]
    // Avoid hammering denied or rate-limited edition endpoints across queued jobs.
    private var hardcoverEditionCache: [String: (title: String?, expires: Date)] = [:]

    /// The first writer of a credit that lists several people ("William
    /// Golding, E.L. Epstein" is William Golding). A comma-inverted single name
    /// ("Golding, William") stays whole.
    static func primaryAuthor(_ credit: String) -> String {
        let people = credit.components(separatedBy: CharacterSet(charactersIn: ",;&"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !BookAutoMatch.words($0).isEmpty }
        guard people.count > 1, people.allSatisfy({ BookAutoMatch.words($0).count >= 2 }) else { return credit }
        return people[0]
    }

    static func isStandaloneEditionTitle(_ value: String) -> Bool {
        let words = BookAutoMatch.words(value)
        guard !words.isEmpty, words.count <= 24, value.count <= 180 else { return false }
        let bundled: Set<String> = [
            "omnibus", "collection", "collections", "collected", "anthology", "anthologies",
            "compilation", "complete", "bundle", "boxset", "boxed", "trilogy",
            "coleccion", "colecciones", "compilacion", "recopilacion", "antologia",
            "completo", "completa", "integral", "trilogia", "estuche", "paquete", "pack",
            "adaptation", "adapted", "adaptacion", "abridged", "resumen", "summary",
            "illustrated", "ilustrado", "ilustrada"
        ]
        guard !words.contains(where: { bundled.contains($0) }) else { return false }
        return value.range(of: #"(?i)\b(?:books?|libros?|vol(?:umes?|s)?|tomos?)\s*[0-9]+\s*[-–]\s*[0-9]+\b"#,
                           options: .regularExpression) == nil
    }

    /// Open Library keys languages by MARC (bibliographic) codes: "fre" and
    /// "ger", not the ISO terminology codes "fra" and "deu".
    static func openLibraryLanguage(_ code: String) -> String? {
        let bibliographic = ["fr": "fre", "de": "ger", "zh": "chi", "nl": "dut", "cs": "cze",
                             "el": "gre", "fa": "per", "ro": "rum", "sk": "slo", "hy": "arm",
                             "ka": "geo", "is": "ice", "mk": "mac", "ms": "may", "my": "bur",
                             "sq": "alb", "eu": "baq", "cy": "wel", "bo": "tib"]
        return bibliographic[code] ?? Locale.LanguageCode(code).identifier(.alpha3)
    }

    private func openLibraryEditionTitle(title: String, author: String, language: String) async -> String? {
        let key = "\(language)|\(BookAutoMatch.words(title).joined(separator: " "))|\(BookAutoMatch.words(author).joined(separator: " "))"
        if let cached = localizedTitleCache[key], cached.expires > Date() { return cached.title }
        var resolved: String?
        defer { localizedTitleCache[key] = (resolved, Date().addingTimeInterval(resolved == nil ? 30 : 600)) }
        guard BookLanguage.code(language) == language,
              let language3 = Self.openLibraryLanguage(language),
              !title.isEmpty, !author.isEmpty else { return nil }
        var requestURL = URLComponents()
        requestURL.scheme = "https"
        requestURL.host = "openlibrary.org"
        requestURL.path = "/search.json"
        requestURL.queryItems = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "author", value: author),
            URLQueryItem(name: "language", value: language3),
            URLQueryItem(name: "limit", value: "3"),
            URLQueryItem(name: "fields", value: "key,title,author_name,editions,editions.title,editions.language")
        ]
        guard let url = requestURL.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count <= 240_000,
                  let data = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let works = data["docs"] as? [[String: Any]] else { return nil }
            var verifiedWorkKeys: [String] = []
            for work in works {
                guard let original = work["title"] as? String,
                      BookAutoMatch.sameTitle(title, original),
                      let authors = work["author_name"] as? [String],
                      authors.contains(where: { BookAutoMatch.sameEditionAuthor(author, $0) }) else { continue }
                // Only an exact-title, exact-author work may be consulted for
                // more editions. Never follow an arbitrary catalogue key/host.
                if let key = work["key"] as? String,
                   key.range(of: #"^/works/OL[0-9]+W$"#, options: .regularExpression) != nil,
                   !verifiedWorkKeys.contains(key) {
                    verifiedWorkKeys.append(key)
                }
                guard let editions = work["editions"] as? [String: Any],
                      let entries = editions["docs"] as? [[String: Any]] else { continue }
                for edition in entries {
                    guard let languages = edition["language"] as? [String],
                          languages.contains(where: { BookLanguage.code($0) == language }),
                          let rawTitle = edition["title"] as? String else { continue }
                    var candidate = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Open Library sometimes writes a bilingual catalogue
                    // title such as "Aleación de Ley / The Alloy of Law".
                    // Only split it if its other half is precisely this work.
                    let parts = candidate.components(separatedBy: " / ")
                    if parts.count == 2 {
                        guard BookAutoMatch.sameTitle(title, parts[1]) else { continue }
                        candidate = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if parts.count > 2 { continue }
                    guard Self.isStandaloneEditionTitle(candidate),
                          !BookAutoMatch.sameTitle(title, candidate) else { continue }
                    resolved = candidate
                    return resolved
                }
            }
            // Some Open Library search responses report editions.numFound
            // without any editions.docs. Look up the independently verified
            // work's edition metadata instead of falsely declaring its
            // translated title unavailable. No book content is requested.
            for key in verifiedWorkKeys.prefix(2) {
                guard let url = URL(string: "https://openlibrary.org\(key)/editions.json?limit=100") else { continue }
                var detailRequest = URLRequest(url: url)
                detailRequest.timeoutInterval = 5
                detailRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                guard let (detailBytes, detailResponse) = try? await URLSession.shared.data(for: detailRequest),
                      (detailResponse as? HTTPURLResponse)?.statusCode == 200,
                      detailBytes.count <= 240_000,
                      let detail = try? JSONSerialization.jsonObject(with: detailBytes) as? [String: Any],
                      let entries = detail["entries"] as? [[String: Any]] else { continue }
                for edition in entries {
                    guard let references = edition["languages"] as? [[String: Any]],
                          references.contains(where: { value in
                              guard let key = value["key"] as? String,
                                    key.hasPrefix("/languages/") else { return false }
                              return BookLanguage.code(String(key.dropFirst("/languages/".count))) == language
                          }),
                          let rawTitle = edition["title"] as? String else { continue }
                    var candidate = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let parts = candidate.components(separatedBy: " / ")
                    if parts.count == 2 {
                        guard BookAutoMatch.sameTitle(title, parts[1]) else { continue }
                        candidate = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    } else if parts.count > 2 { continue }
                    guard Self.isStandaloneEditionTitle(candidate),
                          !BookAutoMatch.sameTitle(title, candidate) else { continue }
                    resolved = candidate
                    return resolved
                }
            }
        } catch {
            // Metadata provider failure is not proof that a translation is
            // absent; retain the original work title as the safe fallback.
        }
        return nil
    }

    private(set) var jobs: [DownloadJob] = [] {
        didSet {
            let now = jobs.compactMap(ImportedJob.init)
            if now != imports { imports = now }
        }
    }

    /// A job that brought a book into the library, without its live progress.
    struct ImportedJob: Equatable {
        let title: String
        let author: String
        let editionTitle: String?
        let hardcoverBookID: Int?
        let importedBookID: UUID
        let completed: Bool

        init?(_ job: DownloadJob) {
            guard let id = job.importedBookID else { return nil }
            title = job.title
            author = job.author
            editionTitle = job.editionTitle
            hardcoverBookID = job.hardcoverBookID
            importedBookID = id
            completed = job.stage == .completed
        }
    }

    /// The jobs that imported a book. Views that only match books against
    /// downloads read this, so they don't redraw with every downloaded chunk
    /// (Home and every cover row did, stuttering while a book downloaded).
    private(set) var imports: [ImportedJob] = []
    /// Each job owns its cancellation token and source session. A cancelled
    /// book must not interrupt another book or consume its source state.
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var sourceCopies: [UUID: ExtensionStore.Copy] = [:]
    private var bootstrap: Task<Void, Never>?
    private var didLoadSources = false
    private static let concurrencyKey = "folio.download.maxConcurrent"
    #if os(iOS)
    private static let defaultConcurrency = 3
    #else
    private static let defaultConcurrency = 6
    #endif
    /// Bound concurrent WebKit contexts to avoid memory exhaustion or
    /// overwhelming rate-limited providers. User-adjustable from 1 to 8.
    var maxConcurrentDownloads: Int = DownloadQueue.defaultConcurrency {
        didSet {
            let bounded = min(8, max(1, maxConcurrentDownloads))
            if maxConcurrentDownloads != bounded { maxConcurrentDownloads = bounded }
            UserDefaults.standard.set(bounded, forKey: Self.concurrencyKey)
            startWorker()
        }
    }
    private var saveURL: URL {
        LibraryStore.shared.baseDir.appendingPathComponent("download-queue.json")
    }

    var activeCount: Int { jobs.filter { $0.stage.isActive }.count }
    var errorCount: Int { jobs.filter { $0.stage == .failed }.count }

    private init() {
        if let saved = UserDefaults.standard.object(forKey: Self.concurrencyKey) as? Int {
            maxConcurrentDownloads = min(8, max(1, saved))
        }
        if let bytes = try? Data(contentsOf: saveURL),
           let decoded = try? JSONDecoder().decode([DownloadJob].self, from: bytes) {
            jobs = decoded.map { job in
                var recovered = job
                if recovered.sourceName != nil && recovered.stage.isActive {
                    recovered.stage = .failed
                    recovered.statusText = "Source download interrupted"
                    recovered.error = "Choose the source copy again to get a fresh download link."
                } else if recovered.stage != .queued && recovered.stage.isActive {
                    recovered.stage = .queued
                    recovered.statusText = "Resuming after restart…"
                    recovered.detailLog.append("Previous operation interrupted; queued for retry")
                }
                return recovered
            }
        }
        // didSet doesn't run for assignments made here.
        imports = jobs.compactMap(ImportedJob.init)
        persist()
        // Launch resumes unfinished queue entries even if Downloading is not
        // selected or the user immediately navigates to another section.
        Task { @MainActor [weak self] in self?.startWorker() }
    }

    @discardableResult
    /// The report Copy Log puts on the clipboard: what was asked for, how it
    /// ended, and the activity log in the order it happened (newest last).
    static func diagnostics(_ job: DownloadJob, platform: String) -> String {
        var lines = [
            "Folio \(platform) · Download Queue diagnostics",
            "Book: \(job.title) — \(job.author)",
        ]
        if let edition = job.editionTitle { lines.append("Edition: \(edition)") }
        lines += [
            "Job ID: \(job.id.uuidString)",
            "Stage: \(job.stage.rawValue)",
            "Required EPUB language: \(BookLanguage.code(job.expectedLanguage) ?? "unverified")",
            "Status: \(job.statusText)",
            "Failure: \(job.error ?? "none")",
            "Source activity (oldest first):"
        ]
        return (lines + job.detailLog).joined(separator: "\n")
    }

    func enqueue(title: String, author: String, hardcoverBookID: Int? = nil,
                 hardcoverPages: Int? = nil, cover: URL? = nil,
                 expectedLanguage: String? = nil, editionTitle: String? = nil) -> UUID {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var chosenEdition: String?
        if let value = editionTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isStandaloneEditionTitle(value), !BookAutoMatch.sameTitle(cleanedTitle, value) {
            chosenEdition = value
        }
        let cleanedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        // Without a choice, the language set under Settings > Book Language.
        let language = BookLanguage.code(expectedLanguage) ?? BookLanguage.reading
        let signature = BookMatch.key(author: cleanedAuthor, title: cleanedTitle)
        if let existing = jobs.first(where: {
            $0.sourceName == nil && $0.stage.isActive && BookMatch.key(author: $0.author, title: $0.title) == signature &&
            (BookLanguage.code($0.expectedLanguage) ?? BookLanguage.reading) == language
        }) { return existing.id }
        if let previouslyFailed = jobs.first(where: {
            $0.sourceName == nil && ($0.stage == .failed || $0.stage == .cancelled) &&
            BookMatch.key(author: $0.author, title: $0.title) == signature &&
            (BookLanguage.code($0.expectedLanguage) ?? BookLanguage.reading) == language
        }) {
            if let chosenEdition, let index = jobs.firstIndex(where: { $0.id == previouslyFailed.id }) {
                jobs[index].editionTitle = chosenEdition
            }
            retry(previouslyFailed.id)
            return previouslyFailed.id
        }
        let now = Date()
        let id = UUID()
        jobs.insert(DownloadJob(
            id: id, title: cleanedTitle, author: cleanedAuthor,
            cover: cover, hardcoverBookID: hardcoverBookID,
            hardcoverPages: hardcoverPages, expectedLanguage: language, editionTitle: chosenEdition, stage: .queued,
            statusText: "Waiting in the download queue…",
            detailLog: ["\(now.formatted(date: .abbreviated, time: .standard)) · Queued for automatic source search · required language \(language)"],
            error: nil, importedBookID: nil, createdAt: now, updatedAt: now
        ), at: 0)
        persist()
        startWorker()
        return id
    }

    @discardableResult
    func enqueueSourceCopy(_ copy: ExtensionStore.Copy, cover: URL?, fallbackAuthor: String,
                           hardcoverBookID: Int?, hardcoverPages: Int?, replacing failedJobID: UUID?) -> UUID {
        if let existing = jobs.first(where: {
            $0.stage.isActive && sourceCopies[$0.id]?.id == copy.id &&
                sourceCopies[$0.id]?.result.preferred?.format == copy.result.preferred?.format &&
                $0.hardcoverBookID == hardcoverBookID
        }) { return existing.id }
        let id = UUID()
        let now = Date()
        sourceCopies[id] = copy
        jobs.insert(DownloadJob(
            id: id, title: copy.result.title, author: copy.result.author.isEmpty ? fallbackAuthor : copy.result.author,
            cover: cover, hardcoverBookID: hardcoverBookID, hardcoverPages: hardcoverPages,
            expectedLanguage: BookLanguage.code(copy.result.language), sourceName: copy.sourceName,
            stage: .queued, statusText: "Waiting in the download queue…",
            detailLog: ["Selected \(copy.sourceName) record \(copy.result.id)"],
            error: nil, importedBookID: nil, createdAt: now, updatedAt: now
        ), at: 0)
        if let failedJobID, jobs.first(where: { $0.id == failedJobID })?.stage == .failed {
            dismiss(failedJobID)
        }
        persist()
        startWorker()
        return id
    }

    func canRetry(_ job: DownloadJob) -> Bool {
        job.sourceName == nil || sourceCopies[job.id] != nil
    }

    /// Retry in an explicitly selected language without affecting other jobs.
    /// Existing callers retain their previous per-job language choice.
    func retry(_ id: UUID, expectedLanguage: String? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              !jobs[index].stage.isActive, canRetry(jobs[index]),
              jobs[index].sourceName == nil || expectedLanguage == nil else { return }
        if let expectedLanguage {
            guard let code = BookLanguage.code(expectedLanguage) else { return }
            if BookLanguage.code(jobs[index].expectedLanguage) != code {
                // The chosen edition's title belongs to the old language.
                jobs[index].editionTitle = nil
            }
            jobs[index].expectedLanguage = code
            jobs[index].detailLog.append("Language changed to \(code) for the next attempt")
        }
        jobs[index].stage = .queued
        jobs[index].statusText = "Waiting for source search…"
        jobs[index].error = nil
        jobs[index].importedBookID = nil
        jobs[index].updatedAt = Date()
        jobs[index].detailLog.append("Retry requested · current language \(BookLanguage.code(jobs[index].expectedLanguage) ?? "unverified")")
        persist()
        startWorker()
    }

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].stage.isActive else { return }
        mutate(id) {
            $0.stage = .cancelled
            $0.statusText = "Cancelled"
            $0.error = nil
        }
        activeTasks[id]?.cancel()
    }

    func dismiss(_ id: UUID) {
        if jobs.first(where: { $0.id == id })?.stage.isActive == true {
            cancel(id)
        }
        sourceCopies[id] = nil
        jobs.removeAll { $0.id == id }
        persist()
    }

    /// Clear history while retaining failed jobs that still require action.
    func clearHistory() {
        for job in jobs where job.stage == .completed || job.stage == .cancelled {
            sourceCopies[job.id] = nil
        }
        jobs.removeAll { $0.stage == .completed || $0.stage == .cancelled }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(jobs) else { return }
        try? data.write(to: saveURL, options: .atomic)
    }

    private func mutate(_ id: UUID, _ change: (inout DownloadJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        jobs[index].updatedAt = Date()
        persist()
    }

    private func append(_ id: UUID, _ line: String) {
        mutate(id) { job in
            let cleaned = String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(850))
            guard !cleaned.isEmpty else { return }
            // Also in Folio.log, so a shared debug log shows why a download failed.
            FolioLog.log("\"\(job.displayTitle())\" · \(cleaned)", "download")
            job.detailLog.append("\(Date().formatted(date: .omitted, time: .standard)) · \(cleaned)")
            if job.detailLog.count > 120 { job.detailLog.removeFirst(job.detailLog.count - 120) }
        }
    }

    private func state(_ id: UUID, _ stage: DownloadJob.Stage, _ message: String) {
        guard jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
        mutate(id) { job in
            job.stage = stage
            job.statusText = message
            job.transferReceived = nil
            job.transferExpected = nil
        }
        append(id, message)
    }

    private func event(_ id: UUID, source: String, value: SourceEvent) {
        guard jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
        switch value {
        case .status(let message):
            let line = String(message.prefix(180))
            let before = jobs.first(where: { $0.id == id })?.statusText
            mutate(id) { job in
                job.statusText = line
                if before != line { job.transferReceived = nil; job.transferExpected = nil }
            }
            if before != line { append(id, "\(source): \(Self.withoutSourceName(line, source))") }
        case .log(let details):
            append(id, "\(source): \(Self.withoutSourceName(details, source))")
        case .transfer(let received, let expected):
            // Updated in memory only: progress changes several times a second
            // and is meaningless after a relaunch.
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
            jobs[index].transferReceived = received
            jobs[index].transferExpected = expected > 0 ? expected : nil
        }
    }

    /// Only an HTTPS Hardcover artwork URL from the book card is auto-embedded.
    /// Source thumbnails and URLs with embedded credentials are not eligible.
    nonisolated static func hardcoverArtworkURL(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              host == "hardcover.app" || host.hasSuffix(".hardcover.app") else { return nil }
        return url
    }

    /// Display names only; details are already written to the activity log.
    nonisolated static func unavailableCatalogues(_ problems: [String]) -> [String] {
        Set(problems.compactMap { problem -> String? in
            guard let separator = problem.range(of: ": ") else { return nil }
            let name = String(problem[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }).sorted()
    }

    /// "A, B and C".
    static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// Sources often name themselves in their own messages; the log already
    /// prefixes the name, so "Lectulandia: Lectulandia: …" reads once.
    nonisolated static func withoutSourceName(_ message: String, _ source: String) -> String {
        var text = message
        if text.hasPrefix("\(source): ") { text.removeFirst(source.count + 2) }
        while text.hasPrefix("Error: ") { text.removeFirst("Error: ".count) }
        return text
    }

    /// Set at app launch to describe how source names
    /// are resolved; kept as a hook so this file builds on its own in checks.
    static var networkNote: (@MainActor () -> String?)?

    /// Set at app launch: true while the device has no connection. Queued books
    /// wait instead of failing every source, and start when it comes back.
    static var isOffline: (@MainActor () -> Bool)?

    /// Starts any waiting books; the app calls it when the connection returns.
    func resume() { startWorker() }

    private func startWorker() {
        guard jobs.contains(where: { $0.stage == .queued }) else { return }
        if Self.isOffline?() == true {
            for job in jobs where job.stage == .queued && job.statusText != Self.waitingForConnection {
                mutate(job.id) { $0.statusText = Self.waitingForConnection }
            }
            return
        }
        if !didLoadSources {
            guard bootstrap == nil else { return }
            bootstrap = Task { @MainActor [weak self] in
                guard let self else { return }
                await ExtensionStore.shared.ensureLoaded()
                self.didLoadSources = true
                self.bootstrap = nil
                self.startWorker()
            }
            return
        }
        while activeTasks.count < maxConcurrentDownloads,
              let next = jobs.filter({ $0.stage == .queued && activeTasks[$0.id] == nil })
                .min(by: { $0.createdAt < $1.createdAt })?.id {
            // Mark the slot claimed before starting its Task. Otherwise two
            // enqueues in the same actor turn could schedule the same book.
            state(next, .searching, "Starting background download…")
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                let sourceSession = ExtensionStore.shared.makeJobSession()
                if let copy = self.sourceCopies[next] {
                    await self.processSourceCopy(next, copy: copy, sourceSession: sourceSession)
                } else {
                    await self.process(next, sourceSession: sourceSession)
                }
                // Explicit async teardown is required for ephemeral WebKit
                // hosts on iOS. Never release a slot until its session closed.
                await sourceSession.close()
                self.finishJob(next)
            }
            activeTasks[next] = task
        }
    }

    private static let waitingForConnection = "Waiting for a connection…"

    private func finishJob(_ id: UUID) {
        activeTasks[id] = nil
        if let job = jobs.first(where: { $0.id == id }), job.stage.isActive {
            if Task.isCancelled {
                mutate(id) { $0.stage = .cancelled; $0.statusText = "Cancelled" }
            } else {
                fail(id, reason: "Download stopped unexpectedly. Retry to resume this book.")
            }
        }
        startWorker()
    }

    private func processSourceCopy(_ id: UUID, copy: ExtensionStore.Copy,
                                   sourceSession: ExtensionStore.JobSession) async {
        guard let job = jobs.first(where: { $0.id == id }), job.stage.isActive, !Task.isCancelled else { return }
        let store = LibraryStore.shared
        state(id, .downloading, "Downloading from \(copy.sourceName)…")
        do {
            let bookID = try await sourceSession.download(copy.result, from: copy.sourceID, into: store) { [weak self] value in
                Task { @MainActor in
                    guard let self, self.jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
                    if case .status(let message) = value, message.localizedCaseInsensitiveContains("import") {
                        self.state(id, .importing, message)
                    } else {
                        self.event(id, source: copy.sourceName, value: value)
                    }
                }
            }
            guard !Task.isCancelled, jobs.first(where: { $0.id == id })?.stage.isActive == true else {
                store.remove(bookID, temporary: true)
                return
            }
            store.update(bookID) { book in
                if let work = job.hardcoverBookID {
                    book.hardcoverBookID = work
                    book.hardcoverPages = job.hardcoverPages ?? book.hardcoverPages
                }
            }
            complete(id, bookID: bookID, existing: false)
        } catch {
            if !Task.isCancelled { fail(id, reason: error.localizedDescription) }
        }
    }

    private func process(_ id: UUID, sourceSession: ExtensionStore.JobSession) async {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let store = LibraryStore.shared
        // Source session is retained from the scheduler through discovery,
        // partner wait and final download, and explicitly closed afterwards.
        let language = BookLanguage.code(job.expectedLanguage) ?? BookLanguage.reading
        mutate(id) { $0.expectedLanguage = language }
        // Hardcover credits editors and translators too ("William Golding,
        // E.L. Epstein"); sources list the writer alone.
        let author = Self.primaryAuthor(job.author)
        if author != job.author { append(id, "Matching sources by the writer \(author) (credit: \(job.author))") }
        append(id, "Automatic EPUB language requirement: \(language) (edition metadata must agree)")
        // Whether source lookups used encrypted DNS: a timeout with it active
        // is not a DNS problem, and a 403 is always the server's own answer.
        if let note = Self.networkNote?() { append(id, note) }
        // Editions in another language often carry their own title ("Dune"
        // is "Duna" in Catalan). Search with Hardcover's edition title for the
        // chosen language too, and accept a copy under either title.
        var titles = [job.title]
        var editionTitle: String?
        if let chosen = job.editionTitle, !chosen.isEmpty {
            // Picked on the book page: the verified title of that edition.
            editionTitle = chosen
            append(id, "Edition chosen on the book page: \(chosen)")
        } else if let hcID = job.hardcoverBookID {
            let cacheKey = "\(hcID)|\(language)"
            if let cached = hardcoverEditionCache[cacheKey], cached.expires > Date() {
                editionTitle = cached.title
            } else {
                editionTitle = (try? await HardcoverClient.shared.edition(bookID: hcID, language: language))?
                    .title?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let value = editionTitle, !Self.isStandaloneEditionTitle(value) {
                    append(id, "Ignoring non-standalone edition metadata from Hardcover")
                    editionTitle = nil
                }
                hardcoverEditionCache[cacheKey] = (editionTitle, Date().addingTimeInterval(editionTitle == nil ? 90 : 600))
            }
        }
        if let value = editionTitle {
            let cleaned = BookAutoMatch.localizedEditionTitle(value, original: job.title)
            if cleaned != value {
                append(id, "Edition title \"\(value)\" also carries the original title; searching with \"\(cleaned)\"")
                editionTitle = cleaned
            }
        }
        if (editionTitle?.isEmpty ?? true) || BookAutoMatch.sameTitle(job.title, editionTitle ?? "") {
            if let translated = await openLibraryEditionTitle(title: job.title, author: author,
                                                             language: language) {
                editionTitle = BookAutoMatch.localizedEditionTitle(translated, original: job.title)
                append(id, "Verified translated title from Open Library metadata: \(editionTitle ?? translated)")
            }
        }
        if let editionTitle, !editionTitle.isEmpty,
           !AutomaticEPUBChoice.sameTitle(job.title, editionTitle) {
            guard !Task.isCancelled, jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
            mutate(id) { $0.editionTitle = editionTitle }
            titles.insert(editionTitle, at: 0)
            append(id, "Edition title in \(language): \(editionTitle) · searching with it first")
        }
        func knownTitle(_ candidate: String) -> Bool {
            titles.contains { AutomaticEPUBChoice.sameTitle($0, candidate) }
        }
        // A locally imported edition can retain a harmless series subtitle in
        // its own OPF title; don't download a duplicate because of that label.
        for local in store.books where
            knownTitle(local.title) &&
            AutomaticEPUBChoice.sameAuthor(author, local.author) {
            let package = local.format == .epub
                ? try? EPUBPackage.load(root: store.extractedURL(local)) : nil
            if BookLanguage.matches(package?.language, expected: language) == true {
                append(id, "Existing local EPUB \(local.id) has verified language \(package?.language ?? "?")")
                if local.hardcoverBookID == nil, let hcID = job.hardcoverBookID {
                    store.update(local.id) { book in
                        book.hardcoverBookID = hcID
                        book.hardcoverPages = job.hardcoverPages ?? book.hardcoverPages
                    }
                }
                complete(id, bookID: local.id, existing: true)
                return
            }
            append(id, "Not reusing local copy \(local.id): EPUB language \(package?.language ?? "unverified") does not verify as \(language); existing copy preserved")
        }

        state(id, .searching, "Searching enabled sources…")
        var names: (copies: [ExtensionStore.Copy], problems: [String], searched: [String]) = ([], [], [])
        for title in titles {
            let found = await sourceSession.findCopies(title: title, author: author,
                expectedLanguage: language,
                progress: { [weak self] name in
                    self?.state(id, .searching, titles.count > 1 ? "Searching \(name) for \(title)…" : "Searching \(name)…")
                },
                onEvent: { [weak self] name, value in
                    Task { @MainActor in self?.event(id, source: name, value: value) }
                })
            let seen = Set(names.copies.map(\.id))
            names.copies += found.copies.filter { !seen.contains($0.id) }
            names.problems += found.problems.filter { !names.problems.contains($0) }
            names.searched += found.searched.filter { !names.searched.contains($0) }
            // An exact EPUB under the requested edition's own language is
            // sufficient. Do not run another potentially 30-second catalogue
            // search using the unrelated English work title. Fall back to the
            // original title only if the translated title found no exact copy.
            if title != job.title && names.copies.contains(where: {
                $0.result.preferred?.format == "epub" &&
                BookAutoMatch.sameTitle(title, $0.result.title) &&
                AutomaticEPUBChoice.sameAuthor(author, $0.result.author) &&
                BookLanguage.matches($0.result.language, expected: language) != false
            }) {
                append(id, "Exact EPUB found under edition title \(title); skipping unrelated original-title search")
                break
            }
        }
        guard !Task.isCancelled,
              jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
        // Each source's failure was already logged once as it happened.

        state(id, .choosing, "Checking editions for language \(language)…")
        let identityMatches = names.copies.filter {
            $0.result.preferred?.format == "epub" &&
            knownTitle($0.result.title) &&
            AutomaticEPUBChoice.sameAuthor(author, $0.result.author)
        }
        for choice in identityMatches where
            BookLanguage.matches(choice.result.language, expected: language) == false {
            append(id, "Rejected \(choice.sourceName) record \(choice.result.id): source language \(choice.result.language ?? "unknown") differs from requested \(language)")
        }
        // Copies under the edition title first, then under the original title.
        var ranked: [ExtensionStore.Copy] = []
        for title in titles {
            for copy in AutomaticEPUBChoice.ranked(names.copies, title: title, author: author,
                                                   expectedLanguage: language)
            where !ranked.contains(where: { $0.id == copy.id }) {
                ranked.append(copy)
            }
        }
        append(id, "Found \(names.copies.count) nearby records, \(identityMatches.count) exact identity EPUBs, \(ranked.count) language-eligible candidate(s) for \(language)")
        guard !ranked.isEmpty else {
            for choice in names.copies.prefix(8) {
                append(id, "Nearby but not verified: \(choice.sourceName) record \(choice.result.id) · \(choice.result.title) - \(choice.result.author) · language \(choice.result.language ?? "unknown")")
            }
            let noLanguage = !identityMatches.isEmpty && identityMatches.allSatisfy {
                BookLanguage.matches($0.result.language, expected: language) == false
            }
            let inaccessible = names.problems.contains {
                $0.localizedCaseInsensitiveContains("free EPUB partner links could not be resolved") ||
                $0.localizedCaseInsensitiveContains("no accessible published") ||
                $0.localizedCaseInsensitiveContains("no downloadable links")
            }
            // A DNS/TLS failure happens before the catalogue can be searched.
            // Do not report it as a missing title, wrong language or absent EPUB.
            let connectionFailure = names.copies.isEmpty && names.problems.contains { problem in
                let descriptions = [
                    "hostname could not be found", "could not resolve host", "dns lookup",
                    "a tls error", "secure connection to fail", "certificate verification",
                    "network connection was lost", "network is unreachable",
                    "could not connect to the server", "connection reset",
                    "connection timed out", "request timed out", "timed out"
                ]
                return descriptions.contains { problem.localizedCaseInsensitiveContains($0) }
            }
            if inaccessible {
                append(id, "Matching catalogue entries were located but no source published a usable free EPUB link. This is source availability, not a title or language mismatch.")
                for problem in names.problems { append(id, "Source detail: \(problem)") }
            }
            if connectionFailure {
                append(id, "Source network failure: DNS, TLS, lost connection or timeout occurred before an EPUB edition could be verified. Check the source in Safari on this device; review network and DNS/VPN settings if it fails there too.")
            }
            // Do not call a search conclusive if a provider failed even once:
            // a source can answer one title variant and reject the other.
            let unavailable = Self.unavailableCatalogues(names.problems)
            if !unavailable.isEmpty, !inaccessible {
                if names.searched.isEmpty, connectionFailure {
                    fail(id, reason: "Couldn't reach \(Self.list(unavailable)). No EPUB availability or language could be verified. Check your connection or try again later.")
                } else {
                    fail(id, reason: "Couldn't finish checking \(Self.list(unavailable)). No matching \(language) EPUB was verified. Try again later or choose a source manually.")
                }
                return
            }
            if names.copies.isEmpty, !names.searched.isEmpty, !inaccessible {
                fail(id, reason: "Not found on \(Self.list(names.searched)).")
                return
            }
            fail(id, reason: noLanguage
                ? "No EPUB confirmed in \(language) was found. Other-language editions will not be imported automatically; select a different language and retry if desired."
                : (inaccessible
                   ? "Matching book listings exist, but the enabled sources have no accessible free EPUB link for the requested language (\(language)). Retry later or choose a source; Folio will not bypass site restrictions."
                   : (connectionFailure
                      ? "Cannot reach the book sources (DNS, TLS or network connection failure). No EPUB availability or language could be verified. Check the source websites in Safari on this device and try another network or retry later."
                      : (names.problems.isEmpty
                         ? (titles.count == 1
                            ? "No matching EPUB found by the original title in \(language); a translated edition title was not verified. Try searching by the published \(language) title or retry when metadata providers are available."
                            : "No matching EPUB listing in \(language). Try refining the book title, or select a different language if you want another edition.")
                         : (names.copies.isEmpty
                            ? "Sources could not complete a search for an EPUB in \(language). Check the activity log, then retry."
                            : "Found \(names.copies.count) listing(s) near this title, but none is a verified \(language) EPUB of this book. Choose Source to pick one by hand.")))))
            return
        }

        let verifiedHardcover = job.hardcoverBookID.flatMap { $0 > 0 ? (id: $0, pages: job.hardcoverPages) : nil }
        var cover: (id: Int, url: URL)?
        if let work = verifiedHardcover {
            if let cached = Self.hardcoverArtworkURL(job.cover) { cover = (work.id, cached) }
            else if let resolved = await HardcoverClient.shared.artworkURL(bookID: work.id),
                    resolved.scheme?.lowercased() == "https", resolved.user == nil, resolved.password == nil {
                // Returned by Hardcover for the exact linked work, not by a source listing.
                cover = (work.id, resolved)
            }
        }
        let acceptableTitles = titles
        let validateEPUB: @Sendable (String, String, String?) throws -> Void = { title, creator, declaredLanguage in
            guard acceptableTitles.contains(where: { AutomaticEPUBChoice.sameTitle($0, title) }),
                  AutomaticEPUBChoice.sameAuthor(author, creator) else {
                throw NSError(domain: "Folio", code: 51,
                              userInfo: [NSLocalizedDescriptionKey: "EPUB title or author does not match the requested work."])
            }
            guard BookLanguage.matches(declaredLanguage, expected: language) == true else {
                throw NSError(domain: "Folio", code: 52,
                              userInfo: [NSLocalizedDescriptionKey: "EPUB declares \(declaredLanguage ?? "no verifiable language"), requested \(language)."])
            }
        }
        var reasons: [String] = []
        for (index, choice) in ranked.enumerated() {
            guard !Task.isCancelled,
                  jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
            let detail = "Copy \(index + 1) of \(ranked.count) · \(choice.sourceName)"
            state(id, .downloading, "Downloading \(detail)…")
            append(id, "Trying \(choice.sourceName) record \(choice.result.id): \(choice.result.title) - \(choice.result.author); listed language \(choice.result.language ?? "unknown"), required \(language)")
            if BookLanguage.matches(choice.result.language, expected: language) == nil {
                append(id, "Source did not verify edition language; the EPUB's own package metadata must confirm \(language) after download")
            }
            if let count = choice.result.downloadCount {
                append(id, "Selected provider-reported popularity: \(count) downloads")
            } else {
                append(id, "Provider has no verified download count; using exact metadata and stable ranking")
            }
            do {
                let imported = try await sourceSession.download(choice.result, from: choice.sourceID, into: store,
                    validateEPUB: validateEPUB, hardcoverCover: cover, verifiedHardcover: verifiedHardcover,
                    onEvent: { [weak self] value in
                        Task { @MainActor in
                            guard let self else { return }
                            if case .status(let message) = value,
                               message.localizedCaseInsensitiveContains("import") {
                                self.state(id, .importing, message)
                            } else {
                                self.event(id, source: choice.sourceName, value: value)
                            }
                        }
                    })
                if Task.isCancelled ||
                    jobs.first(where: { $0.id == id })?.stage.isActive != true {
                    store.remove(imported, temporary: true)
                    return
                }
                append(id, "Verified EPUB title, author and declared language \(language) before import")
                complete(id, bookID: imported, existing: false)
                return
            } catch {
                if Task.isCancelled { return }
                let reason = "\(choice.sourceName), \(choice.result.title): \(error.localizedDescription)"
                reasons.append(reason)
                append(id, reason)
            }
        }
        fail(id, reason: "No matching EPUB could be downloaded. \(reasons.last ?? "All available source links failed.")")
    }

    private func complete(_ id: UUID, bookID: UUID, existing: Bool) {
        guard jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
        mutate(id) { job in
            job.importedBookID = bookID
            job.stage = .completed
            job.statusText = existing ? "Already in your library · ready to read" : "Download complete · ready to read"
            job.error = nil
        }
        append(id, existing ? "Found existing local copy" : "Added the downloaded file to the library")
        if let job = jobs.first(where: { $0.id == id }) {
            NotificationCenter.default.post(name: .folioDownloadReady, object: nil,
                                            userInfo: ["jobID": id, "bookID": bookID, "title": job.displayTitle(importedTitle: LibraryStore.shared.book(bookID)?.title)])
        }
    }

    private func fail(_ id: UUID, reason: String) {
        guard jobs.first(where: { $0.id == id })?.stage.isActive == true else { return }
        mutate(id) { job in
            job.stage = .failed
            job.statusText = "Could not download this book"
            job.error = reason
        }
        append(id, "ERROR: \(reason)")
        if let job = jobs.first(where: { $0.id == id }) {
            NotificationCenter.default.post(name: .folioDownloadFailed, object: nil,
                                            userInfo: ["jobID": id, "title": job.title])
        }
    }
}
