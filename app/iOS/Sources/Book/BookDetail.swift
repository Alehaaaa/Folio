import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A single native detail experience for a library file, a Hardcover result,
/// or a Hardcover result that is already represented in the local library.
struct FolioMobileBookDetail: View {
    private let localBookID: UUID?
    private let initialRemote: HCBook?

    @Environment(LibraryStore.self) private var library
    @Environment(HardcoverClient.self) private var hardcover
    @Environment(FolioMobileNavigation.self) private var navigation
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss
    @Environment(DownloadQueue.self) private var downloads
    @State private var selectedVersionID: UUID?
    @State private var managingVersions = false
    @State private var editingVersion: LocalBook?
    @State private var removingVersion: LocalBook?
    @State private var remoteDetails: HCBook?
    @State private var cachedShelfBook: HCUserBook?
    @State private var cachedShelfSession: UUID?
    private var myHardcoverBook: HCUserBook? {
        get { cachedShelfSession == hardcover.session && hardcover.isConnected ? cachedShelfBook : nil }
        nonmutating set {
            cachedShelfSession = hardcover.session
            cachedShelfBook = newValue
        }
    }
    @State private var bookSeries: [HCBookSeries] = []
    @State private var seriesEntries: [HCSeriesBook] = []
    /// The series as Wikidata knows it, once looked up; it wins over Hardcover's.
    @State private var openSeries: [HCBookSeries]?
    @State private var openSeriesChecked = false
    /// Hardcover's genres for this book, from the page request.
    @State private var pageGenres: [String] = []
    @State private var stats: HCBookStats?
    @State private var edition: HCEdition?
    /// Languages this book has editions in, from Hardcover, with each one's title.
    @State private var editionLanguages: [(code: String, title: String?)] = []
    /// The language chosen for downloading, when it isn't the default.
    @State private var downloadLanguage: String?
    @State private var topReviews: [HCReview] = []
    /// The Ratings & Reviews card is waiting for Hardcover: it shows placeholders.
    @State private var ratingsLoading = false
    /// The book whose page request has come back, so a snapshot never saves half a page.
    @State private var loadedPageID: Int?
    /// The book whose page request has finished, whether it worked or not.
    @State private var settledPageID: Int?
    @State private var moreByAuthor: [HCBook] = []
    @State private var similar: [HCBook] = []
    /// How many editions Hardcover has of this book.
    @State private var editionsCount: Int?
    /// Characters from Hardcover, else Wikidata.
    @State private var hardcoverCharacters: [String] = []
    /// Awards and characters from Wikidata.
    @State private var workFacts = FolioWorkFacts()
    @State private var remoteProgress = 0.0
    /// The Hardcover record found for a book that arrived without one (an
    /// unlinked library file or a Goodreads shelf entry).
    @State private var resolvedID: Int?
    @State private var editingMetadata = false
    @State private var fixingMetadata = false
    @State private var editingRemote = false
    @Environment(FolioBookOverrides.self) private var overrides
    @Environment(FolioMyRatings.self) private var ratings
    @State private var choosingHardcover = false
    @State private var choosingSource = false
    @State private var deletingLocal = false
    @State private var removingHardcoverShelf = false
    @State private var resettingProgress = false
    @State private var aboutExpanded = false
    @State private var busy = false
    @State private var notice: String?
    @State private var noticeIsError = false

    init(bookID: UUID) {
        localBookID = bookID
        initialRemote = nil
        if let id = LibraryStore.shared.book(bookID)?.hardcoverBookID { restore(FolioBookPageCache.load(id)) }
    }

    init(book: HCBook) {
        localBookID = nil
        initialRemote = book
        _remoteDetails = State(initialValue: book)
        if book.id > 0 { restore(FolioBookPageCache.load(book.id)) }
    }

    /// Open with the last data shown for this book, so nothing pops in later.
    private mutating func restore(_ snapshot: FolioBookPageCache.Snapshot?) {
        guard let snapshot else { return }
        let page = snapshot.page
        if let book = page.book { _remoteDetails = State(initialValue: book) }
        let userBook = page.userBook
        _stats = State(initialValue: page.stats)
        _edition = State(initialValue: page.edition)
        _bookSeries = State(initialValue: page.series)
        _pageGenres = State(initialValue: page.genres ?? [])
        _editionLanguages = State(initialValue: (page.languages ?? []).map { ($0.code, $0.title) })
        _seriesEntries = State(initialValue: snapshot.seriesBooks)
        _topReviews = State(initialValue: snapshot.reviews)
        _moreByAuthor = State(initialValue: snapshot.moreByAuthor ?? [])
        _similar = State(initialValue: snapshot.similar ?? [])
        if let total = page.book?.pages ?? page.edition?.pages, total > 0 {
            _remoteProgress = State(initialValue: min(1, Double(userBook?.progressPages ?? 0) / Double(total)))
        }
    }

    private var local: LocalBook? {
        if let selectedVersionID, let selected = library.book(selectedVersionID) { return selected }
        if let localBookID { return library.book(localBookID) }
        guard let remote = initialRemote else { return nil }
        if let copy = overrides.libraryCopy(of: remote) { return copy }
        // The full record knows more titles (Open Library books opened from
        // Home are matched to Hardcover once the page loads).
        if let details = remoteDetails, details.id == remote.id || details.id == resolvedID,
           let copy = overrides.libraryCopy(of: details) { return copy }
        if let resolvedID, remoteDetails?.id != resolvedID,
           let linked = library.books.first(where: { $0.hardcoverBookID == resolvedID }) { return linked }
        return nil
    }

    private var linkedID: Int? {
        local?.hardcoverBookID ?? initialRemote.flatMap { $0.id > 0 ? $0.id : nil } ?? resolvedID
    }

    private var remote: HCBook? {
        guard let linkedID else { return nil }
        if remoteDetails?.id == linkedID { return remoteDetails }
        return initialRemote?.id == linkedID ? initialRemote : nil
    }

    /// The edition this page was opened for from search ("El nombre del viento"),
    /// for books outside the library. Ratings, series and shelves stay the work's.
    /// Opened from a list, it keeps the edition this page showed last time, so the
    /// page and every list agree on one edition.
    private var requestedEditionID: Int? {
        guard local == nil else { return nil }
        if let id = initialRemote?.editionID { return id }
        return linkedID.flatMap { overrides.shownEdition(for: $0)?.editionID }
    }
    private var requestedEditionTitle: String? {
        local == nil ? initialRemote?.editionTitle.flatMap { $0.isEmpty ? nil : $0 } : nil
    }

    private var matchedEdition: HCEdition? {
        guard local == nil, let edition else { return nil }
        if let id = requestedEditionID, edition.id == id { return edition }
        if let wanted = requestedEditionTitle, BookAutoMatch.sameTitle(wanted, edition.title ?? "") { return edition }
        return nil
    }

    /// The edition the page shows: the one searched for, else the reader's language.
    private var shownEdition: HCEdition? { matchedEdition ?? languageEdition }

    /// The work's own title, when the page shows an edition under another one.
    private var originalTitle: String? {
        guard local == nil, edits?.title == nil, let work = remote?.title, !work.isEmpty,
              !BookAutoMatch.sameTitle(work, title) else { return nil }
        return work
    }

    /// The edition in the reader's language, for books outside the library.
    private var languageEdition: HCEdition? {
        guard local == nil, let edition, let code = BookLanguage.code(edition.language),
              code != "en", code == BookLanguage.reading else { return nil }
        return edition
    }

    /// The reader's own edits to a book outside the library.
    private var edits: FolioBookOverride? {
        guard local == nil, let linkedID else { return nil }
        return overrides.override(for: linkedID)
    }

    /// The cover to show: the reader's choice, the language edition's, else the work's.
    private var remoteCover: URL? {
        // The same order as Home's reading shelf: your edit, the edition on your shelf,
        // the edition in your language, then the work's cover.
        edits?.coverURL ?? (local == nil ? myHardcoverBook?.book.imageURL : nil)
            ?? shownEdition?.imageURL ?? googleEdition?.imageURL ?? (remote ?? initialRemote)?.imageURL
    }

    /// A translation found on Google Books keeps its own cover once the page has
    /// matched it to the original work on Hardcover.
    private var googleEdition: HCBook? {
        guard local == nil, let initialRemote, FolioGoogleBooks.isGoogle(initialRemote) else { return nil }
        return initialRemote
    }

