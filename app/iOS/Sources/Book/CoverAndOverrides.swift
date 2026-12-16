import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Edits to books outside the library

/// Changes the reader made to a Hardcover book they don't own a file for: kept on
/// this device and shown wherever the book appears, without touching Hardcover.
struct FolioBookOverride: Codable, Hashable {
    var title: String?
    var authors: String?
    var summary: String?
    var coverURL: URL?
    var publisher: String?
    var year: Int?
    var pages: Int?
    var language: String?
    var isbn: String?
    var series: String?
    var seriesIndex: Double?
    var genres: [String]?

    var isEmpty: Bool { self == FolioBookOverride() }
}

/// The edition a book page showed for a work you don't own a file for.
/// A book's real edition titles in one language, to show its best-formed one.
struct FolioEditionTitles: Codable, Hashable {
    var language: String
    var titles: [String]
    var fetched: Date
}

struct FolioShownEdition: Codable, Hashable {
    var editionID: Int?
    var title: String?
    var coverURL: URL?
}

@Observable
@MainActor
final class FolioBookOverrides {
    static let shared = FolioBookOverrides()
    private static let defaultsKey = "folio.bookOverrides"

    private static let shownKey = "folio.book.shownEditions"

    private(set) var items: [Int: FolioBookOverride] = [:] { didSet { forget() } }
    /// The edition each book page last showed, so every list shows that same one.
    private(set) var shown: [Int: FolioShownEdition] = [:] { didSet { forget() } }
    private static let editionTitlesKey = "folio.book.editionTitles.v2"
    /// Real edition titles of books in the reading language (see `bestTitle`).
    private var editionTitles: [String: [Int: FolioEditionTitles]] = [:] { didSet { forget() } }
    /// `apply`'s answers since the library, the downloads or these edits last
    /// changed. Every cover tile asks while it draws, and working one out
    /// matches titles across the whole library and checks the disk.
    @ObservationIgnored private var applied: [HCBook: HCBook] = [:]
    /// The same for `libraryCopy` (rows filter out books you own while they draw).
    @ObservationIgnored private var copies: [HCBook: LocalBook?] = [:]
    @ObservationIgnored private var watchingSources = false
    @ObservationIgnored private var pendingTitleIDs: [String: Set<Int>] = [:]
    @ObservationIgnored private var inFlightTitleIDs: [String: Set<Int>] = [:]
    @ObservationIgnored private var retryTitlesAfter: [String: [Int: Date]] = [:]
    @ObservationIgnored private var titleFetch: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([Int: FolioBookOverride].self, from: data) {
            items = saved
        }
        if let data = UserDefaults.standard.data(forKey: Self.shownKey),
           let saved = try? JSONDecoder().decode([Int: FolioShownEdition].self, from: data) {
            shown = saved
        }
        if let data = UserDefaults.standard.data(forKey: Self.editionTitlesKey) {
            if let saved = try? JSONDecoder().decode([String: [Int: FolioEditionTitles]].self, from: data) {
                editionTitles = saved

            }
        }
    }

    /// The book's title as its edition in the reading language is published:
    /// "The Way of Kings" and "CAMINO DE LOS REYES (EL ARCHIVO DE LAS TORMENTAS
    /// 1)" both show as "El camino de los reyes". Titles are picked among the
    /// book's real edition titles, never rewritten. They are fetched once, in
    /// batches, the first time the book shows anywhere. Reading in English,
    /// only a messy title is replaced.
    func bestTitle(_ title: String, for id: Int, language: String = BookLanguage.reading) -> String {
        guard id > 0 else { return title }
        guard language != "en" || EditionTitle.penalty(title) > 0 else { return title }
        return EditionTitle.languageTitle(title, among: titles(for: id, language: language))
    }

    /// Never a bilingual title ("Divergente / Divergent") for a book you don't
    /// own: the work's own title shows instead.
    func singleLanguage(_ title: String, of book: HCBook?) -> String {
        guard let book else { return title }
        return EditionTitle.singleLanguage(title, among: [book.title] + (book.alternateTitles ?? []))
    }

    func downloadedTitle(_ book: LocalBook) -> String {
        let hint = DownloadQueue.shared.imports.first {
            $0.importedBookID == book.id && $0.editionTitle != nil
        }?.editionTitle
        var candidates = hint.map { [$0] } ?? []
        if let id = book.hardcoverBookID, id > 0, let language = BookLanguage.code(book.language) {
            candidates += titles(for: id, language: language)
        }
        return EditionTitle.best(book.title, among: candidates)
    }

    private func titles(for id: Int, language: String) -> [String] {
        let known = editionTitles[language]?[id]
        if known.map({ $0.fetched < Date().addingTimeInterval(-30 * 86_400) }) ?? true {
            requestEditionTitles(id, language: language)
        }
        return known?.titles ?? []
    }

    private func requestEditionTitles(_ id: Int, language: String) {
        guard inFlightTitleIDs[language]?.contains(id) != true,
              (retryTitlesAfter[language]?[id] ?? .distantPast) <= Date(),
              pendingTitleIDs[language, default: []].insert(id).inserted else { return }
        guard titleFetch == nil else { return }
        // Called while views draw: gather the screen's books, then ask once.
        titleFetch = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            await self?.fetchEditionTitles()
        }
    }

    private func fetchEditionTitles() async {
        while true {
            guard let (language, ids) = pendingTitleIDs.first else { titleFetch = nil; return }
            let batch = Set(ids.sorted().prefix(10))
            let remaining = ids.subtracting(batch)
            pendingTitleIDs[language] = remaining.isEmpty ? nil : remaining
            inFlightTitleIDs[language] = batch
            let found = try? await HardcoverClient.shared.editionTitles(bookIDs: batch.sorted(), language: language)
            inFlightTitleIDs[language] = nil
            guard let found else {
                let retryAfter = Date().addingTimeInterval(30)
                for id in batch { retryTitlesAfter[language, default: [:]][id] = retryAfter }
                FolioLog.log("edition titles failed for \(batch.count) book(s)", "titles")
                continue
            }
            let now = Date()
            for id in batch {
                retryTitlesAfter[language]?[id] = nil
                editionTitles[language, default: [:]][id] = FolioEditionTitles(
                    language: language, titles: found[id] ?? [], fetched: now)
            }
            FolioLog.log("edition titles for \(found.count) book(s)", "titles")
            if let data = try? JSONEncoder().encode(editionTitles) {
                UserDefaults.standard.set(data, forKey: Self.editionTitlesKey)
            }
        }
    }

    func shownEdition(for id: Int) -> FolioShownEdition? { shown[id] }

    /// Remembers the edition a book page showed (title and cover, without edits).
    func recordShown(_ edition: FolioShownEdition, for id: Int) {
        guard id > 0, shown[id] != edition else { return }
        shown[id] = edition
        if let data = try? JSONEncoder().encode(shown) {
            UserDefaults.standard.set(data, forKey: Self.shownKey)
        }
    }

    /// The library copy that stands for a book from Hardcover, Open Library or a
    /// list: one linked to it, else a finished download of it, else any copy
    /// whose title matches a title the book is known by (its edition titles in
    /// any language, the parts of a bilingual title, its alternate titles).
    /// So the Spanish file "Balada de pájaros cantores y serpientes" stands for
    /// "The Ballad of Songbirds and Snakes", and "Juramentada" for
    /// "Juramentada / Oathbringer", even when the file is linked to Hardcover's
    /// separate record of the translation.
    func libraryCopy(of book: HCBook) -> LocalBook? {
        touchSources()
        if let hit = copies[book] { return hit }
        let copy = findLibraryCopy(of: book)
        if copies.count > 2_000 { copies.removeAll() }
        copies[book] = .some(copy)
        return copy
    }

    private func findLibraryCopy(of book: HCBook) -> LocalBook? {
        let library = LibraryStore.shared
        if book.id > 0 {
            if let linked = library.books.first(where: { $0.hardcoverBookID == book.id }) { return linked }
            if let job = DownloadQueue.shared.imports.first(where: {
                $0.completed && $0.hardcoverBookID == book.id
            }), let copy = library.book(job.importedBookID) { return copy }
        }
        let titles = knownTitles(of: book)
        if let copy = library.ownedCopy(titles: titles, author: book.authors) { return copy }
        // A finished download whose file came with another title ("Crónicas
        // marcianas" for "The Martian Chronicles").
        let jobs = DownloadQueue.shared.imports.filter(\.completed)
        guard !jobs.isEmpty else { return nil }
        for job in jobs where LibraryMatch.same(titles: [job.title] + (job.editionTitle.map { [$0] } ?? []),
                                                author: job.author, as: titles, by: book.authors) {
            if let copy = library.book(job.importedBookID) { return copy }
        }
        return nil
    }

    /// Every title a book is known by: its own, the edition shown, alternate
    /// titles and the edition titles already fetched for it in any language.
    func knownTitles(of book: HCBook) -> [String] {
        var titles = [book.title] + (book.editionTitle.map { [$0] } ?? []) + (book.alternateTitles ?? [])
        if book.id > 0 {
            if let shown = shown[book.id]?.title { titles.append(shown) }
            for byBook in editionTitles.values { titles += byBook[book.id]?.titles ?? [] }
        }
        var seen = Set<String>()
        return titles.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func override(for id: Int) -> FolioBookOverride? { items[id] }

    func set(_ override: FolioBookOverride?, for id: Int) {
        items[id] = override?.isEmpty == false ? override : nil
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        FolioSyncedValues.changed()
    }

    /// Folio Sync: your edits to books outside the library, as one JSON value.
    /// Covers picked from Files go out under an address every device shares.
    var syncJSON: String? {
        FolioSyncedJSON.encode(items.mapValues { o in
            var o = o
            o.coverURL = o.coverURL.map(FolioCloudSync.sharedPictureURL)
            return o
        })
    }

    /// Folio Sync: the edition each book page showed, so lists match everywhere.
    var shownSyncJSON: String? { shown.isEmpty ? nil : FolioSyncedJSON.encode(shown) }

    /// Takes another device's shown editions over this one's, keeping the rest.
    func adoptShown(_ json: String) {
        guard let theirs: [Int: FolioShownEdition] = FolioSyncedJSON.decode(json) else { return }
        shown.merge(theirs) { _, new in new }
        if let data = try? JSONEncoder().encode(shown) {
            UserDefaults.standard.set(data, forKey: Self.shownKey)
        }
    }

    /// Takes another device's edits.
    func adoptSynced(_ json: String) {
        guard let theirs: [Int: FolioBookOverride] = FolioSyncedJSON.decode(json) else { return }
        items = theirs.mapValues { o in
            var o = o
            o.coverURL = o.coverURL.map(FolioCloudSync.localPictureURL)
            return o
        }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    /// The book as the reader edited it.
    /// The book as you have it: your library copy's own title and cover when
    /// you own it (often a translated edition, "Nacidos de la bruma"), then
    /// your own edits on top. Ratings and other work-wide numbers stay the
    /// work's. Like a bookstore app, the edition you own is the one you see.
    func apply(_ book: HCBook) -> HCBook {
        touchSources()
        if let hit = applied[book] { return hit }
        let out = resolve(book)
        if applied.count > 2_000 { applied.removeAll() }
        applied[book] = out
        return out
    }

    /// The calling view still depends on everything a remembered answer came from.
    private func touchSources() {
        _ = items
        _ = shown
        _ = editionTitles
        _ = LibraryStore.shared.data
        _ = DownloadQueue.shared.imports
        watchSources()
    }

    /// Forgets the remembered answers when the library or the finished downloads change.
    private func watchSources() {
        guard !watchingSources else { return }
        watchingSources = true
        withObservationTracking {
            _ = LibraryStore.shared.data
            _ = DownloadQueue.shared.imports
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.forget()
                self?.watchingSources = false
            }
        }
    }

    private func forget() {
        applied.removeAll()
        copies.removeAll()
    }

    private func resolve(_ book: HCBook) -> HCBook {
        var out = book
        let library = LibraryStore.shared
        let owned = libraryCopy(of: book)
        if let local = owned {
            let title = downloadedTitle(local).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                out.title = title
                out.editionTitle = title
            }
            if let cover = library.coverURL(local), FileManager.default.fileExists(atPath: cover.path) {
                out.imageURL = cover
            }
        } else if let edition = shown[book.id], book.editionID == nil || book.editionID == edition.editionID {
            // Not owned: the edition its book page shows ("El nombre del viento").
            if let title = edition.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
               !BookAutoMatch.sameTitle(title, book.title) {
                out.title = title
                out.editionTitle = title
            }
            if let cover = edition.coverURL { out.imageURL = cover }
        }
        // Your own file keeps its title (it may be another language's
        // edition); every other book shows its reading-language edition title.
        if owned == nil {
            out.title = singleLanguage(bestTitle(out.title, for: book.id), of: book)
        }
        guard let o = items[book.id] else { return out }
        if let title = o.title { out.title = title }
        if let authors = o.authors { out.authors = authors }
        if let summary = o.summary { out.description = summary }
        if let cover = o.coverURL { out.imageURL = cover }
        if let year = o.year { out.year = year }
        if let pages = o.pages { out.pages = pages }
        return out
    }
}


