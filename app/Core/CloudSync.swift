import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

// MARK: - Synced settings

/// Settings that travel with Folio Sync as a whole (your ratings, followed
/// authors, saved series, edits to books). Each store registers how to read
/// itself as JSON and how to take another device's copy.
@MainActor
enum FolioSyncedValues {
    struct Entry {
        let read: @MainActor () -> String?
        let write: @MainActor (String) -> Void
    }

    private(set) static var entries: [String: Entry] = [:]

    static func register(_ name: String, read: @escaping @MainActor () -> String?, write: @escaping @MainActor (String) -> Void) {
        entries[name] = Entry(read: read, write: write)
    }

    /// A store calls this after a change, so it goes out with the next sync.
    static func changed() {
        FolioCloudSync.shared.localChanged()
    }

    static func current() -> [String: String] {
        entries.compactMapValues { $0.read() }
    }
}

// MARK: - Automatic retry policy

struct CloudSyncRetry {
    private(set) var failures = 0
    private(set) var nextAttempt = Date.distantPast

    mutating func recordFailure(at now: Date, minimumDelay: TimeInterval = 0) {
        failures = min(failures + 1, 5)
        let delay = min(180, 15 * pow(2, Double(failures - 1)))
        nextAttempt = now.addingTimeInterval(max(minimumDelay, delay))
    }

    mutating func reset() { self = Self() }
}

// MARK: - Engine

@Observable
@MainActor
final class FolioCloudSync {
    static let shared = FolioCloudSync()

    /// The public store that holds each sync code's sealed document.
    nonisolated static let store = URL(string: "https://textdb.dev/api/data/")!

    private static let enabledKey = "folio.cloudSync.enabled"
    private static let codeKey = "folio.cloudSync.code"
    private static let fetchKey = "folio.cloudSync.fetchBooks"