    private var title: String {
        if let local { return overrides.downloadedTitle(local) }
        if let edited = edits?.title { return edited }
        let shown = shownEdition?.title.flatMap { $0.isEmpty ? nil : $0 }
            ?? requestedEditionTitle ?? remote?.title ?? initialRemote?.title ?? "Book"
        let best = overrides.bestTitle(shown, for: linkedID ?? 0)
        return overrides.singleLanguage(overrides.singleLanguage(best, of: remote), of: initialRemote)
    }
    private var author: String { local?.author ?? edits?.authors ?? remote?.authors ?? initialRemote?.authors ?? "" }
    private var pages: Int? {
        // Progress counts the pages of the edition Hardcover records it against.
        let editionPages = editionID != nil && edition?.id == editionID ? edition?.pages : nil
        return local?.hardcoverPages ?? edits?.pages ?? editionPages ?? remote?.pages ?? edition?.pages
    }
    /// The pages shown on the page: the downloaded file's own count first,
    /// then the fetched details. Hardcover progress keeps using `pages`.
    private var shownPages: Int? { local?.filePageCount ?? pages }
    private var overview: String? {
        let value = local?.summary?.plainText ?? edits?.summary ?? (remote ?? remoteDetails ?? initialRemote)?.description?.plainText
        return value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : value
    }

    /// The byline as author pages: Hardcover ids when known, names otherwise.
    private var authorRoutes: [FolioMobileAuthorRoute] {
        if let refs = remote?.authorRefs, !refs.isEmpty {
            return refs.map { FolioMobileAuthorRoute(name: $0.name, id: $0.id) }
        }
        return FolioAuthorNames.split(author).map { FolioMobileAuthorRoute(name: $0, id: nil) }
    }

    /// Status shown on the single status control: the one you chose (here or on
    /// another device), else Hardcover's shelf, else the library's.
    private var currentStatus: HCStatus? {
        if let mine = FolioBookStates.shared.status(for: shownBook) { return mine }
        return myHardcoverBook?.status ?? local?.status.hardcover
    }

    private var canSyncHardcover: Bool { linkedID != nil && hardcover.isConnected }

    private var matchingDownload: DownloadJob? {
        let titles = [title] + (initialRemote.map { overrides.knownTitles(of: $0) } ?? [])
        return downloads.jobs.first(where: {
            (linkedID != nil && $0.hardcoverBookID == linkedID) ||
            LibraryMatch.same(titles: [$0.title] + ($0.editionTitle.map { [$0] } ?? []), author: $0.author,
                              as: titles, by: author)
        })
    }