// MARK: - Press-and-hold cover preview

/// Press and hold a cover to see it large. This is the system context menu with
/// a custom preview (as in Photos and Books): iOS owns the gesture, the haptic,
/// the lift and blur, and scroll cancellation, so it never fights a scroll view,
/// never sticks on screen, and works the same inside sheets.
struct FolioCoverPreviewMenu: ViewModifier {
    enum ArtworkKind {
        case cover, authorPortrait

        var liftShape: AnyShape {
            switch self {
            case .cover: AnyShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            case .authorPortrait: AnyShape(Circle())
            }
        }

        var shareTitle: String {
            switch self {
            case .cover: String(localized: "Cover")
            case .authorPortrait: String(localized: "Author portrait")
            }
        }

        var filename: String {
            switch self {
            case .cover: "Cover.jpg"
            case .authorPortrait: "Author Portrait.jpg"
            }
        }
    }

    let fileURL: URL?
    let remoteURL: URL?
    var kind: ArtworkKind = .cover

    @ViewBuilder
    func body(content: Content) -> some View {
        if fileURL == nil && remoteURL == nil {
            content
        } else {
            #if os(iOS)
            content
                .contentShape(.contextMenuPreview, kind.liftShape)
                .contextMenu { actions } preview: {
                    FolioCoverPreview(fileURL: fileURL, remoteURL: remoteURL)
                }
            #else
            content.contextMenu { actions }
            #endif
        }
    }

