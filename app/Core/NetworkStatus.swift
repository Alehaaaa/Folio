import Foundation
import Network
import Observation

extension Notification.Name {
    /// Posted on the main thread when the device gets a connection back.
    static let folioBackOnline = Notification.Name("folio.backOnline")
}

/// Whether the device has a usable connection, from the system's path monitor.
/// Sync rounds and queued downloads wait while it's offline instead of failing,
/// and pick up again as soon as a connection returns.
@Observable
@MainActor
final class FolioNetworkStatus {
    static let shared = FolioNetworkStatus()

    private(set) var isOnline = true
    /// Cellular data or Low Data Mode.
    private(set) var isConstrained = false

    @ObservationIgnored private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            let constrained = path.isExpensive || path.isConstrained
            Task { @MainActor in FolioNetworkStatus.shared.update(online: online, constrained: constrained) }
        }
        monitor.start(queue: DispatchQueue(label: "folio.network-status", qos: .utility))
    }

    /// Starts watching and connects the download queue and sync to it; call once at launch.
    static func install() {
        let status = shared
        DownloadQueue.isOffline = { !status.isOnline }
        NotificationCenter.default.addObserver(forName: .folioBackOnline, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                DownloadQueue.shared.resume()
                FolioCloudSync.shared.requestSync(after: 1)
                FolioKoboSync.shared.requestSync(after: 2)
            }
        }
    }

    private func update(online: Bool, constrained: Bool) {
        let cameBack = online && !isOnline
        if isOnline != online { FolioLog.log(online ? "Back online" : "Offline", "network") }
        isOnline = online
        isConstrained = constrained
        if cameBack { NotificationCenter.default.post(name: .folioBackOnline, object: nil) }
    }
}