    var body: some View {
        ScrollView {
            if localBookID != nil && local == nil {
                ContentUnavailableView("Book Unavailable", systemImage: "book.closed")
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    hero
                    primaryActions
                    readingCard
                    if let notice {
                        Label(notice, systemImage: noticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(noticeIsError ? FolioTheme.danger : FolioTheme.success)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let overview, !overview.isEmpty { about(overview) }
                    ratingsCard
                    seriesSection
                    recommendationRows
                    if let linkedID, linkedID > 0, hardcover.isConnected {
                        FolioMobileBookListsRow(bookID: linkedID)
                    }
                    detailsSection
                    if let local, !library.data.collections.isEmpty { collectionsSection(local) }
                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(title)
        .folioScreen()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { detailToolbar }
        .sheet(isPresented: $managingVersions) { versionsSheet }
        .sheet(isPresented: $editingMetadata) {
            if let local {
                FolioMobileEditDetails(bookID: local.id)
                    .folioSheetSize(width: 620, height: 640)
            }
        }
        .sheet(isPresented: $editingRemote) {
            FolioMobileEditDetails(remote: shownBook, editionID: editionID)
                .folioSheetSize(width: 620, height: 640)
        }
        .sheet(isPresented: $choosingHardcover) {
            if let local {
                FolioMobileHardcoverLinkSheet(bookID: local.id)
                    .folioSheetSize(width: 560, height: 520)
            }
        }
        .sheet(isPresented: $choosingSource) {
            FolioMobileFindSourceView(
                title: title,
                author: author,
                hardcoverBookID: linkedID,
                hardcoverPages: pages,
                cover: remoteCover,
                failedJobID: nil
            )
            .folioClosesOnOutsideClick()
        }
        .confirmationDialog(
            "Remove this book and its imported file?",
            isPresented: $deletingLocal,
            titleVisibility: .visible
        ) {
            Button("Remove Book", role: .destructive) {
                guard let id = local?.id else { return }
                library.remove(id)
                dismiss()
            }
        }
        .confirmationDialog(
            "Remove this book from your shelves?",
            isPresented: $removingHardcoverShelf,
            titleVisibility: .visible
        ) {
            Button("Remove from Shelves", role: .destructive) {
                let item = hardcover.isConnected ? myHardcoverBook : nil
                let book = shownBook
                let localID = local?.id
                Task {
                    busy = true
                    if let item {
                        await hardcover.remove(userBookID: item.id)
                        myHardcoverBook = nil
                    }
                    await FolioShelfSync.shared.clearGoodreads(book, localID: localID)
                    busy = false
                }
            }
        }
        .confirmationDialog(
            "Reset your reading progress for this book?",
            isPresented: $resettingProgress,
            titleVisibility: .visible
        ) {
            Button("Reset Progress", role: .destructive) {
                guard let id = local?.id else { return }
                library.update(id) {
                    $0.progress = 0
                    $0.position = ReadingPosition()
                    $0.lastOpenedAt = nil
                }
            }
        }
        // The page on screen goes ahead of background Hardcover work waiting on the rate limit.
        .onChange(of: hardcover.session) { _, _ in
            myHardcoverBook = nil
            remoteProgress = 0
            busy = false
        }
        .task(id: "\(linkedID ?? 0)-\(hardcover.session)-\(hardcover.user?.id ?? 0)") {
            let session = hardcover.session
            await HCPriority.$session.withValue(session) {
                await HCPriority.$foreground.withValue(true) { await loadHardcoverData(session: session) }
            }
        }
        // Ratings and reviews load on their own, so the card fills in as soon as they
        // arrive instead of after the book, its editions and the edition backfill.
        .task(id: "ratings-\(linkedID ?? 0)-\(hardcover.isConnected)") {
            await HCPriority.$foreground.withValue(true) { await loadRatings() }
        }
        // Keyed on the work, not the shown title: the title changes when the edition in
        // your language arrives, and that used to restart every Open Library request.
        .task(id: "open-\(openBase.id)-\(openBase.title)") { await loadOpenData() }
        .task(id: "extras-\(linkedID ?? 0)-\(hardcover.isConnected)") { await loadExtras() }
        .task(id: "facts-\(openBase.id)-\(openBase.title)") {
            let base = openBase
            guard !base.title.isEmpty else { return }
            let facts = await FolioWikidataSeries.facts(of: base)
            if !Task.isCancelled { workFacts = facts }
        }
        .task(id: "similar-\(openBase.id)-\(openBase.title)-\(pageGenres.prefix(3).joined(separator: ","))") {
            await loadSimilar()
        }
        .task(id: "\(local?.id.uuidString ?? title)-\(hardcover.isConnected)") {
            await HCPriority.$foreground.withValue(true) { await resolveHardcover() }
        }
    }

    // MARK: Hero

    private var hero: some View {
        HStack(alignment: .top, spacing: 17) {
            Group {
                if let local, library.coverURL(local) != nil {
                    FolioMobileCover(book: local)
                } else {
                    FolioMobileRemoteCover(url: remoteCover, title: title)
                }
            }
            .frame(width: sizeClass == .compact ? 110 : 142,
                   height: sizeClass == .compact ? 158 : 202)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .shadow(color: .black.opacity(0.2), radius: 14, x: 3, y: 7)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel("Cover")
            .folioCoverPeek(fileURL: local.flatMap { library.coverURL($0) }, remoteURL: remoteCover)
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(size: sizeClass == .compact ? 26 : 34, weight: .regular, design: .serif))
                    .foregroundStyle(FolioTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                byline
                heroFacts
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    /// The quick facts good reading apps put beside the cover: community
    /// rating, place in the series, length and year. Each opens its page.
    @ViewBuilder
    private var heroFacts: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let linkedID, let rating = stats?.rating ?? remote?.rating, rating > 0 {
                NavigationLink(value: FolioMobileRatingsRoute(bookID: linkedID, title: title)) {
                    HStack(spacing: 6) {
                        FolioStars(rating: rating, size: 13)
                        Text(rating.formatted(.number.precision(.fractionLength(2))))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(FolioTheme.ink)
                        if let count = stats?.ratingsCount ?? remote?.ratingsCount, count > 0 {
                            Text("(\(count.formatted(.number.notation(.compactName))))")
                                .font(.caption)
                                .foregroundStyle(FolioTheme.muted)
                        }
                    }
                    .monospacedDigit()
                }
                .buttonStyle(.plain)
                .accessibilityHint("Show ratings and reviews")
            }
            if let series = shownSeries.first {
                NavigationLink(value: FolioMobileSeriesRoute(id: series.id, name: series.name, currentBookID: linkedID)) {
                    Label {
                        Text(series.position.map { "Book \($0.formatted()) of \(series.name)" } ?? series.name)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    } icon: {
                        Image(systemName: "books.vertical")
                    }
                    .font(.footnote)
                    .foregroundStyle(FolioTheme.olive)
                }
                .buttonStyle(.plain)
            } else if let local, let series = nonEmpty(local.series) {
                Label(local.seriesIndex.map { "Book \($0.formatted()) of \(series)" } ?? series, systemImage: "books.vertical")
                    .font(.footnote)
                    .foregroundStyle(FolioTheme.muted)
            }
            let facts = [shownPages.map { "\($0.formatted()) pages" }, (local?.publishedYear ?? edits?.year ?? remote?.year).map { String($0) }]
                .compactMap { $0 }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · "))
                    .font(.footnote)
                    .foregroundStyle(FolioTheme.muted)
            }
        }
        .padding(.top, 2)
    }

    /// Each author opens their page.
    @ViewBuilder
    private var byline: some View {
        let routes = Array(authorRoutes.prefix(3))
        if routes.isEmpty {
            Text("Unknown Author").font(.subheadline).foregroundStyle(FolioTheme.muted)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { authorLinks(routes) }
                VStack(alignment: .leading, spacing: 4) { authorLinks(routes) }
            }
        }
    }

    private func authorLinks(_ routes: [FolioMobileAuthorRoute]) -> some View {
        ForEach(routes, id: \.self) { route in
            NavigationLink(value: route) {
                Text(route.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FolioTheme.olive)
                    .underline(color: FolioTheme.olive.opacity(0.35))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open author page")
        }
    }

    /// The language a download uses: your pick, else the edition this page
    /// shows, else Settings > Book Language.
    private var chosenLanguage: String {
        downloadLanguage ?? BookLanguage.code(shownEdition?.language) ?? BookLanguage.reading
    }

    /// The book's edition languages, the chosen one and your book language first.
    private var languageChoices: [(code: String, title: String?)] {
        var list = editionLanguages
        for code in [BookLanguage.reading, chosenLanguage].reversed() where !list.contains(where: { $0.code == code }) {
            list.insert((code, nil), at: 0)
        }
        let front = Set([chosenLanguage, BookLanguage.reading])
        return list.filter { front.contains($0.code) } + list.filter { !front.contains($0.code) }
    }

    private func languageLabel(_ choice: (code: String, title: String?)) -> String {
        let name = BookLanguage.displayName(choice.code)
        guard let edition = choice.title, !edition.isEmpty, !BookAutoMatch.sameTitle(edition, title) else { return name }
        return "\(name) · \(edition)"
    }

    private func download(in language: String) {
        // The reader may have selected an edition whose published title is
        // different from the original work's title. Keep that verified label
        // through the queue even if Hardcover is denied on the next request.
        let listed = editionLanguages.first(where: { $0.code == language })?.title
        let shown = BookLanguage.code(shownEdition?.language) == language ? shownEdition?.title : nil
        let localized = [listed, shown].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { DownloadQueue.isStandaloneEditionTitle($0) })
        // The job keeps the work's own title too, so sources listing the book
        // under either title are found and Open Library can verify it.
        FolioMobileDownloadNotice.enqueue(
            title: originalTitle ?? title,
            author: author,
            hardcoverBookID: linkedID,
            hardcoverPages: pages,
            cover: BookLanguage.code(shownEdition?.language) == language
                ? (shownEdition?.imageURL ?? remoteCover) : remoteCover,
            language: language,
            editionTitle: localized
        )
    }

    private func versions(of book: LocalBook) -> [LocalBook] {
        library.books.filter { candidate in
            if candidate.id == book.id { return true }
            if let work = book.hardcoverBookID, let other = candidate.hardcoverBookID { return work == other }
            return !book.author.isEmpty && BookMatch.key(author: candidate.author, title: candidate.title)
                == BookMatch.key(author: book.author, title: book.title)
        }
    }

    private var versionsSheet: some View {
        NavigationStack {
            List {
                if let current = local {
                    let copies = versions(of: current)
                    ForEach(copies) { version in
                        HStack(spacing: 12) {
                            Button {
                                selectedVersionID = version.id
                                managingVersions = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(overrides.downloadedTitle(version))
                                            .font(.subheadline.weight(.semibold))
                                        Text(versionDescription(version))
                                            .font(.caption)
                                            .foregroundStyle(FolioTheme.muted)
                                    }
                                    Spacer()
                                    if version.id == current.id {
                                        Image(systemName: "checkmark")
                                            .accessibilityLabel("Selected")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Menu {
                                Button("Edit Details", systemImage: "square.and.pencil") { editingVersion = version }
                                ShareLink(item: library.fileURL(version)) {
                                    Label("Export File", systemImage: "square.and.arrow.up")
                                }
                                if copies.count > 1 {
                                    Button("Remove Version", systemImage: "trash", role: .destructive) {
                                        removingVersion = version
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.title3)
                                    .padding(6)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Actions for \(versionDescription(version))")
                        }
                    }
                }
            }
            .navigationTitle("Manage Versions")
            .folioScreen()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { managingVersions = false }
                }
            }
            .sheet(item: $editingVersion) { version in
                FolioMobileEditDetails(bookID: version.id)
                    .folioSheetSize(width: 620, height: 640)
            }
            .confirmationDialog("Remove this version and its imported file?", isPresented: Binding(
                get: { removingVersion != nil },
                set: { if !$0 { removingVersion = nil } }
            ), presenting: removingVersion) { version in
                Button("Remove Version", role: .destructive) {
                    guard let current = local,
                          let remaining = versions(of: current).first(where: { $0.id != version.id }) else { return }
                    if current.id == version.id { selectedVersionID = remaining.id }
                    library.remove(version.id)
                }
            } message: { version in
                Text(versionDescription(version))
            }
        }
        // A Mac sheet sizes itself to its content, and a List has none to
        // offer, so without a size the versions never show.
        .folioSheetSize(width: 560, height: 420)
    }

    private func versionDescription(_ version: LocalBook) -> String {
        let language = BookLanguage.code(version.language).map(BookLanguage.displayName)
        return [language, version.publishedYear.map(String.init), version.format.rawValue.uppercased()]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var primaryActions: some View {
        VStack(spacing: 10) {
            if let local {
                FolioGlassButton(title: local.progress > 0 && local.status != .finished ? "Continue Reading" : "Read",
                                 systemImage: "book.fill", prominent: true, fullWidth: true) {
                    navigation.read(local.id)
                }
                .accessibilityIdentifier("folio.readBook")
                let copies = versions(of: local)
                if copies.count > 1 {
                    Button("Versions (\(copies.count))", systemImage: "books.vertical") {
                        managingVersions = true
                    }
                    .folioGlassPill()
                }
            } else {
                // Like picking an edition in a bookstore: the button says which
                // language you'll get, and the globe lists the others this book
                // was published in, under the title each edition carries.
                HStack(spacing: 8) {
                    FolioGlassButton(title: "Get in \(BookLanguage.displayName(chosenLanguage))",
                                     systemImage: "arrow.down.circle", prominent: true, fullWidth: true) {
                        download(in: chosenLanguage)
                    }
                    .accessibilityIdentifier("folio.findSource")
                    Menu {
                        Section("Download in") {
                            ForEach(languageChoices, id: \.code) { choice in
                                Button {
                                    downloadLanguage = choice.code
                                    download(in: choice.code)
                                } label: {
                                    if choice.code == chosenLanguage {
                                        Label(languageLabel(choice), systemImage: "checkmark")
                                    } else {
                                        Text(languageLabel(choice))
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "globe")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .foregroundStyle(FolioTheme.ink)
                    .folioCreamGlass(in: Circle())
                    .accessibilityLabel("Choose the download language")
                }

                if let job = matchingDownload {
                    HStack(spacing: 9) {
                        Image(systemName: job.stage.isActive ? "arrow.down.circle" :
                              job.stage == .failed ? "exclamationmark.triangle" : "checkmark.circle")
                        Text(job.statusText.isEmpty ? job.stage.rawValue.capitalized : job.statusLine)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("Downloads") { navigation.openDownloads() }
                            .folioGlassPill()
                    }
                    .font(.caption)
                    .foregroundStyle(FolioTheme.muted)
                }
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        // The title sits on the page; the bar keeps it only as the back label.
        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
        ToolbarItem(placement: .topBarTrailing) { shareButton }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if let local {
                    Button("Edit Details", systemImage: "square.and.pencil") { editingMetadata = true }
                    ShareLink(item: library.fileURL(local)) {
                        Label("Export File", systemImage: "square.and.arrow.up")
                    }
                    if local.progress > 0 || local.lastOpenedAt != nil {
                        Button("Reset Progress", systemImage: "arrow.counterclockwise") { resettingProgress = true }
                    }
                    Section("Hardcover") {
                        Button(local.hardcoverBookID == nil ? "Match with Hardcover" : "Change Match",
                               systemImage: "link") { choosingHardcover = true }
                            .disabled(!hardcover.isConnected)
                        if local.hardcoverBookID != nil {
                            if local.format == .epub, hardcover.isConnected {
                                Button("Update EPUB Details & Cover", systemImage: "arrow.down.doc") {
                                    Task { await updateEPUB(local.id) }
                                }
                                .disabled(busy || remote == nil)
                            }
                            Button("Unlink", systemImage: "link.badge.minus") { unlink(local) }
                        }
                    }
                } else {
                    Button("Choose a Source", systemImage: "list.bullet") { choosingSource = true }
                    if linkedID != nil {
                        Button("Edit Details", systemImage: "square.and.pencil") { editingRemote = true }
                    }
                    Button("View Downloads", systemImage: "arrow.down.circle") { navigation.openDownloads() }
                }
                if let url = remote?.webURL {
                    Link(destination: url) { Label("Open on Hardcover", systemImage: "arrow.up.right.square") }
                }
                if (hardcover.isConnected && (myHardcoverBook?.id ?? 0) > 0)
                    || FolioShelfSync.shared.hasGoodreadsCopy(shownBook, localID: local?.id) {
                    Button("Remove from Shelves", systemImage: "minus.circle", role: .destructive) {
                        removingHardcoverShelf = true
                    }
                }
                if local != nil {
                    Divider()
                    Button("Remove from Library", systemImage: "trash", role: .destructive) {
                        deletingLocal = true
                    }
                }
            } label: {
                Label("Book Options", systemImage: "ellipsis.circle")
            }
        }
    }

    /// The book's page on Hardcover (or Open Library), else its title and author.
    @ViewBuilder
    private var shareButton: some View {
        let message = author.isEmpty ? title : "\(title) by \(author)"
        if let url = (remote ?? initialRemote)?.webURL {
            ShareLink(item: url, subject: Text(title), message: Text(message)) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } else {
            ShareLink(item: message, subject: Text(title)) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    // MARK: Reading

    /// One status control, one progress bar and, on Hardcover, your stars.
    @ViewBuilder
    private var readingCard: some View {
        if local == nil && !hardcover.isConnected {
            HStack(spacing: 12) {
                Text("Connect Hardcover to track this book.")
                    .font(.subheadline).foregroundStyle(FolioTheme.muted)
                Spacer(minLength: 8)
                Button("Connect") { navigation.openSettings() }
                    .folioGlassPill()
            }
            .detailPanel()
        } else if local != nil || linkedID != nil {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    statusMenu
                    Spacer(minLength: 8)
                    if !markedRead { progressLabel }
                }
                if !markedRead { progressSlider }
                if currentStatus != nil {
                    Divider()
                    HStack {
                        Text("Your rating").font(.subheadline).foregroundStyle(FolioTheme.muted)
                        Spacer()
                        FolioRatingControl(rating: myRating) { rate($0) }
                    }
                }
            }
            .detailPanel()
        }
    }

    private var statusOptions: [HCStatus] {
        canSyncHardcover ? HCStatus.allCases : [.wantToRead, .reading, .read]
    }

    /// A book not on a shelf yet shows "Want to Read": one tap shelves it there
    /// (a long press offers the other shelves). Once shelved, the button opens the
    /// menu to change the status.
    @ViewBuilder
    private var statusMenu: some View {
        if currentStatus == nil {
            Menu {
                statusChoices
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: HCStatus.wantToRead.symbol)
                    Text(HCStatus.wantToRead.label)
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 4)
            } primaryAction: {
                choose(.wantToRead)
            }
            .folioGlassPill(prominent: true)
            .disabled(busy)
            .accessibilityLabel("Want to Read")
            .accessibilityHint("Adds the book to Want to Read. Touch and hold for other shelves.")
        } else {
            statusChangeMenu
        }
    }

    @ViewBuilder
    private var statusChoices: some View {
        ForEach(statusOptions) { status in
            Button {
                choose(status)
            } label: {
                Label(status.label, systemImage: currentStatus == status ? "checkmark" : status.symbol)
            }
        }
    }

    private var statusChangeMenu: some View {
        Menu {
            ForEach(statusOptions) { status in
                Button {
                    choose(status)
                } label: {
                    Label(status.label, systemImage: currentStatus == status ? "checkmark" : status.symbol)
                }
            }
            if currentStatus != nil {
                Divider()
                Button("Clear Status", systemImage: "xmark", role: .destructive) { clearStatus() }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: currentStatus?.symbol ?? "plus")
                Text(currentStatus?.label ?? "Add to Shelf")
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 4)
        }
        .folioGlassPill(prominent: currentStatus == nil)
        .disabled(busy)
        .accessibilityLabel("Reading status, \(currentStatus?.label ?? "none")")
    }

    /// A book marked read shows no progress: the shelf says it all.
    private var markedRead: Bool {
        currentStatus == .read || local?.status == .finished
    }

    /// Books outside the library track pages on Hardcover while being read.
    private var remotePagesTotal: Int? {
        guard local == nil, canSyncHardcover, let total = pages, total > 0,
              currentStatus == .reading || currentStatus == .paused else { return nil }
        return total
    }

    /// The one progress control: drag it, and Hardcover follows when you let go.
    @ViewBuilder
    private var progressSlider: some View {
        if let local {
            Slider(
                value: Binding(
                    get: { min(1, library.book(local.id)?.progress ?? 0) },
                    set: { fraction in library.recordReadingPosition(local.id, progress: fraction, hardcoverAccount: hardcover.user?.id) }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    if !editing { FolioHardcoverProgressSync.push(local.id, store: library, hardcover: hardcover, pages: pages) }
                }
            )
            .tint(FolioTheme.olive)
            .accessibilityLabel("Reading progress")
        } else if let total = remotePagesTotal {
            Slider(value: $remoteProgress, in: 0...1, onEditingChanged: { editing in
                if !editing { savePages(Int((remoteProgress * Double(total)).rounded())) }
            })
            .tint(FolioTheme.olive)
            .accessibilityLabel("Pages read")
        }
    }

    /// Pages when the length is known, as on Hardcover; otherwise a percentage.
    private func localProgressText(_ local: LocalBook) -> String {
        guard local.status != .finished, local.progress > 0.001, let total = shownPages, total > 0 else { return local.progressLabel }
        return "p. \(Int((min(1, local.progress) * Double(total)).rounded())) of \(total)"
    }

    @ViewBuilder
    private var progressLabel: some View {
        if let local {
            Text(localProgressText(local))
                .font(.subheadline)
                .foregroundStyle(FolioTheme.muted)
                .monospacedDigit()
        } else if let total = remotePagesTotal {
            Text("p. \(Int((remoteProgress * Double(total)).rounded())) of \(total)")
                .font(.subheadline)
                .foregroundStyle(FolioTheme.muted)
                .monospacedDigit()
        }
    }

    /// The exact rating kept here, or Hardcover's when it has none.
    private var myRating: Double? {
        _ = ratings.values
        return ratings.rating(for: shownBook, hardcover: myHardcoverBook?.rating)
    }

    /// Keeps the exact rating, sends Hardcover the nearest half star and the
    /// synced services (Goodreads) the closest value they take.
    private func rate(_ value: Double?) {
        let book = shownBook
        ratings.set(value, for: book)
        let sent = value.map(FolioMyRatings.half)
        if canSyncHardcover, let item = myHardcoverBook {
            myHardcoverBook?.rating = sent
            saveSnapshot()
            let session = hardcover.session
            let bookID = linkedID
            Task {
                await HCPriority.$session.withValue(session) {
                    await hardcover.setRating(userBookID: item.id, rating: sent)
                    if let bookID, let fresh = try? await hardcover.userBook(bookID: bookID),
                       hardcover.session == session, linkedID == bookID {
                        myHardcoverBook = fresh
                        saveSnapshot()
                    }
                }
            }
        }
        let localID = local?.id
        Task { await FolioShelfSync.shared.rate(value, for: book, localID: localID) }
    }

    private func choose(_ status: HCStatus) {
        FolioBookStates.shared.setStatus(status, for: shownBook)
        if let local {
            library.setStatus(local.id, status.local)
        } else {
            // Goodreads and the other synced services follow a book outside the library too.
            let book = shownBook
            Task { await FolioShelfSync.shared.sync(status, for: book) }
        }
        guard canSyncHardcover, let linkedID else { return }
        let session = hardcover.session
        let edition = editionID
        Task {
            guard hardcover.session == session else { return }
            busy = true
            let updated = await HCPriority.$session.withValue(session) {
                await hardcover.setStatus(bookID: linkedID, status: status, editionID: edition)
            }
            guard hardcover.session == session else { return }
            busy = false
            guard self.linkedID == linkedID else { return }
            if let updated {
                myHardcoverBook = updated
                saveSnapshot()
            } else {
                showError(hardcover.lastError ?? "Could not update status.")
            }
        }
    }

    private func clearStatus() {
        FolioBookStates.shared.setStatus(nil, for: shownBook)
        if let local { library.setStatus(local.id, .none) }
        if (myHardcoverBook != nil && hardcover.isConnected)
            || FolioShelfSync.shared.hasGoodreadsCopy(shownBook, localID: local?.id) {
            removingHardcoverShelf = true
        }
    }

    private func savePages(_ page: Int) {
        guard let linkedID, let total = pages, let account = hardcover.user?.id else { return }
        let session = hardcover.session
        let edition = editionID
        let value = min(total, max(0, page))
        FolioPendingProgress.set(value, for: linkedID, account: account)
        applyPendingProgress(value)
        saveSnapshot()
        Task {
            guard hardcover.session == session else { return }
            busy = true
            defer { if hardcover.session == session { busy = false } }
            let saved = await HCPriority.$session.withValue(session) {
                await hardcover.setProgress(bookID: linkedID, pages: value, editionID: edition)
            }
            guard hardcover.session == session, self.linkedID == linkedID else { return }
            if saved {
                let fresh = try? await HCPriority.$session.withValue(session) {
                    try await hardcover.userBook(bookID: linkedID)
                }
                guard hardcover.session == session, self.linkedID == linkedID else { return }
                if let fresh {
                    myHardcoverBook = fresh
                    FolioPendingProgress.acknowledge(fresh.progressPages, for: linkedID, account: account)
                    if let pending = FolioPendingProgress.value(for: linkedID, account: account) { applyPendingProgress(pending) }
                    saveSnapshot()
                }
            } else {
                showError(hardcover.lastError ?? "Hardcover did not save your page. It will try again next time.")
            }
        }
    }

    private func applyPendingProgress(_ pagesRead: Int) {
        myHardcoverBook?.progressPages = pagesRead
        if let total = pages, total > 0 { remoteProgress = min(1, Double(pagesRead) / Double(total)) }
    }

    // MARK: About, ratings, series, details

    private func about(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .font(.body)
                .foregroundStyle(FolioTheme.ink)
                .lineLimit(aboutExpanded ? nil : 6)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if text.count > 320 {
                Button(aboutExpanded ? "Less" : "More") {
                    withAnimation(.easeInOut(duration: 0.2)) { aboutExpanded.toggle() }
                }
                .font(.subheadline)
                .foregroundStyle(FolioTheme.olive)
            }
        }
    }

    /// Placeholders hold the card's shape while Hardcover answers, so the page
    /// below it doesn't jump when the numbers, bars and reviews arrive.
    @ViewBuilder
    private var ratingsCard: some View {
        if let linkedID, let stats, (stats.ratingsCount ?? 0) > 0 {
            ratingsCardContent(FolioMobileRatingsRoute(bookID: linkedID, title: title), stats: stats)
        } else if let linkedID, stats == nil, hardcover.isConnected, ratingsLoading || settledPageID != linkedID {
            ratingsCardContent(FolioMobileRatingsRoute(bookID: linkedID, title: title), stats: .placeholder)
                .redacted(reason: .placeholder)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func ratingsCardContent(_ route: FolioMobileRatingsRoute, stats: HCBookStats) -> some View {
        let waiting = ratingsLoading || settledPageID != route.bookID
        return VStack(alignment: .leading, spacing: 16) {
            NavigationLink(value: route) {
                HStack {
                    Text("Ratings & Reviews").font(.folioDisplay(.title3)).foregroundStyle(FolioTheme.ink)
                    Spacer()
                    Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .unredacted()
            FolioMobileRatingsSummary(stats: stats, barsLoading: waiting && stats.distribution.isEmpty)
            if topReviews.isEmpty && waiting {
                ForEach(0..<min(2, stats.reviewsCount ?? 2), id: \.self) { _ in
                    Divider()
                    FolioMobileReviewSkeleton()
                }
            } else {
                ForEach(topReviews.prefix(2)) { review in
                    Divider()
                    FolioMobileReviewRow(review: review, lineLimit: 4)
                }
            }
            if let count = stats.reviewsCount, count > 0 {
                NavigationLink(value: route) {
                    Text(count == 1 ? "Read the review" : "Read all \(count.formatted()) reviews")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FolioTheme.olive)
                }
                .buttonStyle(.plain)
            }
        }
        .detailPanel()
    }

    /// The saga as a shelf of covers, with this book marked.
    @ViewBuilder
    private var seriesSection: some View {
        if let first = shownSeries.first {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text(first.name)
                        .font(.folioDisplay(.title2))
                        .foregroundStyle(FolioTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    NavigationLink("See all", value: FolioMobileSeriesRoute(id: first.id, name: first.name, currentBookID: linkedID))
                        .font(.subheadline)
                        .foregroundStyle(FolioTheme.olive)
                }
                if seriesEntries.isEmpty {
                    NavigationLink(value: FolioMobileSeriesRoute(id: first.id, name: first.name, currentBookID: linkedID)) {
                        Text(first.position.map { "Book \($0.formatted())" } ?? "Explore the series")
                            .font(.subheadline)
                            .foregroundStyle(FolioTheme.muted)
                    }
                    .buttonStyle(.plain)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(seriesEntries) { entry in
                                    seriesTile(entry)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .contentMargins(.horizontal, 20)
                        .padding(.horizontal, -20)
                        .onAppear {
                            if let current = seriesEntries.first(where: isCurrentEntry) { proxy.scrollTo(current.id, anchor: .center) }
                        }
                    }
                }
                ForEach(bookSeries.dropFirst().prefix(2), id: \.id) { other in
                    NavigationLink(value: FolioMobileSeriesRoute(id: other.id, name: other.name, currentBookID: linkedID)) {
                        HStack {
                            Text(other.name).font(.subheadline).foregroundStyle(FolioTheme.ink)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// This book's place in the series: the entry that is this book, else its numbered place.
    private func isCurrentEntry(_ entry: HCSeriesBook) -> Bool {
        if let identified = identifiedSeriesEntry { return identified.id == entry.id }
        guard let place = bookSeries.first?.position, entry.position == place else { return false }
        return seriesEntries.filter { $0.position == place }.count == 1
    }

    /// The list entry that is this book: the same record, the record your copy is, or
    /// the same work under its own title ("Light Bringer" for "El portador de luz").
    /// Catalogues list some books twice, once unnumbered: the numbered entry wins.
    private var identifiedSeriesEntry: HCSeriesBook? {
        guard !seriesEntries.isEmpty else { return nil }
        let titles = Set([title, remote?.title, remoteDetails?.title, initialRemote?.title, local?.title]
            .compactMap { $0 } + (local?.workTitles ?? []) + (remote?.alternateTitles ?? []))
        let matches = seriesEntries.filter { entry in
            if entry.book.id == linkedID || entry.book.id == initialRemote?.id { return true }
            if let local, overrides.libraryCopy(of: entry.book)?.id == local.id { return true }
            return BookAutoMatch.sameAuthor(entry.book.authors, author)
                && titles.contains { BookAutoMatch.sameTitle($0, entry.book.title) }
        }
        return matches.first { FolioSeriesCache.isMain($0.position) } ?? matches.first
    }

    /// The series as shown: the first one's number comes from the list when the list
    /// knows this book, so the page never says "Book 3" while the list shows it as 6.
    private var shownSeries: [HCBookSeries] {
        guard var first = bookSeries.first else { return bookSeries }
        if let entry = identifiedSeriesEntry, let place = entry.position, FolioSeriesCache.isMain(place) {
            first.position = place
        }
        return [first] + bookSeries.dropFirst()
    }

    private func seriesTile(_ entry: HCSeriesBook) -> some View {
        let isCurrent = isCurrentEntry(entry)
        let shown = FolioBookOverrides.shared.apply(entry.book)
        return NavigationLink(value: entry.book) {
            VStack(alignment: .leading, spacing: 6) {
                FolioMobileRemoteCover(url: shown.imageURL, title: shown.title)
                    .frame(width: 92, height: 134)
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(isCurrent ? FolioTheme.olive : .clear, lineWidth: 2.5)
                    }
                Text(entry.position.map { "Book \($0.formatted())" } ?? shown.title)
                    .font(.caption.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? FolioTheme.olive : FolioTheme.muted)
                    .lineLimit(1)
            }
            .frame(width: 92, alignment: .leading)
        }
        .buttonStyle(.plain)
        .folioRemoteBookContextMenu(entry.book)
        .disabled(isCurrent)
        .id(entry.book.id)
        .accessibilityLabel("\(entry.position.map { "Book \($0.formatted()), " } ?? "")\(entry.book.title)")
    }

    private var hasDetails: Bool {
        local != nil || edition != nil || nonEmpty(local?.publisher) != nil || !bookSeries.isEmpty
            || editionsCount != nil || !characters.isEmpty || !workFacts.awards.isEmpty
    }

    private var characters: [String] {
        hardcoverCharacters.isEmpty ? workFacts.characters : hardcoverCharacters
    }

    /// Editions and characters from Hardcover, on their own so a refusal never costs the page.
    @MainActor
    private func loadExtras() async {
        guard let linkedID, linkedID > 0, hardcover.isConnected else { return }
        let extras = await hardcover.bookExtras(bookID: linkedID)
        guard !Task.isCancelled, linkedID == self.linkedID else { return }
        editionsCount = extras.editions
        hardcoverCharacters = extras.characters
    }

    /// A label on the left and its value beside it, wrapping under itself.
    private func detailRow<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(LocalizedStringKey(label))
                .foregroundStyle(FolioTheme.muted)
                .frame(width: 104, alignment: .leading)
            value()
                .foregroundStyle(FolioTheme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var detailsSection: some View {
        if hasDetails {
        VStack(alignment: .leading, spacing: 11) {
            Text("Details").font(.folioDisplay(.title3)).foregroundStyle(FolioTheme.ink)
            if let originalTitle {
                detailRow("Original title") { Text(originalTitle) }
            }
            if let publisher = nonEmpty(edits?.publisher) ?? nonEmpty(edition?.publisher) ?? nonEmpty(local?.publisher) {
                detailRow("Publisher") { Text(publisher) }
            }
            if let published = publishedText {
                detailRow("Published") { Text(published) }
            }
            if let format = nonEmpty(edition?.format) {
                let length = (edition?.pages).map { ", \($0.formatted()) pages" } ?? ""
                detailRow("Edition") { Text(format.capitalized + length) }
            }
            if let isbn = nonEmpty(local?.isbn) ?? nonEmpty(edition?.isbn13) ?? nonEmpty(edition?.isbn10) {
                detailRow("ISBN") { Text(isbn).textSelection(.enabled).monospacedDigit() }
            }
            if let isbn10 = nonEmpty(edition?.isbn10), local?.isbn == nil, nonEmpty(edition?.isbn13) != nil {
                detailRow("ISBN-10") { Text(isbn10).textSelection(.enabled).monospacedDigit() }
            }
            ForEach(shownSeries.prefix(2), id: \.id) { series in
                NavigationLink(value: FolioMobileSeriesRoute(id: series.id, name: series.name, currentBookID: linkedID)) {
                    detailRow("Series") {
                        HStack(spacing: 6) {
                            Text(series.position.map { "\(series.name) #\($0.formatted())" } ?? series.name)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let count = editionsCount, count > 1 {
                if let slug = (remote ?? initialRemote)?.slug, let url = URL(string: "https://hardcover.app/books/\(slug)/editions") {
                    Link(destination: url) {
                        detailRow("Editions") {
                            HStack(spacing: 6) {
                                Text("\(count.formatted()) editions")
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    detailRow("Editions") { Text("\(count.formatted()) editions") }
                }
            }
            if let language = nonEmpty(local?.language) ?? nonEmpty(edition?.language) {
                detailRow("Language") {
                    Text(language.count <= 3 ? (Locale.current.localizedString(forLanguageCode: language) ?? language) : language)
                }
            }
            if !characters.isEmpty {
                detailRow("Characters") { Text(characters.prefix(10).joined(separator: ", ")) }
            }
            if !workFacts.awards.isEmpty {
                detailRow("Awards") { Text(workFacts.awards.prefix(8).joined(separator: ", ")) }
            }
            if let local {
                detailRow("File") { Text(local.format.label) }
                detailRow("Added") { Text(local.addedAt.formatted(date: .abbreviated, time: .omitted)) }
            }
        }
        .font(.subheadline)
        .detailPanel()
        }
    }

    private var publishedText: String? {
        // The year is already beside the cover; only a full date adds anything.
        guard let date = stats?.releaseDate ?? edition?.releaseDate, date.count >= 10 else { return nil }
        return date.folioReadableDate
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func collectionsSection(_ local: LocalBook) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("Collections").font(.folioDisplay(.title3)).foregroundStyle(FolioTheme.ink)
            ForEach(library.data.collections) { collection in
                Button {
                    library.toggle(local.id, in: collection.id)
                } label: {
                    HStack {
                        Text(collection.name).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: local.collections.contains(collection.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(FolioTheme.olive)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .detailPanel()
    }

    // MARK: Loading and actions

    private func unlink(_ local: LocalBook) {
        library.update(local.id) {
            $0.hardcoverBookID = nil
            $0.hardcoverPages = nil
            $0.hardcoverSlug = nil
            $0.hardcoverAutoLinkChecked = true
            $0.hardcoverManuallyUnlinked = true
            $0.metaEditedAt = Date()
        }
        resolvedID = nil
        remoteDetails = nil
        clearHardcoverData()
    }

    /// Every book page gets the same Hardcover data: books without a record
    /// are matched by title and author, and library files keep the link.
    @MainActor
    private func resolveHardcover() async {
        // A library copy opened from a Hardcover shelf keeps that record from now on.
        if let local, local.hardcoverBookID == nil, local.hardcoverManuallyUnlinked != true,
           let remoteID = initialRemote?.id, remoteID > 0 {
            library.update(local.id) {
                $0.hardcoverBookID = remoteID
                if $0.hardcoverPages == nil { $0.hardcoverPages = initialRemote?.pages }
                $0.hardcoverSlug = initialRemote?.slug
            }
            return
        }
        guard linkedID == nil, hardcover.isConnected, local?.hardcoverManuallyUnlinked != true else { return }
        // Library EPUBs use the full matcher: ISBN, language and translated titles.
        if let local, local.format == .epub, await library.linkHardcoverNow(local.id) { return }
        var found: HCBook?
        if let other = initialRemote, other.id < 0, local == nil {
            found = await FolioHardcoverMatch.find(other, title: title, author: author, hardcover: hardcover)
        } else {
            found = await FolioHardcoverMatch.find(title: title, author: author, hardcover: hardcover)
        }
        guard let match = found,
              linkedID == nil else { return }
        if let local {
            library.update(local.id) {
                $0.hardcoverBookID = match.id
                if $0.hardcoverPages == nil { $0.hardcoverPages = match.pages }
                $0.hardcoverSlug = match.slug
            }
        } else {
            resolvedID = match.id
        }
    }

    /// The edition being read: the library file's language edition, or the one on your shelf.
    private var editionID: Int? {
        local?.hardcoverEditionID ?? myHardcoverBook?.editionID ?? requestedEditionID ?? matchedEdition?.id
    }

    /// Library files that predate language matching pick up their edition once.
    @MainActor
    private func backfillEdition(_ bookID: Int) async {
        guard let local, local.hardcoverEditionID == nil,
              (local.language.map { $0 != "en" } ?? false) || myHardcoverBook?.editionID != nil,
              let found = await library.preferredEdition(bookID: bookID, for: local.id, client: hardcover),
              let id = found.id else { return }
        library.update(local.id) {
            $0.hardcoverEditionID = id
            if let pages = found.pages, pages > 0 { $0.hardcoverPages = pages }
        }
        edition = found
    }

    /// Remembers the edition this page shows (before your edits), so Home, Discover,
    /// search and shelves show the same title and cover for the book.
    private func recordShownEdition() {
        guard local == nil, let linkedID, linkedID > 0 else { return }
        let shelf = myHardcoverBook
        let cover = shelf?.book.imageURL ?? shownEdition?.imageURL ?? (remote ?? initialRemote)?.imageURL
        let title = shownEdition?.title.flatMap { $0.isEmpty ? nil : $0 }
            ?? requestedEditionTitle ?? remote?.title ?? initialRemote?.title
        let id = shownEdition?.id ?? shelf?.editionID
        overrides.recordShown(FolioShownEdition(editionID: id, title: title, coverURL: cover), for: linkedID)
    }

    /// This book as Hardcover knows it, or as far as the page knows it.
    private var shownBook: HCBook {
        remote ?? HCBook(id: linkedID ?? 0, title: title, authors: author, imageURL: initialRemote?.imageURL)
    }

    /// The book as Open Library and Wikidata know it: the work opened from Discover, else this page's book.
    private var openBase: HCBook {
        if let initialRemote, FolioOpenLibrary.isOpenLibrary(initialRemote) { return initialRemote }
        return remote ?? HCBook(id: 0, title: title, authors: author)
    }

    /// Series, more by the author and similar books. They come from Open Library and
    /// Wikidata, which need no account and have no daily cap. Hardcover is asked only
    /// for a series Wikidata doesn't know. The description, the series and the author's
    /// books load side by side, and each row shows as soon as its own answer arrives.
    @MainActor
    private func loadOpenData() async {
        let base = openBase
        guard !base.title.isEmpty else { return }
        async let description: Void = loadOpenDescription(base)
        async let seriesRow: Void = loadOpenSeries(base)
        async let authorRow: Void = loadMoreByAuthor(base)
        _ = await (description, seriesRow, authorRow)
        guard !Task.isCancelled else { return }
        saveSnapshot()
    }

    @MainActor
    private func loadOpenDescription(_ base: HCBook) async {
        guard FolioOpenLibrary.isOpenLibrary(base), remoteDetails?.id == base.id, remoteDetails?.description == nil,
              let text = await FolioOpenLibrary.description(of: base), remoteDetails?.id == base.id else { return }
        remoteDetails?.description = text
    }

    @MainActor
    private func loadOpenSeries(_ base: HCBook) async {
        // A translated copy linked to the work asks Wikidata by the work's titles too.
        var probe = base
        probe.alternateTitles = Array(Set(overrides.knownTitles(of: base)
            + [remoteDetails?.title, local?.title].compactMap { $0 } + (local?.workTitles ?? [])))
        let memberships = await FolioWikidataSeries.series(of: probe)
        guard !Task.isCancelled else { return }
        if let first = memberships.first, let entries = try? await FolioWikidataSeries.books(first.id), entries.count > 1 {
            let found = memberships.prefix(3).map { HCBookSeries(id: $0.id, name: $0.name, position: $0.position) }
            openSeries = found
            bookSeries = found
            seriesEntries = entries
            FolioSeriesCache.save(entries, for: first.id)
        }
        openSeriesChecked = true
        await HCPriority.$foreground.withValue(true) { await hardcoverSeriesFallback() }
    }

    /// The same request the author page makes, so opening the author from here is instant.
    @MainActor
    private func loadMoreByAuthor(_ base: HCBook) async {
        guard let name = authorRoutes.first?.name ?? FolioAuthorNames.split(base.authors).first,
              let books = try? await FolioOpenLibrary.booksBy(author: name, limit: FolioOpenLibrary.authorPageLimit),
              !Task.isCancelled else { return }
        moreByAuthor = Array(books.prefix(30))
    }

    /// "More like this", from Hardcover's genres once the page has them, else Open Library's subjects.
    @MainActor
    private func loadSimilar() async {
        let base = openBase
        guard !base.title.isEmpty else { return }
        var genres = pageGenres
        if genres.isEmpty, FolioOpenLibrary.isOpenLibrary(base) {
            genres = await FolioOpenLibrary.subjects(of: base)
        }
        genres = genres.filter { !["fiction", "nonfiction", "non-fiction", "adult", "general"].contains($0.lowercased()) }
        guard !genres.isEmpty, let books = try? await FolioOpenLibrary.similar(to: base, genres: genres),
              !Task.isCancelled else { return }
        let byline = Set(FolioAuthorNames.split(author).map(FolioAuthorNames.key))
        similar = Array(books.filter { book in
            FolioAuthorNames.split(book.authors).allSatisfy { !byline.contains(FolioAuthorNames.key($0)) }
        }.prefix(30))
        saveSnapshot()
    }

    /// A series only Hardcover knows: its list, through Hardcover's paced client and
    /// the shared series cache, so the series page opens without asking again.
    @MainActor
    private func hardcoverSeriesFallback() async {
        guard openSeriesChecked, openSeries == nil, seriesEntries.isEmpty, hardcover.isConnected,
              let first = bookSeries.first, first.id > 0 else { return }
        if let cached = FolioSeriesCache.load(first.id), Date().timeIntervalSince(cached.saved) < FolioSeriesCache.freshFor {
            seriesEntries = cached.books
            return
        }
        let rows = (try? await hardcover.seriesBooks(first.id)) ?? []
        guard !rows.isEmpty else { return }
        seriesEntries = rows.map { HCSeriesBook(position: $0.position, book: $0.book) }
        FolioSeriesCache.save(seriesEntries, for: first.id)
    }

    /// "More by" the first author and "More like this", as on Home.
    @ViewBuilder
    private var recommendationRows: some View {
        let read = FolioReadBooks.shared
        // This book and its series are already on the page.
        let skipTitles = [openBase.title, title] + seriesEntries.map(\.book.title)
        let skipped: (HCBook) -> Bool = { book in
            book.id == linkedID || skipTitles.contains { BookAutoMatch.sameTitle($0, book.title) }
        }
        let byAuthor = read.unread(moreByAuthor).filter { !skipped($0) }.prefix(15)
        let byAuthorIDs = Set(byAuthor.map(\.id))
        let alike = read.unread(similar).filter { !skipped($0) && !byAuthorIDs.contains($0.id) }.prefix(15)
        if !byAuthor.isEmpty, let name = authorRoutes.first?.name {
            FolioMobileRow(title: "More by \(name)") {
                ForEach(Array(byAuthor)) { book in
                    FolioMobileRemoteBookTile(book: book, width: 118)
                }
            }
        }
        if !alike.isEmpty {
            FolioMobileRow(title: String(localized: "More like this")) {
                ForEach(Array(alike)) { book in
                    FolioMobileRemoteBookTile(book: book, width: 118)
                }
            }
        }
    }

    /// Shows the cached page (if this is a different book than what is on
    /// screen), then refreshes from Hardcover. A failed refresh keeps what is shown.
    @MainActor
    private func loadHardcoverData(session: UUID) async {
        guard let linkedID else { return }
        if remoteDetails?.id != linkedID {
            clearHardcoverData()
            if let snapshot = FolioBookPageCache.load(linkedID, session: hardcover.isConnected ? session : nil) { apply(snapshot) }
        }
        guard let account = hardcover.user?.id, hardcover.session == session else { return }
        if let local { FolioHardcoverProgressSync.push(local.id, store: library, hardcover: hardcover, pages: pages) }
        // Hardcover limits requests per minute: reviews, bars and the series of a
        // page seen moments ago are fresh enough; only the book and your shelf reload.
        let recentlyLoaded = FolioBookPageCache.load(linkedID).map {
            Date().timeIntervalSince($0.saved) < 10 * 60 && !$0.seriesBooks.isEmpty == !$0.page.series.isEmpty
                && $0.similar != nil
        } ?? false
        let language: String? = local != nil ? local?.language : BookLanguage.reading
        let answer = try? await hardcover.bookPage(id: linkedID, editionID: editionID, language: language,
                                                   editionTitle: editionID == nil ? requestedEditionTitle : nil)
        if !Task.isCancelled { settledPageID = linkedID }
        guard let page = answer, !Task.isCancelled, hardcover.session == session, self.linkedID == linkedID else { return }
        if let book = page.book {
            remoteDetails = book
            // Your copy remembers the work's own titles, so lists showing the work
            // under them ("Light Bringer") still know you have it.
            if let local, local.hardcoverBookID == book.id {
                library.rememberWorkTitles(local.id, [book.title] + (book.editionTitle.map { [$0] } ?? []) + (book.alternateTitles ?? []))
            }
        }
        myHardcoverBook = page.userBook
        if let userBook = page.userBook { FolioBookStates.shared.adoptHardcover([userBook]) }
        loadedPageID = linkedID
        if var fresh = page.stats {
            // The bars come from their own request; keep them while the numbers refresh.
            if let old = stats?.distribution, !old.isEmpty { fresh.distribution = old }
            stats = fresh
        }
        if let local, let shelf = page.userBook { library.adoptHardcoverProgress(local.id, from: shelf) }
        if let total = pages, total > 0 {
            remoteProgress = min(1, Double(myHardcoverBook?.progressPages ?? 0) / Double(total))
        }
        FolioPendingProgress.acknowledge(page.userBook?.progressPages, for: linkedID, account: account)
        if let pending = FolioPendingProgress.value(for: linkedID, account: account) {
            applyPendingProgress(pending)
            let edition = editionID
            Task {
                guard hardcover.session == session,
                      FolioPendingProgress.value(for: linkedID, account: account) == pending else { return }
                _ = await hardcover.setProgress(bookID: linkedID, pages: pending, editionID: edition)
            }
        }
        edition = page.edition
        bookSeries = openSeries ?? page.series
        // A series seen before shows its books now; Wikidata may still replace it.
        if seriesEntries.isEmpty, let first = bookSeries.first, first.id > 0,
           let cached = FolioSeriesCache.load(first.id) {
            seriesEntries = cached.books
        }
        pageGenres = page.genres ?? []
        if let languages = page.languages {
            editionLanguages = languages.map { ($0.code, $0.title) }
        } else if let fetched = try? await hardcover.editionLanguages(bookID: linkedID) {
            editionLanguages = fetched
        }
        guard !Task.isCancelled, hardcover.session == session, self.linkedID == linkedID else { return }
        await backfillEdition(linkedID)
        guard !Task.isCancelled, hardcover.session == session, self.linkedID == linkedID else { return }
        recordShownEdition()
        saveSnapshot()
        if recentlyLoaded { return }
        await hardcoverSeriesFallback()
        guard !Task.isCancelled else { return }
        saveSnapshot()
    }

    /// The average, the bars and the two top reviews, side by side and alongside the
    /// book page. Each part shows the moment it arrives.
    @MainActor
    private func loadRatings() async {
        guard let linkedID, hardcover.isConnected else { return }
        // Reviews and bars from a page seen in the last ten minutes are fresh enough.
        if let snapshot = FolioBookPageCache.load(linkedID), Date().timeIntervalSince(snapshot.saved) < 10 * 60,
           snapshot.page.stats?.distribution.isEmpty == false {
            return
        }
        ratingsLoading = true
        defer { ratingsLoading = false }
        async let summary: Void = applyRatingSummary(linkedID)
        async let reviews: Void = applyTopReviews(linkedID)
        _ = await (summary, reviews)
        guard !Task.isCancelled, loadedPageID == linkedID else { return }
        saveSnapshot()
    }

    @MainActor
    private func applyRatingSummary(_ bookID: Int) async {
        guard let summary = await hardcover.ratingSummary(bookID: bookID),
              !Task.isCancelled, linkedID == bookID else { return }
        var merged = stats ?? HCBookStats()
        merged.adopt(summary)
        stats = merged
    }

    @MainActor
    private func applyTopReviews(_ bookID: Int) async {
        guard let list = try? await hardcover.reviews(bookID: bookID, limit: 2),
              !Task.isCancelled, linkedID == bookID else { return }
        topReviews = list
    }

    private func apply(_ snapshot: FolioBookPageCache.Snapshot) {
        if let book = snapshot.page.book { remoteDetails = book }
        myHardcoverBook = snapshot.page.userBook
        stats = snapshot.page.stats
        edition = snapshot.page.edition
        recordShownEdition()
        bookSeries = openSeries ?? snapshot.page.series
        if openSeries == nil { seriesEntries = snapshot.seriesBooks }
        if let genres = snapshot.page.genres { pageGenres = genres }
        if let languages = snapshot.page.languages { editionLanguages = languages.map { ($0.code, $0.title) } }
        topReviews = snapshot.reviews
        moreByAuthor = snapshot.moreByAuthor ?? []
        similar = snapshot.similar ?? []
    }

    /// Open Library and Wikidata rows describe the same book, so they stay.
    private func clearHardcoverData() {
        myHardcoverBook = nil
        if openSeries == nil {
            bookSeries = []
            seriesEntries = []
        }
        pageGenres = []
        editionLanguages = []
        stats = nil
        edition = nil
        topReviews = []
        loadedPageID = nil
        settledPageID = nil
    }

    private func saveSnapshot() {
        guard let linkedID, remoteDetails?.id == linkedID else { return }
        let page = HCBookPage(book: remoteDetails, userBook: myHardcoverBook, stats: stats,
                              edition: edition, series: bookSeries, genres: pageGenres.isEmpty ? nil : pageGenres,
                              languages: editionLanguages.isEmpty ? nil
                                : editionLanguages.map { HCEditionLanguage(code: $0.code, title: $0.title) })
        FolioBookPageCache.save(.init(page: page, seriesBooks: seriesEntries, reviews: topReviews,
                                      moreByAuthor: moreByAuthor, similar: similar), for: linkedID,
                                session: hardcover.isConnected ? hardcover.session : nil)
    }

    @MainActor
    private func updateEPUB(_ id: UUID) async {
        guard let remote, !busy else { return }
        let session = hardcover.session
        busy = true
        defer {
            if hardcover.session == session { busy = false }
        }
        do {
            try await library.enrichEPUB(id, from: remote, edition: local?.hardcoverEditionID == nil ? nil : edition)
            guard !Task.isCancelled, hardcover.session == session else { return }
            noticeIsError = false
            notice = "EPUB metadata and cover updated. Original saved in EPUB Backups."
            await HCPriority.$session.withValue(session) {
                await loadHardcoverData(session: session)
            }
        } catch {
            guard !Task.isCancelled, hardcover.session == session else { return }
            showError(error.localizedDescription)
        }
    }

    private func showError(_ text: String) {
        noticeIsError = true
        notice = text
    }
}

private struct FolioMobileDetailPanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .folioCard(cornerRadius: FolioTheme.panelRadius)
    }
}

private extension View {
    func detailPanel() -> some View { modifier(FolioMobileDetailPanel()) }
}
