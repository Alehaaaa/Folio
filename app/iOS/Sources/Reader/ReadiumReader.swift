import SwiftUI
import UIKit
import ReadiumShared
import ReadiumStreamer
import ReadiumNavigator

/// A trial of the Readium toolkit's EPUB navigator, opened from the reader's menu.
/// It reads the same file and shares the saved position with Folio's own reader:
/// Folio's chapter index is the spine index, which is Readium's reading order.
struct FolioReadiumReader: View {
    let bookID: UUID
    var onClose: () -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(ReaderPrefsStore.self) private var preferences
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var publication: Publication?
    @State private var initialLocation: Locator?
    @State private var error: String?

    private var palette: ReaderTheme.Palette {
        preferences.prefs.theme.palette(dark: preferences.appearance.isDark(systemDark: systemColorScheme == .dark))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                SwiftUI.Color(hex: palette.bg).ignoresSafeArea()
                if let publication {
                    ReadiumNavigatorView(publication: publication, initialLocation: initialLocation,
                                         preferences: readiumPreferences) { locator in
                        save(locator, in: publication)
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else if let error {
                    ContentUnavailableView("Can't Open in Readium", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Readium")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onClose).folioGlassPill()
                }
            }
        }
        .task { await open() }
    }

    private var readiumPreferences: EPUBPreferences {
        let prefs = preferences.prefs
        return EPUBPreferences(
            backgroundColor: ReadiumNavigator.Color(hex: palette.bg),
            fontSize: Double(prefs.fontSize) / 18,
            lineHeight: prefs.customLineSpacing ? prefs.lineSpacing : nil,
            publisherStyles: !(prefs.customLineSpacing || prefs.justify),
            scroll: prefs.navigation == .scroll,
            textAlign: prefs.justify ? .justify : nil,
            textColor: ReadiumNavigator.Color(hex: palette.fg)
        )
    }

    private func open() async {
        guard publication == nil, let book = store.book(bookID) else { return }
        guard let url = FileURL(url: store.fileURL(book)) else {
            error = "The book's file is missing."
            return
        }
        let httpClient = DefaultHTTPClient()
        let retriever = AssetRetriever(httpClient: httpClient)
        let opener = PublicationOpener(parser: DefaultPublicationParser(
            httpClient: httpClient, assetRetriever: retriever, pdfFactory: DefaultPDFDocumentFactory()))
        let asset: Asset
        switch await retriever.retrieve(url: url) {
        case .success(let a): asset = a
        case .failure(let e):
            error = "\(e)"
            FolioLog.log("Readium could not read \(book.fileName): \(e)", "Reader")
            return
        }
        switch await opener.open(asset: asset, allowUserInteraction: false) {
        case .success(let opened):
            let chapter = book.position.chapter
            if opened.readingOrder.indices.contains(chapter),
               let start = await opened.locate(opened.readingOrder[chapter]) {
                let fraction = book.position.fraction
                initialLocation = start.copy(locations: { $0.progression = fraction })
            }
            FolioLog.log("Readium opened \(book.fileName): \(opened.readingOrder.count) resources", "Reader")
            publication = opened
        case .failure(let e):
            error = "\(e)"
            FolioLog.log("Readium could not open \(book.fileName): \(e)", "Reader")
        }
    }

    private func save(_ locator: Locator, in publication: Publication) {
        guard let chapter = publication.readingOrder.firstIndexWithHREF(locator.href) else { return }
        let fraction = locator.locations.progression ?? 0
        guard let book = store.book(bookID) else { return }
        var position = book.position
        position.chapter = chapter
        position.fraction = fraction
        store.recordReadingPosition(bookID, position: position,
                                    progress: locator.locations.totalProgression ?? book.progress,
                                    hardcoverAccount: HardcoverClient.shared.user?.id)
    }
}

/// Hosts `EPUBNavigatorViewController` and reports each new location.
private struct ReadiumNavigatorView: UIViewControllerRepresentable {
    let publication: Publication
    let initialLocation: Locator?
    let preferences: EPUBPreferences
    let onLocation: (Locator) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onLocation: onLocation) }

    func makeUIViewController(context: Context) -> UIViewController {
        do {
            let navigator = try EPUBNavigatorViewController(
                publication: publication, initialLocation: initialLocation,
                config: .init(preferences: preferences))
            navigator.delegate = context.coordinator
            context.coordinator.navigator = navigator
            return navigator
        } catch {
            FolioLog.log("Readium navigator failed: \(error)", "Reader")
            return UIViewController()
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.onLocation = onLocation
        context.coordinator.navigator?.submitPreferences(preferences)
    }

    @MainActor
    final class Coordinator: NSObject, EPUBNavigatorDelegate {
        var onLocation: (Locator) -> Void
        weak var navigator: EPUBNavigatorViewController?

        init(onLocation: @escaping (Locator) -> Void) { self.onLocation = onLocation }

        func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
            onLocation(locator)
        }

        func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
            FolioLog.log("Readium: \(error)", "Reader")
        }
    }
}
