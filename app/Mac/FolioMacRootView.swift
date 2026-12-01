import SwiftUI
import UniformTypeIdentifiers

/// The Mac window shows the same tabs and screens as Folio on iPad: Home with
/// the nook, Library, Downloads, Settings and Discover, as tabs at the top.
/// Downloads is the macOS Downloads page, and books open in the reader window.
struct FolioMacRootView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(HardcoverClient.self) private var hardcover
    @Environment(FolioMobileNavigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @AppStorage("folioIOS.onboardingCompleted") private var onboardingCompleted = false
    @State private var importing = false
    @State private var showingOnboarding = false
    @State private var importAfterOnboarding = false
    @State private var downloadToast: DownloadToast?
    @State private var shownBook: FolioMobileReading?
    @State private var settingsPath = NavigationPath()
    /// Testing aid: FOLIO_SHOT_EDIT opens Edit Details for the most recently opened book.
    @State private var shotEditing: FolioMobileReading?

    /// A short, actionable handoff: the person decides when to leave the current page.
    private struct DownloadToast: Identifiable {
        enum Kind { case queued, ready, failed }
        let id = UUID()
        let title: String
        let kind: Kind
        var bookID: UUID?
        var jobID: UUID?
    }

    var body: some View {
        lifecycle(events(presentations(tabs)))
    }

    /// The same tabs as Folio on iPhone and iPad, in the same order, with
    /// Discover set apart at the trailing end. The window's toolbar carries
    /// them, like the tab bar floating over the top of an iPad window.
    @ViewBuilder
    private var tabs: some View {
        @Bindable var navigation = navigation
        TabView(selection: $navigation.selectedTab) {
            Tab("Home", systemImage: "house", value: .home) { stack(.home) }
            Tab("Library", systemImage: "books.vertical", value: .library) { stack(.library) }
            Tab("Downloads", systemImage: "arrow.down.circle", value: .downloads) { stack(.downloads) }
            Tab("Settings", systemImage: "gearshape", value: .settings) { stack(.settings) }
            Tab("Discover", systemImage: "magnifyingglass", value: .search, role: .search) { stack(.search) }
        }
        // Each screen draws its own title row, so the window toolbar only
        // carries the window buttons and floats clear over the content.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // Settings and other Forms use the grouped Mac style, like System Settings,
        // instead of the two-column default that misaligns the shared rows.
        .formStyle(FolioMacFormStyle())
        .onAppear {
            // Every page has its own tab, so nothing goes under More.
            navigation.tabLayout = .full
            // Testing aid: screenshot runs can open a tab with FOLIO_SHOT_TAB.
            if ScreenshotMode.path != nil {
                switch ProcessInfo.processInfo.environment["FOLIO_SHOT_TAB"] {
                case "home": navigation.selectedTab = .home
                case "library": navigation.selectedTab = .library
                case "search": navigation.selectedTab = .search
                case "downloads": navigation.selectedTab = .downloads
                case "settings": navigation.selectedTab = .settings
                default: break
                }
                if ProcessInfo.processInfo.environment["FOLIO_SHOT_EDIT"] != nil,
                   let book = store.books.max(by: { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) }) {
                    shotEditing = FolioMobileReading(id: book.id)
                }
            }
        }
        .onChange(of: navigation.selectedTab, initial: true) { _, _ in
            // A new tab opens with nothing focused, so its search field
            // doesn't take every key typed before it's clicked.
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
        }
        .onChange(of: navigation.reading?.id) { _, id in
            // The shared screens ask to read a book; on the Mac that is the reader window.
            guard let id else { return }
            navigation.reading = nil
            openWindow(id: "reader", value: id)
        }
    }

    /// Each tab gets a fresh navigation stack when it is chosen, so a page
    /// pushed earlier never lingers there. Settings can be sent straight to
    /// one of its pages (Extensions, from Find Source).
    @ViewBuilder
    private func stack(_ tab: FolioMobileTab) -> some View {
        Group {
            if tab == .settings {
                NavigationStack(path: $settingsPath) { root(tab) }
            } else {
                NavigationStack { root(tab) }
            }
        }
        .id(navigation.navigationRootID)
    }

    private func root(_ tab: FolioMobileTab) -> some View {
        page(tab)
            .environment(\.folioTabRoot, true)
            .folioDetailDestinations()
            .navigationDestination(for: FolioMacSettingsRoute.self) { route in
                switch route {
                case .extensions: FolioMobileExtensionSettings()
                }
            }
    }

    @ViewBuilder
    private func page(_ tab: FolioMobileTab) -> some View {
        switch tab {
        case .home: FolioMobileHomeView(showImporter: { importing = true })
        case .library: FolioMobileLibraryView(showImporter: { importing = true })
        case .search: FolioMobileDiscoverView()
        case .downloads: DownloadingView().folioScreen()
        case .settings, .more: FolioMobileSettingsView(showImporter: { importing = true })
        }
    }

    private func presentations(_ content: some View) -> some View {
        content
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: BookFormat.importTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): store.importFiles(urls)
            case .failure(let error): store.lastError = error.localizedDescription
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let books = urls.filter { BookFormat.from(url: $0) != nil }
            store.importFiles(books)
            return !books.isEmpty
        }
        .sheet(item: $shownBook) { route in
            NavigationStack {
                FolioMobileBookDetail(bookID: route.id)
                    .folioDetailDestinations()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { shownBook = nil } }
                    }
            }
            .frame(minWidth: 720, minHeight: 640)
            .folioClosesOnOutsideClick()
        }
        .sheet(item: $shotEditing) { route in
            FolioMobileEditDetails(bookID: route.id)
                .folioSheetSize(width: 620, height: 640)
        }
        .sheet(isPresented: $showingOnboarding, onDismiss: {
            onboardingCompleted = true
            if importAfterOnboarding {
                importAfterOnboarding = false
                importing = true
            }
        }) {
            FolioMobileOnboardingView(
                finished: {
                    onboardingCompleted = true
                    showingOnboarding = false
                },
                importBooks: {
                    importAfterOnboarding = true
                    showingOnboarding = false
                }
            )
            .frame(width: 520, height: 640)
        }
        .alert("Import Failed", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("OK") { store.lastError = nil }
        } message: {
            Text(store.lastError ?? "")
        }
        .overlay(alignment: .top) { toast }
        .overlay { PopupHost() }
    }

    private func events(_ content: some View) -> some View {
        content
        .onReceive(NotificationCenter.default.publisher(for: .folioImport)) { _ in importing = true }
        .onReceive(NotificationCenter.default.publisher(for: .folioShowSources)) { _ in
            PopupCenter.shared.close()
            navigation.selectedTab = .settings
            settingsPath = NavigationPath()
            Task { @MainActor in settingsPath.append(FolioMacSettingsRoute.extensions) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioShowSettings)) { _ in
            navigation.selectedTab = .settings
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioShowBook)) { event in
            if let id = event.object as? UUID, store.book(id) != nil { shownBook = FolioMobileReading(id: id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: FolioMobileDownloadNotice.name)) { event in
            queuedToast(event)
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioDownloadEnqueued)) { event in
            queuedToast(event)
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioDownloadReady)) { event in
            let title = (event.userInfo?["title"] as? String) ?? "Book"
            withAnimation(.easeInOut(duration: 0.2)) {
                downloadToast = DownloadToast(title: title, kind: .ready,
                                              bookID: event.userInfo?["bookID"] as? UUID,
                                              jobID: event.userInfo?["jobID"] as? UUID)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .folioDownloadFailed)) { event in
            let title = (event.userInfo?["title"] as? String) ?? "Book"
            withAnimation(.easeInOut(duration: 0.2)) {
                downloadToast = DownloadToast(title: title, kind: .failed,
                                              jobID: event.userInfo?["jobID"] as? UUID)
            }
        }
    }

    private func lifecycle(_ content: some View) -> some View {
        content
        .onOpenURL(perform: handleIncomingURL)
        .onChange(of: hardcover.revision) { _, _ in
            Task { await FolioWidgetBridge.refreshHardcover() }
        }
        .task(id: downloadToast?.id) {
            guard downloadToast != nil else { return }
            try? await Task.sleep(for: .seconds(downloadToast?.kind == .ready ? 12 : 7))
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.2)) { downloadToast = nil }
            }
        }
        .task {
            if !onboardingCompleted && ScreenshotMode.path == nil { showingOnboarding = true }
        }
        .onChange(of: onboardingCompleted) { _, completed in
            if !completed && !showingOnboarding { showingOnboarding = true }
        }
    }

    private func queuedToast(_ event: Notification) {
        let title = (event.userInfo?["title"] as? String) ?? "Book"
        let already = (event.userInfo?["alreadyInProgress"] as? Bool) ?? false
        withAnimation(.easeInOut(duration: 0.2)) {
            downloadToast = DownloadToast(title: already ? "\(title) · already in progress" : title, kind: .queued)
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let downloadToast {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Image(systemName: downloadToast.kind == .ready ? "checkmark.circle.fill" :
                                      downloadToast.kind == .failed ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                        .foregroundStyle(downloadToast.kind == .ready ? FolioTheme.success :
                                         downloadToast.kind == .failed ? FolioTheme.caution : FolioTheme.olive)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(downloadToast.kind == .ready ? "Ready to read" :
                             downloadToast.kind == .failed ? "Download needs attention" : "Added to Downloads")
                            .font(.subheadline.weight(.semibold))
                        Text(downloadToast.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button { self.downloadToast = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss download notice")
                }
                HStack(spacing: 10) {
                    if downloadToast.kind == .ready,
                       let bookID = downloadToast.bookID, store.book(bookID) != nil {
                        Button("Read Now") {
                            openWindow(id: "reader", value: bookID)
                            self.downloadToast = nil
                        }
                        .folioGlassPill(prominent: true)
                    } else if downloadToast.kind == .failed, let jobID = downloadToast.jobID {
                        Button("Retry") {
                            DownloadQueue.shared.retry(jobID)
                            self.downloadToast = nil
                        }
                        .folioGlassPill(prominent: true)
                    }
                    Button("View Downloads") {
                        navigation.selectedTab = .downloads
                        self.downloadToast = nil
                    }
                    .folioGlassPill()
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: 420)
            .folioCreamGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.top, 10)
            .accessibilityIdentifier("folio.downloadToast")
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if store.importing > 0 {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Importing books…").font(.subheadline)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .folioCreamGlass(in: Capsule())
            .padding(.top, 10)
            .accessibilityIdentifier("folio.importing")
        }
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            store.importFiles([url])
            return
        }
        guard url.scheme == "folio-reader" else { return }
        let component = url.pathComponents.dropFirst().first
        switch url.host() {
        case "read":
            if let id = component.flatMap(UUID.init(uuidString:)), store.book(id) != nil {
                openWindow(id: "reader", value: id)
            }
        case "library", "collection": navigation.selectedTab = .library
        case "shelf":
            if let raw = component.flatMap(Int.init), let status = HCStatus(rawValue: raw) {
                navigation.openShelf(status)
            } else {
                navigation.selectedTab = .library
            }
        case "downloads": navigation.selectedTab = .downloads
        case "goals": navigation.selectedTab = .home
        default: break
        }
    }
}

/// Pages of Settings that other screens open directly.
enum FolioMacSettingsRoute: Hashable {
    case extensions
}

/// The grouped Mac form, as wide as every other page's column. AppKit sizes
/// a grouped form to its rows and stops at a readable width of about 700
/// points, so each row is asked for the column's width, which carries its
/// section out to the same side margins as Discover and the other pages.
struct FolioMacFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        FolioMacWideForm(content: configuration.content)
    }
}

private struct FolioMacWideForm: View {
    let content: FormStyleConfiguration.Content
    @State private var width: CGFloat = 0

    /// The page column, less its 20 point margins and the row's own padding.
    private var rowWidth: CGFloat { max(0, min(width, FolioTheme.pageWidth) - 40 - 20) }

    var body: some View {
        Form {
            ForEach(sections: content) { section in
                Section {
                    ForEach(subviews: section.content) { row in
                        row.frame(minWidth: rowWidth, alignment: .leading)
                            // AppKit still draws its separators at the readable
                            // width, short of the wider rows, so rows go without.
                            .listRowSeparator(.hidden)
                    }
                } header: {
                    section.header.frame(minWidth: rowWidth, alignment: .leading)
                } footer: {
                    section.footer.frame(minWidth: rowWidth, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
