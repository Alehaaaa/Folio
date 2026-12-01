import SwiftUI

/// Downloads continue in the queue while the person uses any other part of Folio.
struct DownloadingView: View {
    @State private var downloads = DownloadQueue.shared
    @Environment(LibraryStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var filter: DownloadFilter = .all
    @State private var inspectedJob: DownloadJob?
    @State private var copiedJob: UUID?
    @State private var expandedLogs: Set<UUID> = []

    /// History shows its latest few until See all opens the rest.
    private enum DownloadFilter { case all, history }

    private var activeJobs: [DownloadJob] {
        downloads.jobs.filter { $0.stage.isActive }.sorted { $0.createdAt > $1.createdAt }
    }

    private var attentionJobs: [DownloadJob] {
        downloads.jobs.filter { $0.stage == .failed }.sorted { $0.updatedAt > $1.updatedAt }
    }

    private var historyJobs: [DownloadJob] {
        downloads.jobs.filter { $0.stage == .completed || $0.stage == .cancelled }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // The same single row as on iPhone and iPad: no counts under the title.
                HStack(spacing: 10) {
                    Label("Parallel downloads", systemImage: "arrow.down.circle.dotted")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(FolioTheme.ink)
                    Spacer(minLength: 8)
                    Stepper(value: $downloads.maxConcurrentDownloads, in: 1...8) {
                        Text("\(downloads.maxConcurrentDownloads) at once")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(FolioTheme.muted)
                    }
                    .fixedSize()
                    .help("Source limits still apply")
                }
                .accessibilityIdentifier("folio.downloads.concurrency")

                if downloads.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("No Downloads Yet", systemImage: "arrow.down.circle")
                    } description: {
                        Text("Choose Find Source in a book's details to start a download.")
                    }
                    .foregroundStyle(FolioTheme.muted)
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else {
                    section("In Progress", jobs: activeJobs)
                    section("Needs Attention", jobs: attentionJobs)

                    if activeJobs.isEmpty && attentionJobs.isEmpty {
                        Label("No active downloads", systemImage: "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(FolioTheme.muted)
                    }

                    historySection
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 32)
            .folioPageColumn()
        }
        .folioScreen()
        .folioPageHeader("Downloads") {
            if !historyJobs.isEmpty {
                FolioHeaderIcon(symbol: "trash", label: "Clear History") {
                    downloads.clearHistory()
                }
                .help("Clear finished and cancelled downloads")
                .accessibilityIdentifier("folio.downloads.clearHistory")
            }
        }
        .sheet(item: $inspectedJob) { selection in
            downloadDetailSheet(for: selection.id)
                .folioClosesOnOutsideClick()
        }
        .onAppear {
            // Testing aid: FOLIO_SHOT_JOB opens the latest download's details.
            if ScreenshotMode.path != nil, ProcessInfo.processInfo.environment["FOLIO_SHOT_JOB"] != nil {
                inspectedJob = historyJobs.first ?? downloads.jobs.first
            }
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(title)
                .font(.folioDisplay(.title2, weight: .semibold))
                .foregroundStyle(FolioTheme.ink)
            Text("\(count)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(FolioTheme.muted)
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !historyJobs.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    sectionTitle("History", count: historyJobs.count)
                    Spacer()
                    if historyJobs.count > 4 {
                        Button(filter == .history ? "Show less" : "See all") {
                            withAnimation(.smooth(duration: 0.25)) { filter = filter == .history ? .all : .history }
                        }
                        .folioGlassPill()
                    }
                }
                rows(filter == .history ? historyJobs : Array(historyJobs.prefix(4)))
                Text("Downloaded books are also in your Library.")
                    .font(.caption)
                    .foregroundStyle(FolioTheme.muted)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, jobs: [DownloadJob]) -> some View {
        if !jobs.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(title, count: jobs.count)
                rows(jobs)
            }
        }
    }

    /// One cream card holding a row per download, with hairlines between.
    private func rows(_ jobs: [DownloadJob]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                if index > 0 {
                    Rectangle().fill(FolioTheme.line.opacity(0.7)).frame(height: 0.5)
                        .padding(.leading, 76)
                }
                row(job)
            }
        }
        .folioCard()
    }

    private func jobTitle(_ job: DownloadJob) -> String {
        let title = job.importedBookID.flatMap { store.book($0) }
            .map { FolioBookOverrides.shared.downloadedTitle($0) }
        let display = job.displayTitle(importedTitle: title)
        guard title == nil, let id = job.hardcoverBookID,
              let language = BookLanguage.code(job.expectedLanguage) else { return display }
        return FolioBookOverrides.shared.bestTitle(display, for: id, language: language)
    }

    private func jobCover(_ job: DownloadJob, cornerRadius: CGFloat) -> CoverArt {
        let book = job.importedBookID.flatMap { store.book($0) }
        return CoverArt(title: jobTitle(job), author: job.author,
                        local: book.flatMap { store.coverURL($0) },
                        remote: job.cover, cornerRadius: cornerRadius)
    }

    private func row(_ job: DownloadJob) -> some View {
        HStack(spacing: 14) {
            jobCover(job, cornerRadius: 4)
                .frame(width: 44, height: 66)
            VStack(alignment: .leading, spacing: 3) {
                Text(jobTitle(job))
                    .font(.body.weight(.medium))
                    .foregroundStyle(FolioTheme.ink)
                    .lineLimit(1)
                if !job.author.isEmpty {
                    Text(job.author)
                        .font(.callout)
                        .foregroundStyle(FolioTheme.muted)
                        .lineLimit(1)
                }
                HStack(spacing: 5) {
                    if job.stage.isActive {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: stageSymbol(job.stage))
                    }
                    Text(job.stage.isActive && !job.statusText.isEmpty ? job.statusLine : stageName(job.stage))
                        .lineLimit(1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(stageColor(job.stage))
            }
            Spacer(minLength: 12)
            quickAction(job)
            Button { inspectedJob = job } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(FolioTheme.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More options for \(jobTitle(job))")
            .help("Download details and options")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func quickAction(_ job: DownloadJob) -> some View {
        if job.stage == .completed, let id = job.importedBookID, store.book(id) != nil {
            Button("Read", systemImage: "book.fill") { openWindow(id: "reader", value: id) }
                .folioGlassPill(prominent: true)
        } else if downloads.canRetry(job) && (job.stage == .failed || job.stage == .cancelled) {
            Button("Retry", systemImage: "arrow.clockwise") { downloads.retry(job.id) }
                .folioGlassPill(prominent: job.stage == .failed)
        } else if !job.stage.isActive {
            Button("Find Copy", systemImage: "magnifyingglass") { inspectedJob = job }
                .folioGlassPill()
        }
    }

    /// The same detail as on iPhone and iPad: the book, one status card, one
    /// main action with the rest in a menu, and the activity folded away.
    private func downloadDetailSheet(for id: UUID) -> some View {
        NavigationStack {
            ScrollView {
                if let job = downloads.jobs.first(where: { $0.id == id }) {
                    jobDetail(job).padding(22)
                } else {
                    ContentUnavailableView("Download Removed", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity, minHeight: 220)
                }
            }
            .navigationTitle("Download Details")
            .folioScreen()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { inspectedJob = nil } }
            }
        }
        .frame(width: 520, height: 520)
    }

    private func jobDetail(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                jobCover(job, cornerRadius: 4)
                    .frame(width: 52, height: 74)
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                VStack(alignment: .leading, spacing: 5) {
                    Text(jobTitle(job))
                        .font(.folioDisplay(.title3))
                        .foregroundStyle(FolioTheme.ink)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Text(job.author.isEmpty ? "Unknown Author" : job.author)
                        .font(.subheadline)
                        .foregroundStyle(FolioTheme.muted)
                        .lineLimit(1)
                }
            }
            jobStatus(job)
            jobActions(for: job)
            if !job.detailLog.isEmpty { activityLog(job) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The stage, what it is doing now, and the error when there is one.
    private func jobStatus(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Group {
                    if job.stage.isActive && job.transferFraction == nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: job.stage.isActive ? "arrow.down.circle" : stageSymbol(job.stage))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(job.stage.isActive ? FolioTheme.olive : stageColor(job.stage))
                    }
                }
                .frame(width: 20, height: 20)
                Text(statusHeadline(job))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(job.stage.isActive ? FolioTheme.ink : stageColor(job.stage))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            if let fraction = job.transferFraction {
                ProgressView(value: fraction).tint(FolioTheme.olive)
            }
            if job.stage == .failed, let error = job.error, !error.isEmpty {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(FolioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .folioCard(cornerRadius: 16)
    }

    /// Live status while working; once finished, the outcome and language.
    private func statusHeadline(_ job: DownloadJob) -> String {
        if job.stage.isActive {
            if let amount = job.transferLabel { return "Downloading · \(amount)" }
            return job.statusText.isEmpty ? stageName(job.stage) : job.statusLine
        }
        let language = job.sourceName != nil && job.expectedLanguage == nil ? "Language unverified" : displayLanguage(job.expectedLanguage)
        return "\(stageName(job.stage)) · \(language)"
    }

    /// One main action, with everything else in a single menu beside it.
    private func jobActions(for job: DownloadJob) -> some View {
        HStack(spacing: 10) {
            primaryAction(for: job)
            Menu {
                secondaryActions(for: job)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 26, height: 30)
            }
            .menuIndicator(.hidden)
            .folioGlassPill()
            .accessibilityLabel("More Actions")
        }
    }

    @ViewBuilder
    private func primaryAction(for job: DownloadJob) -> some View {
        if job.stage.isActive {
            FolioGlassButton(title: "Cancel", systemImage: "xmark", fullWidth: true) {
                downloads.cancel(job.id)
            }
        } else if job.stage == .completed, let id = job.importedBookID, let book = store.book(id) {
            FolioGlassButton(title: book.lastOpenedAt == nil ? "Read Now" : "Continue Reading",
                             systemImage: "book.fill", prominent: true, fullWidth: true) {
                inspectedJob = nil
                openWindow(id: "reader", value: id)
            }
        } else if downloads.canRetry(job) {
            FolioGlassButton(title: job.stage == .completed ? "Find Another Copy" : "Retry",
                             systemImage: "arrow.clockwise", prominent: true, fullWidth: true) {
                downloads.retry(job.id)
            }
        } else {
            FolioGlassButton(title: "Choose Source", systemImage: "list.bullet", fullWidth: true) {
                inspectedJob = nil
                showManualPicker(for: job)
            }
        }
    }

    @ViewBuilder
    private func secondaryActions(for job: DownloadJob) -> some View {
        let imported = job.stage == .completed && job.importedBookID.flatMap { store.book($0) } != nil
        if imported, let id = job.importedBookID {
            Button("Book Details", systemImage: "info.circle") {
                inspectedJob = nil
                BookDetailsPresenter.showLocal(id)
            }
        }
        if !job.stage.isActive && !imported {
            if job.sourceName == nil {
                Menu {
                    ForEach(BookLanguage.downloadChoices(current: job.expectedLanguage), id: \.self) { code in
                        Button {
                            downloads.retry(job.id, expectedLanguage: code)
                        } label: {
                            if BookLanguage.code(job.expectedLanguage) == code {
                                Label(BookLanguage.displayName(code), systemImage: "checkmark")
                            } else {
                                Text(BookLanguage.displayName(code))
                            }
                        }
                    }
                } label: {
                    Label("Retry in Language", systemImage: "globe")
                }
            }
            Button("Choose Source", systemImage: "list.bullet") {
                inspectedJob = nil
                showManualPicker(for: job)
            }
        }
        Button(copiedJob == job.id ? "Copied" : "Copy Log", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(DownloadQueue.diagnostics(job, platform: "macOS"), forType: .string)
            withAnimation(.snappy) { copiedJob = job.id }
            Task {
                try? await Task.sleep(for: .seconds(2))
                if copiedJob == job.id { withAnimation(.snappy) { copiedJob = nil } }
            }
        }
        if !job.stage.isActive {
            Divider()
            Button("Dismiss", systemImage: "xmark", role: .destructive) {
                inspectedJob = nil
                downloads.dismiss(job.id)
            }
        }
    }

    /// Newest first, time and message on separate lines, folded by default.
    private func activityLog(_ job: DownloadJob) -> some View {
        let open = expandedLogs.contains(job.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy) {
                    if open { expandedLogs.remove(job.id) } else { expandedLogs.insert(job.id) }
                }
            } label: {
                HStack {
                    Text("Download activity")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FolioTheme.muted)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FolioTheme.muted)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(job.detailLog.enumerated().reversed()), id: \.offset) { index, entry in
                        let parts = logParts(entry)
                        VStack(alignment: .leading, spacing: 2) {
                            if let time = parts.time {
                                Text(time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            Text(parts.message)
                                .font(.footnote)
                                .foregroundStyle(FolioTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 9)
                        if index > 0 { Divider() }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
                .folioCard(cornerRadius: 16)
                .padding(.top, 12)
                .transition(.opacity)
            }
        }
    }

    /// "14:35:44 · Anna's Archive: …" becomes its time and its message.
    private func logParts(_ entry: String) -> (time: String?, message: String) {
        guard let range = entry.range(of: " · ") else { return (nil, entry) }
        let time = String(entry[..<range.lowerBound])
        guard time.count <= 12, time.first?.isNumber == true else { return (nil, entry) }
        return (time, String(entry[range.upperBound...]))
    }

    private func displayLanguage(_ raw: String?) -> String {
        switch BookLanguage.code(raw) ?? BookLanguage.preferred {
        case "en": "English"
        case "es": "Spanish"
        case "de": "German"
        case "fr": "French"
        case "it": "Italian"
        case "pt": "Portuguese"
        default: raw ?? BookLanguage.preferred
        }
    }

    private func showManualPicker(for job: DownloadJob) {
        PopupCenter.shared.show(AnyView(
            FindCopyPanel(title: job.title, author: job.author, hardcoverBookID: job.hardcoverBookID,
                          hardcoverPages: job.hardcoverPages, cover: job.cover, failedJobID: job.id)
        )) {}
    }

    private func stageName(_ stage: DownloadJob.Stage) -> String {
        switch stage {
        case .queued: "Queued"
        case .searching: "Searching"
        case .choosing: "Selecting a Copy"
        case .downloading: "Downloading"
        case .importing: "Adding to Library"
        case .completed: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    private func stageSymbol(_ stage: DownloadJob.Stage) -> String {
        switch stage {
        case .queued: "clock"
        case .searching: "magnifyingglass"
        case .choosing: "checkmark.circle"
        case .downloading: "arrow.down.circle"
        case .importing: "books.vertical"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    private func stageColor(_ stage: DownloadJob.Stage) -> Color {
        switch stage {
        case .queued, .searching, .choosing, .downloading, .importing: FolioTheme.olive
        case .completed: FolioTheme.success
        case .failed: FolioTheme.caution
        case .cancelled: FolioTheme.muted
        }
    }
}

/// The detail sheet's card in the nook's cream.
private struct FolioDownloadCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .folioCard()
    }
}
