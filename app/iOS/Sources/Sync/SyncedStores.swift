import Foundation

/// Everything Folio Sync carries besides library books: your status and
/// rating for every book (FolioBookStates, merged book by book), followed
/// authors, saved series, edits to books you don't own, the Home nook,
/// collections, reading time and goals, library and reading preferences,
/// the reader's look and your extensions' order and settings. What depends
/// on the screen (nook shelf count, text size, margins) stays on each device.
@MainActor
enum FolioSyncedStores {
    static func register() {
        FolioSyncedValues.register("bookStates",
            read: { FolioBookStates.shared.syncJSON },
            write: { FolioBookStates.shared.adoptSynced($0) })
        FolioSyncedValues.register("followedAuthors",
            read: { FolioFollowedAuthors.shared.syncJSON },
            write: { FolioFollowedAuthors.shared.adoptSynced($0) })
        FolioSyncedValues.register("savedSeries",
            read: { FolioSavedSeries.shared.syncJSON },
            write: { FolioSavedSeries.shared.adoptSynced($0) })
        FolioSyncedValues.register("bookEdits",
            read: { FolioBookOverrides.shared.syncJSON },
            write: { FolioBookOverrides.shared.adoptSynced($0) })
        FolioSyncedValues.register("shownEditions",
            read: { FolioBookOverrides.shared.shownSyncJSON },
            write: { FolioBookOverrides.shared.adoptShown($0) })
        FolioSyncedValues.register("nook",
            read: { FolioNookStore.shared.syncJSON },
            write: { FolioNookStore.shared.adoptSynced($0) })
        FolioSyncedValues.register("extensions",
            read: { ExtensionStore.shared.syncJSON },
            write: { ExtensionStore.shared.adoptSynced($0) })
        FolioSyncedValues.register("readerLook",
            read: { ReaderPrefsStore.shared.syncJSON },
            write: { ReaderPrefsStore.shared.adoptSynced($0) })
        FolioSyncedValues.register("preferences",
            read: { FolioSyncedLibrary.preferencesJSON },
            write: { FolioSyncedLibrary.adoptPreferences($0) })
        FolioSyncedValues.register("collections",
            read: { FolioSyncedLibrary.collectionsJSON },
            write: { FolioSyncedLibrary.adoptCollections($0) })
        FolioSyncedValues.register("readingTime",
            read: { FolioSyncedLibrary.readingTimeJSON },
            write: { FolioSyncedLibrary.adoptReadingTime($0) })
    }
}

/// Library-wide values: preferences, collections and reading time.
@MainActor
enum FolioSyncedLibrary {
    private static var defaults: UserDefaults { .standard }
    private static var store: LibraryStore { .shared }

    // MARK: Preferences

    private struct Preferences: Codable, Equatable {
        var bookLanguage: String?
        var librarySort: String?
        var libraryReversed: Bool
        var libraryHideRead: Bool
        var dailyMinutes: Int
        var booksPerYear: Int
    }

    static var preferencesJSON: String? {
        FolioSyncedJSON.encode(Preferences(
            bookLanguage: defaults.string(forKey: BookLanguage.readingLanguageKey).flatMap { $0.isEmpty ? nil : $0 },
            librarySort: defaults.string(forKey: "folio.librarySort"),
            libraryReversed: defaults.bool(forKey: "folio.libraryReversed"),
            libraryHideRead: defaults.bool(forKey: "folio.libraryHideRead"),
            dailyMinutes: store.data.goals.dailyMinutes,
            booksPerYear: store.data.goals.booksPerYear))
    }

    static func adoptPreferences(_ json: String) {
        guard let p: Preferences = FolioSyncedJSON.decode(json) else { return }
        defaults.set(p.bookLanguage ?? "", forKey: BookLanguage.readingLanguageKey)
        if let sort = p.librarySort { defaults.set(sort, forKey: "folio.librarySort") }
        defaults.set(p.libraryReversed, forKey: "folio.libraryReversed")
        defaults.set(p.libraryHideRead, forKey: "folio.libraryHideRead")
        if store.data.goals.dailyMinutes != p.dailyMinutes || store.data.goals.booksPerYear != p.booksPerYear {
            store.data.goals.dailyMinutes = p.dailyMinutes
            store.data.goals.booksPerYear = p.booksPerYear
            store.save()
        }
    }