    @ViewBuilder
    private var actions: some View {
        ShareLink(item: FolioCoverTransfer(fileURL: fileURL, remoteURL: remoteURL, filename: kind.filename),
                  preview: SharePreview(kind.shareTitle)) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        #if os(iOS)
        Button("Copy", systemImage: "doc.on.doc") {
            Task {
                if let image = await FolioImageCache.shared.loadLarge(fileURL: fileURL, remoteURL: remoteURL) {
                    UIPasteboard.general.image = image
                }
            }
        }
        #endif
    }
}

/// The enlarged cover inside the context menu. It opens at once with the copy
/// already on screen, at its final size, and sharpens when the large one arrives,
/// so the preview never jumps or waits on the network.
struct FolioCoverPreview: View {
    let fileURL: URL?
    let remoteURL: URL?
    @State private var large: UIImage?

    private var cache: FolioImageCache { .shared }

    private var shown: UIImage? {
        large
            ?? cache.largeInMemory(fileURL: fileURL, remoteURL: remoteURL)
            ?? fileURL.flatMap { cache.localCoverInMemory($0) }
            ?? remoteURL.flatMap { cache.memoryHit($0) }
    }

    /// Fits the cover's own shape (a book's 2:3 until one is known) in 320×500 points.
    private var size: CGSize {
        let aspect: CGFloat = shown.map { $0.size.height > 0 ? $0.size.width / $0.size.height : 2 / 3 } ?? 2 / 3
        let maxWidth: CGFloat = 320, maxHeight: CGFloat = 500
        let width = min(maxWidth, maxHeight * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    var body: some View {
        let size = size
        ZStack {
            if let image = shown {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                FolioTheme.paper
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .task(id: fileURL?.path ?? remoteURL?.absoluteString) {
            if large == nil {
                large = await cache.loadLarge(fileURL: fileURL, remoteURL: remoteURL)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A cover handed to the share sheet; read at full detail only when shared.
struct FolioCoverTransfer: Transferable {
    let fileURL: URL?
    let remoteURL: URL?
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .jpeg) { cover in
            guard let image = await FolioImageCache.shared.loadLarge(fileURL: cover.fileURL, remoteURL: cover.remoteURL),
                  let data = image.jpegData(compressionQuality: 0.9) else { throw CocoaError(.fileReadUnknown) }
            return data
        }
        .suggestedFileName { $0.filename }
    }
}

extension View {
    /// Keep the original framing of the photo in the preview; only the lifted thumbnail is round.
    func folioAuthorPortraitPeek(url: URL) -> some View {
        modifier(FolioCoverPreviewMenu(fileURL: nil, remoteURL: url, kind: .authorPortrait))
    }

    /// Hold to see the cover large, with Share and Copy underneath.
    func folioCoverPeek(fileURL: URL? = nil, remoteURL: URL?) -> some View {
        modifier(FolioCoverPreviewMenu(fileURL: fileURL, remoteURL: remoteURL))
    }
}