    /// Books added on another device come here too: the same file, sent by
    /// that device, or from the download sources when it can't send it.
    var fetchBooks: Bool {
        didSet {
            UserDefaults.standard.set(fetchBooks, forKey: Self.fetchKey)
            if fetchBooks, isEnabled { requestSync(after: 0) }
        }
    }
    /// Books this device asked the download queue for in the last sync.
    private(set) var lastFetched = 0

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if oldValue != isEnabled { configurationRevision &+= 1 }
            if isEnabled {
                retry.reset()
                requestSync(after: 0)
            } else {
                pending?.cancel()
                pending = nil
                followUp = false
            }
        }
    }
    private(set) var code: String

    /// Where devices meet: Folio's own store (a sync code, nothing to set
    /// up) or your WebDAV server, which also keeps every book's file.
    enum Backend: String { case folio, webdav }
    private static let backendKey = "folio.cloudSync.backend"
    private static let davAddressKey = "folio.webdav.address"
    private static let davUserKey = "folio.webdav.user"
    private(set) var backend: Backend
    private(set) var webdavAddress: String
    private(set) var webdavUser: String
    /// The WebDAV server for this round, when that's where devices meet.
    @ObservationIgnored private var dav: FolioWebDAV?

    private var configuredDAV: FolioWebDAV? {
        guard backend == .webdav, let base = FolioWebDAV.baseURL(webdavAddress) else { return nil }
        return FolioWebDAV(base: base, user: webdavUser, password: FolioWebDAVKeychain.read() ?? "")
    }

    /// Checks the server, then syncs through it.
    func useWebDAV(address: String, user: String, password: String) async throws {
        guard let base = FolioWebDAV.baseURL(address) else {
            throw NSError(domain: "Folio", code: 60, userInfo: [NSLocalizedDescriptionKey: "That isn't a web address."])
        }
        let user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        try await FolioWebDAV(base: base, user: user, password: password).check()
        FolioWebDAVKeychain.write(password)
        webdavAddress = base.absoluteString
        webdavUser = user
        UserDefaults.standard.set(webdavAddress, forKey: Self.davAddressKey)
        UserDefaults.standard.set(webdavUser, forKey: Self.davUserKey)
        switchBackend(.webdav)
        isEnabled = true
    }

    func useFolioServer() { switchBackend(.folio) }

    private func switchBackend(_ next: Backend) {
        configurationRevision &+= 1
        retry.reset()
        guard next != backend else { requestSync(after: 0); return }
        backend = next
        UserDefaults.standard.set(next.rawValue, forKey: Self.backendKey)
        // Files offered through the other store aren't there.
        state.offers = nil
        state.davUploads = nil
        state.sentPictures = nil
        state.davSeen = nil
        // Books asked for through the other store are asked for again here.
        state.skipsVersion = nil
        saveState()
        lastPushed = nil
        peers = []
        lastSync = nil
        lastError = nil
        requestSync(after: 0)
    }

    private(set) var syncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    /// Other devices on this sync code, newest first.
    private(set) var peers: [(name: String, platform: String, savedAt: Date)] = []
    /// Books updated from another device in the last sync.
    private(set) var lastApplied = 0

    /// Books open in a reader: their position is the reader's until it closes.
    @ObservationIgnored var openBooks: Set<UUID> = []

    @ObservationIgnored private var state: CloudSyncState
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var retry = CloudSyncRetry()
    @ObservationIgnored private var configurationRevision = 0
    @ObservationIgnored private var followUp = false
    @ObservationIgnored private var lastPushed: CloudSyncDeviceDoc?
    @ObservationIgnored private var lastPushAt = Date.distantPast
    @ObservationIgnored private var started = false
    /// Which copy of its file each library book has (hash, when, edited).
    @ObservationIgnored private var fileIDs: [UUID: CloudSyncFileID] = [:]
    /// Files are waiting to go to or come from another device.
    @ObservationIgnored private var transfersPending = false

    private var stateURL: URL { LibraryStore.shared.baseDir.appendingPathComponent("sync-state.json") }

    private init() {
        let env = ProcessInfo.processInfo.environment
        let defaults = UserDefaults.standard
        if let c = env["FOLIO_SYNC_CODE"].flatMap(CloudSyncMerge.normalizedCode) {
            code = c
        } else if let c = defaults.string(forKey: Self.codeKey), !c.isEmpty {
            code = c
        } else {
            let fresh = CloudSyncMerge.newCode()
            defaults.set(fresh, forKey: Self.codeKey)
            code = fresh
        }
        isEnabled = env["FOLIO_SYNC_CODE"] != nil || defaults.bool(forKey: Self.enabledKey)
        // Books from other devices always come: the option to turn it off is gone (1.0.147).
        fetchBooks = true
        defaults.removeObject(forKey: Self.fetchKey)
        backend = Backend(rawValue: defaults.string(forKey: Self.backendKey) ?? "") ?? .folio
        webdavAddress = defaults.string(forKey: Self.davAddressKey) ?? ""
        webdavUser = defaults.string(forKey: Self.davUserKey) ?? ""
        state = CloudSyncState()
        if let raw = try? Data(contentsOf: stateURL),
           let saved = try? JSONDecoder.folioSync.decode(CloudSyncState.self, from: raw) {
            state = saved
        } else {
            saveState()
        }
    }

    var deviceID: String { state.deviceID }

    /// Starts syncing for the life of the app: now, after library changes,
    /// and every minute while the app is in use.
    func start() {
        guard !started else { return }
        started = true
        LibraryStore.didSave = { [weak self] in self?.localChanged() }
        LibraryStore.didRemove = { [weak self] book in self?.removedHere(book) }
        NotificationCenter.default.addObserver(forName: .folioDownloadReady, object: nil, queue: .main) { [weak self] note in
            guard let job = note.userInfo?["jobID"] as? UUID, let book = note.userInfo?["bookID"] as? UUID else { return }
            MainActor.assumeIsolated { self?.fetched(job: job, book: book) }
        }
        NotificationCenter.default.addObserver(forName: .folioDownloadFailed, object: nil, queue: .main) { [weak self] note in
            guard let job = note.userInfo?["jobID"] as? UUID else { return }
            MainActor.assumeIsolated { self?.fetchFailed(job: job) }
        }
        // Settings saved anywhere (the nook, preferences, extensions) go out soon after.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        requestSync(after: 0)
        // Changes from other devices arrive within 15 seconds while the app
        // is open, and every few seconds while books are on their way.
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let wait: UInt64 = (self?.transfersPending ?? false) ? 4 : 15
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                await self?.syncNow(automatic: true, queueIfBusy: false)
            }
        }
    }

    /// Joins another device's sync code; this device's books merge into it.
    func join(_ raw: String) -> Bool {
        guard let c = CloudSyncMerge.normalizedCode(raw) else { return false }
        configurationRevision &+= 1
        code = c
        UserDefaults.standard.set(c, forKey: Self.codeKey)
        lastPushed = nil
        peers = []
        isEnabled = true
        requestSync(after: 0)
        return true
    }

    /// Leaves the shared code for a fresh one of this device's own.
    func resetCode() {
        configurationRevision &+= 1
        retry.reset()
        code = CloudSyncMerge.newCode()
        UserDefaults.standard.set(code, forKey: Self.codeKey)
        lastPushed = nil
        peers = []
        requestSync(after: 0)
    }

    /// Reading saves every page turn: those changes go out at most every 5 seconds.
    func localChanged() {
        guard isEnabled, pending == nil else { return }
        let wait = max(1, 5 - Date().timeIntervalSince(lastPushAt))
        requestSync(after: wait)
    }

    /// Defaults change often (and when another device's settings are taken),
    /// so only a real difference in what syncs starts a round.
    private func settingsChanged() {
        guard isEnabled, pending == nil, !checkingSettings else { return }
        checkingSettings = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            self.checkingSettings = false
            guard self.pending == nil else { return }
            let now = FolioSyncedValues.current()
            let stamps = self.state.valueStamps ?? [:]
            guard now.contains(where: { stamps[$0.key]?.fingerprint != $0.value }) else { return }
            self.localChanged()
        }
    }
    @ObservationIgnored private var checkingSettings = false

    func requestSync(after seconds: Double) {
        guard isEnabled else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            await self.syncNow(automatic: true)
        }
    }

    func networkRestored() {
        retry.reset()
        requestSync(after: 1)
    }

    func readerOpened(_ id: UUID) { openBooks.insert(id) }

    func readerClosed(_ id: UUID) {
        openBooks.remove(id)
        requestSync(after: 1)
        FolioKoboSync.shared.requestSync(after: 2)
    }

    // MARK: One round

    func syncNow(automatic: Bool = false, queueIfBusy: Bool = true) async {
        // The periodic check need not schedule an extra round. A save or an
        // explicit request during an in-flight round must not get lost.
        guard isEnabled, FolioNetworkStatus.shared.isOnline else { return }
        if syncing {
            if queueIfBusy { followUp = true }
            return
        }
        guard !automatic || Date() >= retry.nextAttempt else { return }
        syncing = true
        defer {
            syncing = false
            if followUp {
                followUp = false
                if pending == nil { requestSync(after: 1) }
            }
        }
        let store = LibraryStore.shared
        let code = code
        let revision = configurationRevision
        let url = Self.store.appendingPathComponent(CloudSyncBox.slot(for: code))
        do {
            dav = configuredDAV
            if backend == .webdav && dav == nil {
                throw NSError(domain: "Folio", code: 61, userInfo: [NSLocalizedDescriptionKey: "Set up your WebDAV server"])
            }
            let channel = try await loadChannel(url, code: code)
            guard configurationRevision == revision, !Task.isCancelled else { return }
            giveSyncKeys(store)
            await refreshFileIDs(store)
            guard configurationRevision == revision, !Task.isCancelled else { return }
            let local = CloudSyncMerge.stamp(store.books.map { ($0.id, Self.record($0, store)) }, state: &state, now: Date())
            let peerDocs = channel.devices.filter { $0.key != state.deviceID }.map(\.value)
            trimSkips(store)
            let changes = CloudSyncMerge.incoming(local: local, peers: peerDocs, skipping: openBooks)
            var applied = 0
            for (id, change) in changes {
                apply(change, to: id, store: store)
                if change.record != nil { applied += 1 }
                if let b = store.book(id) {
                    // Record the applied state with the other device's time,
                    // so it isn't taken for a new change here.
                    let r = Self.record(b, store)
                    state.stamps[id] = .init(
                        fingerprint: r.fingerprint,
                        updatedAt: max(change.record?.updatedAt ?? .distantPast, state.stamps[id]?.updatedAt ?? .distantPast),
                        fieldClocks: change.record?.fieldClocks ?? state.stamps[id]?.fieldClocks,
                        fieldFingerprints: r.fieldFingerprints
                    )
                }
            }
            if !changes.isEmpty { store.save() }
            for (id, change) in changes {
                if let meta = change.meta { applyMeta(meta, to: id, store: store); applied += 1 }
            }
            applied += removeRemovedElsewhere(peerDocs, store: store)
            lastFetched = fetchMissing(from: peerDocs, store: store)
            reconcileFiles(peerDocs, store: store)

            // Settings: take newer copies from other devices, then stamp what this device holds.
            var values = CloudSyncMerge.stampValues(FolioSyncedValues.current(), state: &state, now: Date())
            let newerValues = CloudSyncMerge.incomingValues(local: values, peers: peerDocs)
            for (name, value) in newerValues {
                FolioSyncedValues.entries[name]?.write(value.json)
                values[name] = value
                var stamps = state.valueStamps ?? [:]
                stamps[name] = .init(fingerprint: value.json, updatedAt: value.updatedAt)
                state.valueStamps = stamps
                applied += 1
            }
            lastApplied = applied

            let mine = CloudSyncDeviceDoc(
                deviceName: Self.deviceName,
                platform: Self.platform,
                savedAt: CloudSyncMerge.wire(Date()),
                // Every book, so other devices can fetch the ones they lack.
                books: store.books.compactMap { b in
                    guard let stamp = state.stamps[b.id] else { return nil }
                    var r = Self.record(b, store)
                    r.updatedAt = stamp.updatedAt
                    r.fieldClocks = stamp.fieldClocks
                    r.file = fileIDs[b.id]
                    return r
                }.sorted { $0.updatedAt > $1.updatedAt },
                values: values.isEmpty ? nil : values,
                removed: state.tombstones?.isEmpty == false ? state.tombstones : nil,
                wants: state.wants?.isEmpty == false ? state.wants.map { $0.sorted() } : nil,
                files: state.offers?.isEmpty == false ? state.offers : nil,
                readingMergeVersion: 2
            )
            // Push when this device's entry on the server differs: after a
            // change here, or when another device's write replaced it.
            if !(channel.devices[state.deviceID].map { $0.sameContent(as: mine) } ?? false) {
                // The whole document is rewritten, so read it again just
                // before, to keep what other devices wrote in the meantime.
                var latest = try await loadChannel(url, code: code)
                guard configurationRevision == revision, !Task.isCancelled else { return }
                // A missing second read must not erase a channel just observed.
                guard !latest.devices.isEmpty || channel.devices.isEmpty else { throw ServerError(status: -1) }
                latest.devices[state.deviceID] = mine
                let cutoff = Date().addingTimeInterval(-180 * 24 * 3600)
                latest.devices = latest.devices.filter { $0.key == state.deviceID || $0.value.savedAt > cutoff }
                try await saveChannel(latest, url, code: code)
                guard configurationRevision == revision, !Task.isCancelled else { return }
                lastPushed = mine
                lastPushAt = Date()
            }
            peers = channel.devices.filter { $0.key != state.deviceID }
                .map { (name: $0.value.deviceName, platform: $0.value.platform, savedAt: $0.value.savedAt) }
                .sorted { $0.savedAt > $1.savedAt }
            saveState()
            lastSync = Date()
            lastError = nil
            retry.reset()
            if applied > 0 { FolioLog.log("Folio Sync: updated \(applied) book(s) from another device", "sync") }

            // Files come after the small document is out, so progress, details
            // and settings reach the other devices first. New offers and covers
            // go out in a quick second round.
            let offersBefore = state.offers ?? [:]
            let coversSent = await uploadPickedCovers(store: store, code: code)
            if let dav {
                await uploadLibrary(dav, peers: peerDocs, store: store)
                await syncFolder(dav, peers: peerDocs, store: store)
            } else {
                await offerWantedFiles(peerDocs, store: store, code: code)
            }
            await syncPictures(in: values.values.map(\.json), code: code)
            await takeOfferedFiles(peerDocs, store: store, code: code)
            saveState()
            // While books are on their way, check back in seconds, not half a minute.
            let theyWant = Set(peerDocs.flatMap { $0.wants ?? [] })
            let localNames = Set(store.books.flatMap(Self.keys))
            let owed = theyWant.contains { localNames.contains($0) && state.offers?[$0] == nil }
            // Waiting on a device that's around (it wrote in the last two minutes).
            let someoneAround = peerDocs.contains { $0.savedAt > Date().addingTimeInterval(-120) }
            transfersPending = owed || (state.wants?.isEmpty == false && someoneAround)
            if coversSent || (state.offers ?? [:]) != offersBefore { requestSync(after: 1) }
        } catch {
            guard configurationRevision == revision, !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return }
            let message: String
            var minimumDelay: TimeInterval = 0
            if let network = error as? URLError {
                switch network.code {
                case .notConnectedToInternet: message = String(localized: "Offline")
                case .timedOut: message = String(localized: "The sync server took too long to respond.")
                case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                     .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                     .clientCertificateRequired:
                    message = String(localized: "Couldn't establish a secure connection to the sync server.")
                    minimumDelay = 60
                default: message = String(localized: "Couldn't reach the sync server.")
                }
            } else {
                message = error.localizedDescription
                if let failure = error as? FolioWebDAV.Failure, [401, 403].contains(failure.status) {
                    minimumDelay = 180
                }
            }
            retry.recordFailure(at: Date(), minimumDelay: minimumDelay)
            lastError = message
            FolioLog.log("Folio Sync failed: \(error.localizedDescription)", "sync")
        }
    }

    private func apply(_ change: CloudSyncMerge.Incoming, to id: UUID, store: LibraryStore) {
        var collectionIDs: [String: UUID] = [:]
        if let r = change.record {
            let removedAt = store.data.collectionsRemovedAt ?? [:]
            let addedAt = store.data.collectionsAddedAt ?? [:]
            for name in r.collections {
                // A collection deleted here since stays deleted.
                if let gone = removedAt[name], (addedAt[name] ?? .distantPast) <= gone { continue }
                if let c = store.data.collections.first(where: { $0.name == name }) {
                    collectionIDs[name] = c.id
                } else {
                    let c = BookCollection(name: name)
                    store.data.collections.append(c)
                    collectionIDs[name] = c.id
                }
            }
        }
        guard let i = store.data.books.firstIndex(where: { $0.id == id }) else { return }
        if let r = change.record {
            var b = store.data.books[i]
            let position = ReadingPosition(chapter: r.chapter, fraction: r.fraction, pdfPage: r.pdfPage)
            if b.position != position || abs(b.progress - r.progress) > 0.000001 {
                b.hardcoverProgressOwnerID = nil
                b.syncedProgressPages = nil
            }
            b.progress = r.progress
            b.position = position
            if let status = ReadingStatus(rawValue: r.status), status != b.status {
                b.status = status
                b.statusChangedAt = r.fieldClocks?.status.at ?? r.updatedAt
            }
            b.finishedAt = r.finishedAt
            b.collections = Set(r.collections.compactMap { collectionIDs[$0] })
            if let opened = r.lastOpenedAt, opened > (b.lastOpenedAt ?? .distantPast) { b.lastOpenedAt = opened }
            store.data.books[i] = b
        }
        if let opened = change.lastOpenedAt, opened > (store.data.books[i].lastOpenedAt ?? .distantPast) {
            store.data.books[i].lastOpenedAt = opened
        }
    }

    // MARK: Library downloads and edited details

    /// Gives each book its lasting sync name the first time it is seen.
    private func giveSyncKeys(_ store: LibraryStore) {
        var changed = false
        // A cover picked by hand before covers synced (saved as "<id>-meta-…")
        // goes to the other devices too.
        for i in store.data.books.indices {
            let b = store.data.books[i]
            guard b.coverSourceURL == nil, b.metaEditedAt == nil, let cover = b.coverFileName, cover.contains("-meta-") else { continue }
            let file = store.coversDir.appendingPathComponent(cover)
            let when = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? b.addedAt
            store.data.books[i].coverSourceURL = Self.pendingCover
            store.data.books[i].metaEditedAt = when
            changed = true
        }
        for i in store.data.books.indices where store.data.books[i].syncKey == nil {
            let b = store.data.books[i]
            let t = BookMatch.key(author: b.author, title: b.title)
            guard !t.isEmpty else { continue }
            store.data.books[i].syncKey = "t:\(t)"
            changed = true
        }
        if changed { store.save() }
    }

    /// Books other devices have and this one doesn't come as the very same
    /// file, sent by a device that has it, so edits written into it and its
    /// cover come too. Each book is asked for once: a book removed here isn't
    /// fetched back.
    private func fetchMissing(from peers: [CloudSyncDeviceDoc], store: LibraryStore) -> Int {
        guard fetchBooks else { return 0 }
        let localKeys = Set(store.books.flatMap(Self.keys))
        var skip = state.skipKeys ?? []
        // Books another device removed aren't fetched from one that still lists them.
        let removedElsewhere = Set(peers.flatMap { ($0.removed ?? [:]).keys })
        var wants = state.wants ?? []
        var since = state.wantSince ?? [:]
        let now = Date()
        var count = 0
        for r in CloudSyncMerge.missing(localKeys: localKeys, peers: peers, skipping: skip.union(removedElsewhere)) {
            skip.formUnion(r.keys)
            guard let name = r.keys.first(where: { $0.hasPrefix("t:") }) else { continue }
            wants.insert(name)
            if since[name] == nil { since[name] = now }
            count += 1
        }
        // Wants met some other way, or for books no device has any more.
        let offered = Set(peers.flatMap(\.books).flatMap(\.keys))
        let replacing = Set((state.replacing ?? [:]).keys)
        // With no other device in the document (a bad read, a fresh server)
        // the asks stay: dropping them would lose those books for good.
        wants = wants.filter { replacing.contains($0) || (!localKeys.contains($0) && (peers.isEmpty || offered.contains($0))) }
        since = since.filter { wants.contains($0.key) }
        state.skipKeys = skip
        state.wants = wants
        state.wantSince = since
        if count > 0 { FolioLog.log("Folio Sync: asking other devices for \(count) book(s)", "sync") }
        return count + fallBackToSources(peers)
    }

    /// Skipped keys keep only books removed here and books still asked for,
    /// so books that were asked for once and then dropped (a round that saw
    /// no other device, a switch of store) are asked for again.
    private func trimSkips(_ store: LibraryStore) {
        guard state.skipsVersion != 1 else { return }
        let local = Set(store.books.flatMap(Self.keys))
        let keep = Set((state.tombstones ?? [:]).keys).union(state.wants ?? []).union(local)
        let before = state.skipKeys?.count ?? 0
        state.skipKeys = (state.skipKeys ?? []).intersection(keep)
        state.skipsVersion = 1
        let freed = before - (state.skipKeys?.count ?? 0)
        if freed > 0 { FolioLog.log("Folio Sync: will ask other devices again for books it gave up on (\(freed) keys)", "sync") }
    }

    /// EPUBs no device can send (too large, or the file is gone), or that
    /// nobody sent for hours (the other device stays closed), come from the
    /// download sources instead.
    private func fallBackToSources(_ peers: [CloudSyncDeviceDoc]) -> Int {
        let picks = CloudSyncMerge.fallbacks(wants: (state.wants ?? []).subtracting((state.replacing ?? [:]).keys), since: state.wantSince ?? [:],
                                             tried: state.sourceTried ?? [], peers: peers, now: Date())
        guard !picks.isEmpty else { return 0 }
        var tried = state.sourceTried ?? []
        var jobs = state.fetchJobs ?? [:]
        for r in picks {
            guard let name = r.keys.first(where: { $0.hasPrefix("t:") }) else { continue }
            tried.insert(name)
            let hc = r.keys.lazy.compactMap { $0.hasPrefix("hc:") ? Int($0.dropFirst(3)) : nil }.first
            let job = DownloadQueue.shared.enqueue(
                title: r.title, author: r.author, hardcoverBookID: hc,
                expectedLanguage: r.language ?? r.meta?.language
            )
            jobs[job] = name
        }
        state.sourceTried = tried
        state.fetchJobs = jobs
        FolioLog.log("Folio Sync: downloading \(picks.count) book(s) no device could send", "sync")
        return picks.count
    }

    // MARK: One copy of each file

    static func syncName(_ b: LocalBook) -> String? { keys(b).first(where: { $0.hasPrefix("t:") }) }

    /// Hashes each library file once (again only when it changes), off the main thread.
    private func refreshFileIDs(_ store: LibraryStore) async {
        let fm = FileManager.default
        var known = state.fileShas ?? [:]
        var todo: [(sig: String, file: URL)] = []
        var sigs: [UUID: (sig: String, size: Int)] = [:]
        for b in store.books {
            let file = store.fileURL(b)
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let changed = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            let sig = "\(b.id.uuidString)|\(size)|\(changed)"
            sigs[b.id] = (sig, size)
            if known[sig] == nil { todo.append((sig, file)) }
        }
        if !todo.isEmpty {
            let jobs = todo
            let hashed = (try? await Self.inParallel(jobs.count, limit: 3) { i -> String? in
                (try? Data(contentsOf: jobs[i].file, options: .mappedIfSafe)).map(CloudSyncBox.sha)
            }) ?? []
            for (job, sha) in zip(jobs, hashed) { if let sha { known[job.sig] = sha } }
        }
        let live = Set(sigs.values.map(\.sig))
        state.fileShas = known.filter { live.contains($0.key) }
        // Files edited before 1.0.150 left a backup of the original behind:
        // those count as edited by hand, as of the latest backup.
        var editedAt: [String: Date] = [:]
        let backups = store.baseDir.appendingPathComponent("EPUB Backups", isDirectory: true)
        for url in (try? fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let id = String(url.lastPathComponent.prefix(36))
            let when = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if when > (editedAt[id] ?? .distantPast) { editedAt[id] = when }
        }
        var ids: [UUID: CloudSyncFileID] = [:]
        for b in store.books {
            guard let (sig, size) = sigs[b.id], let sha = known[sig] else { continue }
            let legacyEdit = b.fileCustom == nil ? editedAt[b.id.uuidString] : nil
            let custom = b.fileCustom == true || legacyEdit != nil
            ids[b.id] = CloudSyncFileID(sha: sha, size: size, custom: custom ? true : nil,
                                        at: CloudSyncMerge.wire(b.fileSetAt ?? legacyEdit ?? b.addedAt))
        }
        fileIDs = ids
    }

    /// A book here whose file another device has a winning copy of asks for
    /// that copy, so every device ends up with the same file and cover.
    private func reconcileFiles(_ peers: [CloudSyncDeviceDoc], store: LibraryStore) {
        guard fetchBooks else { return }
        var replacing = state.replacing ?? [:]
        var wants = state.wants ?? []
        var since = state.wantSince ?? [:]
        var stillNeeded = Set<String>()
        for b in store.books where !openBooks.contains(b.id) {
            guard let name = Self.syncName(b), let mine = fileIDs[b.id],
                  let best = CloudSyncMerge.bestFile(name: name, peers: peers),
                  best.sha != mine.sha, CloudSyncMerge.fileBeats(best, mine) else { continue }
            stillNeeded.insert(name)
            if replacing[name] != best {
                replacing[name] = best
                FolioLog.log("Folio Sync: \(b.title) has a better copy on another device", "sync")
            }
            wants.insert(name)
            if since[name] == nil { since[name] = Date() }
        }
        for name in replacing.keys where !stillNeeded.contains(name) {
            replacing[name] = nil
            if store.books.contains(where: { Self.syncName($0) == name }) { wants.remove(name); since[name] = nil }
        }
        state.replacing = replacing
        state.wants = wants
        state.wantSince = since
    }

    /// This device's copy is the one to send: no other device has a better one.
    private func holdsWinningCopy(_ b: LocalBook, name: String, peers: [CloudSyncDeviceDoc]) -> Bool {
        guard let mine = fileIDs[b.id] else { return true }
        guard let best = CloudSyncMerge.bestFile(name: name, peers: peers) else { return true }
        return best.sha == mine.sha || !CloudSyncMerge.fileBeats(best, mine)
    }

    /// A book fetched for another device takes that device's sync name, so its
    /// progress and details follow even when the file's title differs.
    private func fetched(job: UUID, book: UUID) {
        guard let name = state.fetchJobs?[job] else { return }
        state.fetchJobs?[job] = nil
        state.wants?.remove(name)
        state.wantSince?[name] = nil
        let store = LibraryStore.shared
        if let b = store.book(book), !Self.keys(b).contains(name) {
            store.update(book) { $0.syncKey = name }
        }
        saveState()
        requestSync(after: 1)
    }

    /// No source had it: the download stays in Downloads to retry by hand,
    /// and the want stays, in case a device can send the file later.
    private func fetchFailed(job: UUID) {
        guard state.fetchJobs?[job] != nil else { return }
        state.fetchJobs?[job] = nil
        saveState()
    }

    /// A book removed here is removed on the other devices too, unless one
    /// of them reads it later. Keys another copy here still has don't count.
    private func removedHere(_ book: LocalBook) {
        let keys = Self.keys(book)
        var skip = state.skipKeys ?? []
        skip.formUnion(keys)
        state.skipKeys = skip
        let others = Set(LibraryStore.shared.books.filter { $0.id != book.id }.flatMap(Self.keys))
        var tombstones = state.tombstones ?? [:]
        let now = CloudSyncMerge.wire(Date())
        for key in keys where !others.contains(key) { tombstones[key] = now }
        state.tombstones = tombstones
        saveState()
        localChanged()
    }

    private func removeRemovedElsewhere(_ peers: [CloudSyncDeviceDoc], store: LibraryStore) -> Int {
        // A book here again forgets this device's own removal of it; old removals expire.
        let localKeys = Set(store.books.flatMap(Self.keys))
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        state.tombstones = state.tombstones?.filter { !localKeys.contains($0.key) && $0.value > cutoff }
        let books = store.books.filter { !openBooks.contains($0.id) }.map {
            CloudSyncMerge.LocalBookDates(id: $0.id, keys: Self.keys($0), addedAt: $0.addedAt, lastOpenedAt: $0.lastOpenedAt)
        }
        let gone = CloudSyncMerge.removals(local: books, peers: peers)
        var skip = state.skipKeys ?? []
        for id in gone {
            guard let b = store.book(id) else { continue }
            skip.formUnion(Self.keys(b))
            store.remove(id, temporary: true)
            FolioLog.log("Folio Sync: removed \(b.title), removed on another device", "sync")
        }
        state.skipKeys = skip
        return gone.count
    }

    // MARK: Files between devices

    /// Files larger than this stay on their device: the other device gets
    /// the book from the download sources instead.
    static let largestSharedFile = 40 * 1024 * 1024
    /// How much one round sends, so each sync stays short; the rest follows next round.
    static let sendPerRound = 24 * 1024 * 1024

    /// Puts the file of each book another device asked for in the store, and
    /// clears files nobody waits for any more. A file that can't be sent is
    /// offered with no chunks, so the other device downloads it instead.
    private func offerWantedFiles(_ peers: [CloudSyncDeviceDoc], store: LibraryStore, code: String) async {
        let wanted = Set(peers.flatMap { $0.wants ?? [] })
        var offers = state.offers ?? [:]
        for (name, offer) in offers where !wanted.contains(name) {
            let slots = (0..<offer.chunks).map { CloudSyncBox.fileSlot(code: code, name: name, index: $0) }
            _ = try? await Self.inParallel(slots.count) { i in try await Self.putText("", slot: slots[i]) }
            offers[name] = nil
        }
        var sent = 0
        for name in wanted.sorted() where sent < Self.sendPerRound {
            guard let book = store.books.first(where: { Self.keys($0).contains(name) }),
                  holdsWinningCopy(book, name: name, peers: peers) else { continue }
            if let offer = offers[name], offer.chunks == 0 || offer.sha == fileIDs[book.id]?.sha { continue }
            let file = store.fileURL(book)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  let data = try? Data(contentsOf: file), data.count <= Self.largestSharedFile,
                  let chunks = try? CloudSyncBox.chunks(of: data, code: code) else {
                offers[name] = CloudSyncFile(chunks: 0, size: 0, sha: "", fileName: file.lastPathComponent,
                                             offeredAt: CloudSyncMerge.wire(Date()))
                continue
            }
            do {
                let slots = (0..<chunks.count).map { CloudSyncBox.fileSlot(code: code, name: name, index: $0) }
                _ = try await Self.inParallel(chunks.count) { i in try await Self.putText(chunks[i], slot: slots[i]) }
                offers[name] = CloudSyncFile(chunks: chunks.count, size: data.count, sha: CloudSyncBox.sha(data),
                                             fileName: file.lastPathComponent, offeredAt: CloudSyncMerge.wire(Date()))
                sent += data.count
                FolioLog.log("Folio Sync: sent \(book.title) for another device", "sync")
            } catch {
                FolioLog.log("Folio Sync: couldn't send \(book.title): \(error.localizedDescription)", "sync")
                break
            }
        }
        state.offers = offers
    }

    /// Imports files other devices put in the store for this one.
    private func takeOfferedFiles(_ peers: [CloudSyncDeviceDoc], store: LibraryStore, code: String) async {
        guard var wants = state.wants, !wants.isEmpty else { return }
        for name in wants.sorted() {
            let target = state.replacing?[name] ?? CloudSyncMerge.bestFile(name: name, peers: peers)
            let offers = peers.compactMap { $0.files?[name] }.filter { $0.chunks > 0 }
            guard let offer = offers.first(where: { $0.sha == target?.sha }) ?? (state.replacing?[name] == nil ? offers.first : nil)
            else { continue }
            let existing = store.books.first(where: { Self.syncName($0) == name })
            // Already here, and not waiting for a better copy: nothing to take.
            if state.replacing?[name] == nil, store.books.contains(where: { Self.keys($0).contains(name) }) {
                wants.remove(name)
                continue
            }
            do {
                let data: Data
                if let path = offer.path {
                    guard let dav, let bytes = try await dav.get(path) else { continue }
                    data = bytes
                } else {
                    guard dav == nil else { continue }
                    let slots = (0..<offer.chunks).map { CloudSyncBox.fileSlot(code: code, name: name, index: $0) }
                    let chunks = try await Self.inParallel(slots.count) { i in try await Self.getText(slot: slots[i]) }
                    data = try CloudSyncBox.join(chunks, code: code)
                }
                guard CloudSyncBox.sha(data) == offer.sha else { continue }
                if let existing, let target = state.replacing?[name] {
                    guard !openBooks.contains(existing.id) else { continue }
                    try await store.replaceFile(existing.id, with: data, setAt: target.at, custom: target.custom == true)
                    wants.remove(name)
                    state.wantSince?[name] = nil
                    state.replacing?[name] = nil
                    FolioLog.log("Folio Sync: \(existing.title) now has the same file as your other devices", "sync")
                    continue
                }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appendingPathComponent(offer.fileName)
                try data.write(to: file)
                let id = try await store.importBook(file)
                store.update(id) { b in
                    if !Self.keys(b).contains(name) { b.syncKey = name }
                    // The same copy as the device that sent it, made when it was.
                    if offer.sha == target?.sha, let target {
                        b.fileSetAt = target.at
                        b.fileCustom = target.custom == true ? true : nil
                    }
                }
                wants.remove(name)
                state.wantSince?[name] = nil
                var skip = state.skipKeys ?? []
                skip.insert(name)
                state.skipKeys = skip
                FolioLog.log("Folio Sync: got \(offer.fileName) from another device", "sync")
            } catch {
                FolioLog.log("Folio Sync: couldn't get \(offer.fileName): \(error.localizedDescription)", "sync")
            }
        }
        state.wants = wants
        saveState()
    }

    /// A cover picked from Files goes in its own slot as a small JPEG, so the
    /// edited details can point other devices at it.
    @discardableResult
    private func uploadPickedCovers(store: LibraryStore, code: String) async -> Bool {
        var sent = false
        for b in store.books where b.coverSourceURL == Self.pendingCover {
            guard let cover = store.coverURL(b), let jpeg = FolioCoverThumbnail.jpeg(cover) else { continue }
            let id = UUID().uuidString
            do {
                try await putPicture(jpeg, id: id, code: code)
                store.update(b.id) {
                    $0.coverSourceURL = Self.coverScheme + id
                    $0.metaEditedAt = Date()
                }
                sent = true
            } catch {
                FolioLog.log("Folio Sync: couldn't send a cover: \(error.localizedDescription)", "sync")
            }
        }
        return sent
    }

    // MARK: Where things are stored

    /// Runs `work` for 0..<count, a few at a time, keeping the results in order.
    nonisolated static func inParallel<T: Sendable>(_ count: Int, limit: Int = 6,
                                                    _ work: @escaping @Sendable (Int) async throws -> T) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, T).self) { group in
            var results = [T?](repeating: nil, count: count)
            var next = 0
            while next < min(limit, count) {
                let i = next
                next += 1
                group.addTask { (i, try await work(i)) }
            }
            while let (i, result) = try await group.next() {
                results[i] = result
                if next < count {
                    let j = next
                    next += 1
                    group.addTask { (j, try await work(j)) }
                }
            }
            return results.compactMap { $0 }
        }
    }

    private func loadChannel(_ url: URL, code: String) async throws -> CloudSyncChannel {
        if let dav { return try await dav.loadChannel() }
        return try await Self.fetch(url, code: code)
    }

    private func saveChannel(_ channel: CloudSyncChannel, _ url: URL, code: String) async throws {
        if let dav { return try await dav.saveChannel(channel) }
        try await Self.put(channel, to: url, code: code)
    }

    /// A small image (a cover) by id: sealed in Folio's store, or a JPEG in
    /// the WebDAV folder's Covers.
    private func putPicture(_ jpeg: Data, id: String, code: String) async throws {
        if let dav { return try await dav.put("Covers/\(Self.davName(id)).jpg", jpeg, type: "image/jpeg") }
        try await Self.putText(try CloudSyncBox.sealData(jpeg, code: code), slot: CloudSyncBox.coverSlot(code: code, id: id))
    }

    nonisolated private static func getPicture(id: String, code: String, dav: FolioWebDAV?) async -> Data? {
        if let dav { return try? await dav.get("Covers/\(davName(id)).jpg") }
        guard let text = try? await getText(slot: CloudSyncBox.coverSlot(code: code, id: id)) else { return nil }
        return try? CloudSyncBox.openData(text, code: code)
    }

    nonisolated private static func davName(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "_" })
    }

    /// WebDAV: every book's own file goes to the server (a changed file goes
    /// again), so any device can take it at any time; files of books gone
    /// from every device leave it.
    private func uploadLibrary(_ dav: FolioWebDAV, peers: [CloudSyncDeviceDoc], store: LibraryStore) async {
        var offers = state.offers ?? [:]
        var uploads = state.davUploads ?? [:]
        var budget = 200 * 1024 * 1024
        var here = Set<String>()
        let fm = FileManager.default
        struct Job: Sendable { let name: String; let title: String; let file: URL; let signature: String; let path: String }
        var jobs: [Job] = []
        for b in store.books {
            guard let name = Self.keys(b).first(where: { $0.hasPrefix("t:") }) else { continue }
            // Only the copy every device keeps goes up.
            guard holdsWinningCopy(b, name: name, peers: peers) else { continue }
            here.insert(name)
            let file = store.fileURL(b)
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let changed = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            let signature = "\(file.lastPathComponent)|\(size)|\(changed)"
            if uploads[name] == signature, offers[name] != nil { continue }
            // Another device already put the same file there.
            let sha = fileIDs[b.id]?.sha
            if let sha, let theirs = peers.lazy.compactMap({ $0.files?[name] }).first(where: { $0.path != nil && $0.sha == sha }) {
                offers[name] = theirs
                uploads[name] = signature
                continue
            }
            guard budget > 0 else { continue }
            budget -= size
            jobs.append(Job(name: name, title: b.title, file: file, signature: signature,
                            path: FolioWebDAV.bookPath(name: name, fileName: "\(sha?.prefix(8) ?? "x") \(file.lastPathComponent)")))
        }
        // A few at a time: a whole library goes up in a minute or two.
        let sent = (try? await Self.inParallel(jobs.count, limit: 4) { [jobs] i -> CloudSyncFile? in
            let job = jobs[i]
            guard let data = try? Data(contentsOf: job.file) else { return nil }
            do {
                try await dav.put(job.path, data)
                return CloudSyncFile(chunks: 1, size: data.count, sha: CloudSyncBox.sha(data),
                                     fileName: job.file.lastPathComponent, offeredAt: CloudSyncMerge.wire(Date()), path: job.path)
            } catch {
                FolioLog.log("Folio Sync: couldn't put \(job.title) on the WebDAV server: \(error.localizedDescription)", "sync")
                return nil
            }
        }) ?? []
        var count = 0
        for (job, offer) in zip(jobs, sent) {
            guard let offer else { continue }
            if let old = offers[job.name]?.path, old != job.path { try? await dav.delete(old) }
            offers[job.name] = offer
            uploads[job.name] = job.signature
            count += 1
        }
        if count > 0 { FolioLog.log("Folio Sync: put \(count) book(s) on the WebDAV server", "sync") }
        // Books removed here: their file goes unless another device still offers it.
        let stillOffered = Set(peers.flatMap { ($0.files ?? [:]).values.compactMap(\.path) })
        for (name, offer) in offers where !here.contains(name) {
            if let path = offer.path, !stillOffered.contains(path) { try? await dav.delete(path) }
            offers[name] = nil
            uploads[name] = nil
        }
        state.offers = offers
        state.davUploads = uploads
    }

    /// WebDAV, the other way: book files dropped into the Folio folder (or
    /// its Books) by hand join the library and then sync like any other, and
    /// a book file of this device's that went missing on the server goes up again.
    private func syncFolder(_ dav: FolioWebDAV, peers: [CloudSyncDeviceDoc], store: LibraryStore) async {
        var listed: [FolioWebDAV.Entry] = []
        var booksListed = false
        do {
            if let books = try await dav.list("Books") { listed += books; booksListed = true }
            if let top = try await dav.list("") { listed += top }
        } catch {
            FolioLog.log("Folio Sync: couldn't list the WebDAV folder: \(error.localizedDescription)", "sync")
            return
        }
        var offers = state.offers ?? [:]
        var uploads = state.davUploads ?? [:]
        let present = Set(listed.map(\.path))

        // This device's files gone from the server (deleted there by hand) go up again.
        if booksListed {
            let settled = Date().addingTimeInterval(-300)
            for (name, offer) in offers {
                guard let path = offer.path, !present.contains(path), offer.offeredAt < settled else { continue }
                offers[name] = nil
                uploads[name] = nil
                FolioLog.log("Folio Sync: \(offer.fileName) was gone from the WebDAV server, putting it back", "sync")
            }
        }

        // Files no device put there.
        let known = Set(peers.flatMap { ($0.files ?? [:]).values.compactMap(\.path) })
            .union(offers.values.compactMap(\.path))
        var seen = (state.davSeen ?? [:]).filter { present.contains($0.key) }
        var taken = 0
        for entry in listed.sorted(by: { $0.path < $1.path }) where taken < 6 {
            let fileName = (entry.path as NSString).lastPathComponent
            guard !known.contains(entry.path), seen[entry.path] != entry.size, entry.size > 0,
                  entry.size <= 200 * 1024 * 1024, !fileName.hasPrefix("."),
                  BookFormat.from(url: URL(fileURLWithPath: fileName)) != nil else { continue }
            taken += 1
            do {
                guard let data = try await dav.get(entry.path) else { continue }
                seen[entry.path] = entry.size
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appendingPathComponent(fileName)
                try data.write(to: file)
                let before = Set(store.books.flatMap(Self.keys))
                let id = try await store.importBook(file)
                guard let book = store.book(id) else { continue }
                let key = BookMatch.key(author: book.author, title: book.title)
                if !key.isEmpty, before.contains("t:\(key)") {
                    // Already in the library: the file stays on the server, untouched.
                    store.remove(id, temporary: true)
                    continue
                }
                giveSyncKeys(store)
                // The file on the server becomes this book's copy there, so
                // it isn't uploaded twice, and removing the book removes it.
                let localFile = store.fileURL(book)
                if let name = store.book(id).flatMap(Self.syncName),
                   let stored = try? Data(contentsOf: localFile, options: .mappedIfSafe),
                   CloudSyncBox.sha(stored) == CloudSyncBox.sha(data),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: localFile.path) {
                    let changed = Int((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
                    offers[name] = CloudSyncFile(chunks: 1, size: data.count, sha: CloudSyncBox.sha(data), fileName: localFile.lastPathComponent,
                                                 offeredAt: CloudSyncMerge.wire(Date()), path: entry.path)
                    uploads[name] = "\(localFile.lastPathComponent)|\(stored.count)|\(changed)"
                }
                FolioLog.log("Folio Sync: added \(book.title) from the WebDAV folder", "sync")
            } catch {
                FolioLog.log("Folio Sync: couldn't add \(fileName) from the WebDAV folder: \(error.localizedDescription)", "sync")
            }
        }
        state.davSeen = seen.isEmpty ? nil : seen
        state.offers = offers
        state.davUploads = uploads
        if taken > 0 { await refreshFileIDs(store) }
    }

    // MARK: Pictures picked from Files

    /// Covers picked from Files for books you don't own live here, named by a
    /// fresh UUID, and travel in synced settings as `folio-picture:<name>`.
    nonisolated static var pickedCoversDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("folio-picked-covers", isDirectory: true)
    }
    nonisolated static let pictureScheme = "folio-picture:"

    /// The address a picked picture goes out under: the same on every device.
    nonisolated static func sharedPictureURL(_ url: URL) -> URL {
        guard url.isFileURL, url.deletingLastPathComponent().standardizedFileURL.path == pickedCoversDir.standardizedFileURL.path
        else { return url }
        return URL(string: pictureScheme + url.lastPathComponent) ?? url
    }

    /// The picture's file on this device, for an address from another device.
    nonisolated static func localPictureURL(_ url: URL) -> URL {
        let text = url.absoluteString
        guard text.hasPrefix(pictureScheme) else { return url }
        let name = String(text.dropFirst(pictureScheme.count))
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else { return url }
        return pickedCoversDir.appendingPathComponent(name)
    }

    nonisolated static func pictureNames(in json: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "folio-picture:([A-Za-z0-9_-][A-Za-z0-9._-]*)") else { return [] }
        let range = NSRange(json.startIndex..., in: json)
        return regex.matches(in: json, range: range).compactMap { m in
            Range(m.range(at: 1), in: json).map { String(json[$0]) }
        }
    }

    /// Sends this device's picked pictures that synced settings point at, and
    /// fetches the ones other devices picked.
    private func syncPictures(in jsons: [String], code: String) async {
        let names = Set(jsons.flatMap(Self.pictureNames))
        guard !names.isEmpty || state.sentPictures?.isEmpty == false else { return }
        let fm = FileManager.default
        let dir = Self.pickedCoversDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var sent = state.sentPictures ?? []
        var fetched = 0
        for name in names.sorted() {
            let file = dir.appendingPathComponent(name)
            let id = Self.pictureScheme + name
            if fm.fileExists(atPath: file.path) {
                guard !sent.contains(name), let jpeg = FolioCoverThumbnail.jpeg(file, maxPixels: 1200, quality: 0.8) else { continue }
                do {
                    try await putPicture(jpeg, id: id, code: code)
                    sent.insert(name)
                } catch {
                    FolioLog.log("Folio Sync: couldn't send a picked cover: \(error.localizedDescription)", "sync")
                }
            } else if fetched < 6 {
                fetched += 1
                guard let image = await Self.getPicture(id: id, code: code, dav: dav), !image.isEmpty,
                      (try? image.write(to: file, options: .atomic)) != nil else { continue }
                sent.insert(name)
            }
        }
        state.sentPictures = sent.intersection(names)
    }

    static let coverScheme = "folio-cover:"
    static let pendingCover = "folio-cover:pending"


    /// Takes details edited on another device: the fields, the Hardcover
    /// link, the cover and, when they were written into the EPUB there, the
    /// same edits written into the file here.
    private func applyMeta(_ m: CloudSyncMeta, to id: UUID, store: LibraryStore) {
        guard let before = store.book(id) else { return }
        store.update(id) { b in
            if !m.title.isEmpty { b.title = m.title }
            if !m.author.isEmpty { b.author = m.author }
            b.summary = m.summary
            b.publisher = m.publisher
            b.language = m.language
            b.isbn = m.isbn
            b.series = m.series
            b.seriesIndex = m.seriesIndex
            b.publishedYear = m.year
            if let pages = m.pages, pages > 0 { b.hardcoverPages = pages }
            b.genres = m.genres
            b.coverSourceURL = m.cover
            b.metaEditedAt = m.editedAt
            b.metaInFile = m.inFile
            if m.unlinked == true {
                b.hardcoverBookID = nil
                b.hardcoverEditionID = nil
                b.hardcoverSlug = nil
                b.hardcoverPages = m.pages
                b.hardcoverManuallyUnlinked = true
                b.hardcoverAutoLinkChecked = true
            } else if let hc = m.hardcoverBookID {
                if hc != b.hardcoverBookID { b.hardcoverSlug = nil }
                b.hardcoverBookID = hc
                b.hardcoverEditionID = m.hardcoverEditionID ?? (hc == before.hardcoverBookID ? b.hardcoverEditionID : nil)
                b.hardcoverManuallyUnlinked = nil
                b.hardcoverAutoLinkChecked = true
            }
        }
        let cover = m.cover.flatMap { $0 != before.coverSourceURL && $0 != Self.pendingCover ? $0 : nil }
        // Details written into the file arrive as the file itself (see reconcileFiles).
        guard cover != nil else { return }
        let code = code
        let dav = dav
        Task {
            var png: Data?
            if let cover {
                if cover.hasPrefix(Self.coverScheme) {
                    let id = String(cover.dropFirst(Self.coverScheme.count))
                    if let jpeg = await Self.getPicture(id: id, code: code, dav: dav) {
                        png = await Self.png(fromImage: jpeg)
                    }
                } else if let url = URL(string: cover) {
                    png = try? await LibraryStore.downloadCoverPNG(url)
                }
            }
            guard let current = store.book(id), current.metaEditedAt == m.editedAt else { return }
            // The cover is inside the winning file, which replaces this one.
            if m.inFile == true && current.format == .epub && cover?.hasPrefix("https") == true { return }
            guard let png, !png.isEmpty else { return }
            let name = "\(id.uuidString)-meta-\(UUID().uuidString).png"
            guard (try? png.write(to: store.coversDir.appendingPathComponent(name), options: .atomic)) != nil else { return }
            store.update(id) { $0.coverFileName = name }
        }
    }

    /// Any image as the PNG the EPUB writer takes.
    nonisolated private static func png(fromImage data: Data) async -> Data? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("folio-cover-\(UUID().uuidString)")
        guard (try? data.write(to: file)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return try? await LibraryStore.downloadCoverPNG(file)
    }

    // MARK: Books ↔ records

    static func keys(_ b: LocalBook) -> [String] {
        var keys: [String] = []
        if let id = b.hardcoverBookID { keys.append("hc:\(id)") }
        if let isbn = b.isbn?.filter({ $0.isNumber || $0 == "X" }), !isbn.isEmpty { keys.append("isbn:\(isbn)") }
        if let s = b.syncKey { keys.append(s) }
        let t = BookMatch.key(author: b.author, title: b.title)
        if !t.isEmpty, !keys.contains("t:\(t)") { keys.append("t:\(t)") }
        return keys
    }

    static func record(_ b: LocalBook, _ store: LibraryStore) -> CloudSyncRecord {
        let names = store.data.collections.filter { b.collections.contains($0.id) }.map(\.name).sorted()
        return CloudSyncRecord(
            keys: keys(b), title: b.title, author: b.author,
            progress: b.progress, chapter: b.position.chapter, fraction: b.position.fraction, pdfPage: b.position.pdfPage,
            status: b.status.rawValue,
            finishedAt: b.finishedAt.map(CloudSyncMerge.wire),
            lastOpenedAt: b.lastOpenedAt.map(CloudSyncMerge.wire),
            collections: names, updatedAt: .distantPast,
            format: b.format.rawValue,
            language: b.language,
            meta: b.metaEditedAt.map { edited in
                CloudSyncMeta(
                    title: b.title, author: b.author, summary: b.summary, publisher: b.publisher,
                    language: b.language, isbn: b.isbn, series: b.series, seriesIndex: b.seriesIndex,
                    year: b.publishedYear, pages: b.hardcoverPages, genres: b.genres,
                    cover: b.coverSourceURL, editedAt: CloudSyncMerge.wire(edited),
                    hardcoverBookID: b.hardcoverBookID, hardcoverEditionID: b.hardcoverEditionID,
                    unlinked: b.hardcoverManuallyUnlinked == true ? true : nil,
                    inFile: b.metaInFile == true ? true : nil
                )
            }
        )
    }

    private func saveState() {
        if let raw = try? JSONEncoder.folioSync.encode(state) { try? raw.write(to: stateURL, options: .atomic) }
    }

    // MARK: HTTP

    struct ServerError: LocalizedError {
        let status: Int
        var errorDescription: String? {
            switch status {
            case 413: String(localized: "Library too large to sync")
            case -1: String(localized: "The sync server returned unreadable data. Your library was not overwritten.")
            default: "Sync unavailable (\(status))"
            }
        }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    nonisolated static func fetch(_ url: URL, code: String) async throws -> CloudSyncChannel {
        let (data, response) = try await session.data(for: CloudSyncBox.readRequest(url))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return CloudSyncChannel() }
        guard status == 200 else { throw ServerError(status: status) }
        // An unreadable reply is not an empty library. Never overwrite it.
        guard let channel = try? CloudSyncBox.open(String(decoding: data, as: UTF8.self), code: code) else {
            throw ServerError(status: -1)
        }
        return channel
    }

    nonisolated static func putText(_ text: String, slot: String) async throws {
        var request = URLRequest(url: store.appendingPathComponent(slot))
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(text.utf8)
        let (_, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw ServerError(status: status) }
    }

    nonisolated static func getText(slot: String) async throws -> String {
        let (data, response) = try await session.data(for: CloudSyncBox.readRequest(store.appendingPathComponent(slot)))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ServerError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func put(_ channel: CloudSyncChannel, to url: URL, code: String) async throws {
        let (_, response) = try await session.data(for: CloudSyncBox.writeRequest(channel, to: url, code: code))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw ServerError(status: status) }
    }

    static var platform: String {
        #if os(macOS)
        "mac"
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? "mac" : (deviceModel.hasPrefix("iPad") ? "ipad" : "iphone")
        #endif
    }

    static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        deviceModel
        #endif
    }

    #if os(iOS)
    static var deviceModel: String { UIDevice.current.model }
    #endif
}
