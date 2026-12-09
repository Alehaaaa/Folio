import SwiftUI

extension View {
    /// Every app-wide store and shared model, so any screen reads it with
    /// `@Environment(Store.self)` instead of reaching for its `.shared` copy.
    /// Applied to each window's root; sheets and pushed pages inherit it.
    func folioStores() -> some View {
        modifier(FolioStores())
    }
}

private struct FolioStores: ViewModifier {
    func body(content: Content) -> some View {
        content
            .environment(LibraryStore.shared)
            .environment(HardcoverClient.shared)
            .environment(GoodreadsClient.shared)
            .environment(ReaderPrefsStore.shared)
            .environment(ExtensionStore.shared)
            .environment(DownloadQueue.shared)
            .environment(FolioBookOverrides.shared)
            .environment(FolioMyRatings.shared)
            .environment(FolioNookStore.shared)
            .environment(FolioListsStore.shared)
            .environment(ReadingAnnotationsStore.shared)
            .environment(ReadingReminders.shared)
            .environment(FolioShelfSync.shared)
            .environment(FolioSavedSeries.shared)
            .environment(FolioFollowedAuthors.shared)
            .environment(FolioKoboSync.shared)
            .environment(FolioCloudSync.shared)
            .environment(FolioEncryptedDNS.shared)
            .environment(FolioCoverPeek.shared)
            .environment(FolioMobileShelvesModel.shared)
            .environment(FolioMobileDiscoverFeed.shared)
            .environment(FolioHomeGenreRows.shared)
            .environment(FolioBecauseYouRead.shared)
            #if os(iOS)
            .environment(FolioUpdateChecker.shared)
            .environment(FolioShortcutRouter.shared)
            #else
            .environment(PopupCenter.shared)
            #endif
    }
}
