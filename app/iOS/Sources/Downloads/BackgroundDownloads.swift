import BackgroundTasks
import Observation
import UIKit

/// Keeps the download queue running after Folio leaves the screen (iOS 26's
/// continued processing). While books are searching or downloading, Folio
/// asks for a continued task; the system shows its progress in a Live
/// Activity, where it can also be stopped. When the system can't give one
/// (or stops it), Folio falls back to the usual ~30 seconds of background time,
/// and anything unfinished resumes on the next launch as before.
@MainActor
final class FolioBackgroundDownloads {
    static let shared = FolioBackgroundDownloads()

    private var task: BGContinuedProcessingTask?
    private var requested = false
    private var registered = false
    /// The books this run of continued processing covers, for its progress.
    private var batch: Set<UUID> = []
    private var fallback: UIBackgroundTaskIdentifier = .invalid

    private var identifier: String {
        (Bundle.main.bundleIdentifier ?? "app.folio.reader.ios") + ".downloads.queue"
    }

    /// Starts following the queue; call once at launch.
    func start() {
        register()
        observe()
    }

    private func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                FolioBackgroundDownloads.shared.began(task)
            }
        }
        if !registered { FolioLog.log("Continued processing isn't available to this build; downloads use plain background time", "downloads") }
    }

    private func observe() {
        withObservationTracking {
            _ = DownloadQueue.shared.jobs
        } onChange: {
            Task { @MainActor in
                FolioBackgroundDownloads.shared.refresh()
                FolioBackgroundDownloads.shared.observe()
            }
        }
        refresh()
    }

    /// Books Folio is working on now: not ones waiting on a choice from you
    /// or on a connection.
    private var working: [DownloadJob] {
        DownloadQueue.shared.jobs.filter { job in
            switch job.stage {
            case .searching, .downloading, .importing: true
            case .queued: !job.statusText.hasPrefix("Waiting for a connection")
            default: false
            }
        }
    }

    private func refresh() {
        let working = working
        if working.isEmpty {
            finish()
            return
        }
        batch.formUnion(working.map(\.id))
        if task == nil && !requested && registered {
            requested = true
            let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title(working), subtitle: subtitle())
            // Only when it can start now: a queued request would begin after the books were done.
            request.strategy = .fail
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                requested = false
                FolioLog.log("Couldn't start continued downloading: \(error.localizedDescription)", "downloads")
            }
        }
        report()
    }

    private func began(_ task: BGContinuedProcessingTask) {
        self.task = task
        requested = false
        task.expirationHandler = {
            Task { @MainActor in
                FolioLog.log("iOS stopped continued downloading; unfinished books resume later", "downloads")
                FolioBackgroundDownloads.shared.task = nil
                FolioBackgroundDownloads.shared.holdBriefly()
            }
        }
        FolioLog.log("Continued downloading started", "downloads")
        report()
        if working.isEmpty { finish() }
    }

    private func report() {
        let jobs = DownloadQueue.shared.jobs.filter { batch.contains($0.id) }
        let done = jobs.filter { !$0.stage.isActive }.count
        guard let task else {
            if !jobs.isEmpty && UIApplication.shared.applicationState == .background { holdBriefly() }
            return
        }
        task.progress.totalUnitCount = Int64(max(1, jobs.count))
        task.progress.completedUnitCount = Int64(done)
        task.updateTitle(title(working), subtitle: subtitle())
    }

    private func title(_ working: [DownloadJob]) -> String {
        working.count == 1 ? "Downloading \(working[0].displayTitle())" : "Downloading \(working.count) books"
    }

    private func subtitle() -> String {
        let jobs = DownloadQueue.shared.jobs.filter { batch.contains($0.id) }
        let done = jobs.filter { $0.stage == .completed }.count
        return jobs.count > 1 ? "\(done) of \(jobs.count) ready" : (working.first?.statusText ?? "")
    }

    private func finish() {
        if let task {
            let jobs = DownloadQueue.shared.jobs.filter { batch.contains($0.id) }
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: !jobs.contains { $0.stage == .failed })
            self.task = nil
        }
        batch = []
        endBriefHold()
    }

    /// Without a continued task: the usual short background time.
    private func holdBriefly() {
        guard fallback == .invalid else { return }
        fallback = UIApplication.shared.beginBackgroundTask(withName: "Folio downloads") {
            MainActor.assumeIsolated { FolioBackgroundDownloads.shared.endBriefHold() }
        }
    }

    private func endBriefHold() {
        guard fallback != .invalid else { return }
        UIApplication.shared.endBackgroundTask(fallback)
        fallback = .invalid
    }
}