    // MARK: Collections

    /// Collections by name: when each was made and removed, and their order.
    /// Merged, so a collection added on one device and another removed on a
    /// second both stand.
    private struct Collections: Codable, Equatable {
        var order: [String]
        var added: [String: Date]
        var removed: [String: Date]
    }

    static var collectionsJSON: String? {
        let names = store.data.collections.map(\.name)
        let removed = (store.data.collectionsRemovedAt ?? [:]).filter { $0.value > Date().addingTimeInterval(-180 * 24 * 3600) }
        guard !names.isEmpty || !removed.isEmpty else { return nil }
        return FolioSyncedJSON.encode(Collections(
            order: names,
            added: (store.data.collectionsAddedAt ?? [:]).filter { names.contains($0.key) },
            removed: removed))
    }

    static func adoptCollections(_ json: String) {
        guard let theirs: Collections = FolioSyncedJSON.decode(json) else { return }
        var added = store.data.collectionsAddedAt ?? [:]
        var removed = store.data.collectionsRemovedAt ?? [:]
        added.merge(theirs.added) { max($0, $1) }
        removed.merge(theirs.removed) { max($0, $1) }
        func live(_ name: String) -> Bool {
            guard let gone = removed[name] else { return true }
            return (added[name] ?? .distantPast) > gone
        }
        var collections = store.data.collections.filter { live($0.name) }
        let dropped = Set(store.data.collections.map(\.id)).subtracting(collections.map(\.id))
        for name in theirs.order where live(name) && !collections.contains(where: { $0.name == name }) {
            collections.append(BookCollection(name: name))
        }
        // Their order first, then collections only this device has.
        let rank = Dictionary(theirs.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let mine = Dictionary(collections.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        collections.sort { (rank[$0.name] ?? Int.max, mine[$0.id] ?? 0) < (rank[$1.name] ?? Int.max, mine[$1.id] ?? 0) }
        store.data.collections = collections
        store.data.collectionsAddedAt = added
        store.data.collectionsRemovedAt = removed
        if !dropped.isEmpty {
            for i in store.data.books.indices { store.data.books[i].collections.subtract(dropped) }
        }
        store.save()
    }

    // MARK: Reading time

    /// Each device's own reading time by day (the last year), so goals and
    /// streaks count reading on all of them. Each device only adds to its own.
    static var readingTimeJSON: String? {
        let me = FolioCloudSync.shared.deviceID
        let cutoff = Date().addingTimeInterval(-400 * 24 * 3600).dayKey
        var all = (store.data.peerSecondsByDay ?? [:]).filter { $0.key != me }
        all[me] = store.data.secondsByDay
        let trimmed = all.mapValues { days in
            days.filter { $0.key >= cutoff }.mapValues { $0.rounded() }
        }.filter { !$0.value.isEmpty }
        return trimmed.isEmpty ? nil : FolioSyncedJSON.encode(trimmed)
    }

    static func adoptReadingTime(_ json: String) {
        guard let theirs: [String: [String: Double]] = FolioSyncedJSON.decode(json) else { return }
        let me = FolioCloudSync.shared.deviceID
        var peers = store.data.peerSecondsByDay ?? [:]
        var changed = false
        for (device, days) in theirs where device != me {
            for (day, seconds) in days where (peers[device]?[day] ?? 0) < seconds {
                peers[device, default: [:]][day] = seconds
                changed = true
            }
        }
        guard changed else { return }
        store.data.peerSecondsByDay = peers
        store.save()
    }
}

/// Stable JSON for synced settings: sorted keys, so the same value always
/// reads the same and isn't taken for a change.
enum FolioSyncedJSON {
    static func encode<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func decode<T: Decodable>(_ json: String) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(T.self, from: Data(json.utf8))
    }
}
