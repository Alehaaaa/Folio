// Ported from checks/test-kobo-sync.swift; run with `swift test` in app/.
import Foundation
import Testing
@testable import Folio

@Suite("Kobo sync rules") struct KoboSyncTests {
    @Test func progressAndConfig() {
        func check(_ ok: Bool, _ what: String) { #expect(ok, Comment(rawValue: what)) }
        let a = KoboSyncPlan.serverID(syncKey: "t:sanderson|mistborn")
        check(a == KoboSyncPlan.serverID(syncKey: "t:sanderson|mistborn") && a.count == 36 && a != KoboSyncPlan.serverID(syncKey: "t:other"),
              "every device gives a book the same Worker id")

        let t0 = "2026-12-01T10:00:00.000Z", t1 = "2026-12-01T11:00:00.000Z"
        let seen = KoboMemo(onServer: true, known: 20, knownStatus: "Reading", stateModified: t0)
        let koboAhead = KoboServerState(percent: 45, status: "Reading", modified: t1, by: "kobo")
        check(KoboSyncPlan.progress(localPercent: 20, localStatus: "Reading", localChangedAt: nil, server: koboAhead, memo: seen) == .take(koboAhead),
              "reading on the Kobo moves Folio")
        check(KoboSyncPlan.progress(localPercent: 60, localStatus: "Reading", localChangedAt: nil,
                                    server: KoboServerState(percent: 20, status: "Reading", modified: t0, by: "folio"), memo: seen) == .send,
              "reading in Folio moves the Kobo")
        check(KoboSyncPlan.progress(localPercent: 20, localStatus: "Reading", localChangedAt: nil,
                                    server: KoboServerState(percent: 20, status: "Reading", modified: t0), memo: seen) == .none,
              "nothing changed, nothing moves")
        let later = KoboSyncPlan.isoDate(t1)!.addingTimeInterval(60)
        check(KoboSyncPlan.progress(localPercent: 70, localStatus: "Reading", localChangedAt: later, server: koboAhead, memo: seen) == .send,
              "both moved: Folio read later, so Folio wins")
        check(KoboSyncPlan.progress(localPercent: 70, localStatus: "Reading", localChangedAt: KoboSyncPlan.isoDate(t0), server: koboAhead, memo: seen) == .take(koboAhead),
              "both moved: the Kobo read later, so the Kobo wins")
        check(KoboSyncPlan.progress(localPercent: 0, localStatus: "ReadyToRead", localChangedAt: nil, server: nil, memo: KoboMemo(onServer: true)) == .none,
              "an unread book sends nothing")
        check(KoboSyncPlan.progress(localPercent: 45, localStatus: "Reading", localChangedAt: nil, server: koboAhead, memo: seen) == .seen,
              "the same progress on both sides is only noted")

        let sizes: [Double] = [100, 300, 600]
        let paths = ["OEBPS/a.xhtml", "OEBPS/b.xhtml", "OEBPS/c.xhtml"]
        var p = KoboSyncPlan.position(percent: 25, chapterSizes: sizes, chapterPaths: paths, source: nil)
        check(p.chapter == 1 && abs(p.fraction - 0.5) < 0.001, "25% lands halfway through the second chapter")
        p = KoboSyncPlan.position(percent: 25, chapterSizes: sizes, chapterPaths: paths, source: "OEBPS/c.xhtml#kobo.1.1")
        check(p.chapter == 2 && p.fraction == 0, "a chapter the Kobo names wins over the percentage")
        p = KoboSyncPlan.position(percent: 100, chapterSizes: sizes, chapterPaths: paths, source: nil)
        check(p.chapter == 2 && p.fraction == 1, "100% is the end of the book")
        check(KoboSyncPlan.koboStatus("finished", progress: 1) == "Finished" && KoboSyncPlan.koboStatus("none", progress: 0) == "ReadyToRead",
              "statuses map to the Kobo's names")
        let loc = try! JSONEncoder().encode(KoboLocation(value: "kobo.1.1", type: "KoboSpan", source: "a.xhtml"))
        check(String(decoding: loc, as: UTF8.self).contains("\"Source\":\"a.xhtml\""), "locations use the Kobo's field names")

        // The Kobo's settings file: only api_endpoint changes.
        let conf = "[ApplicationPreferences]\nlang=en\n\n[OneStoreServices]\napi_endpoint=https://storeapi.kobo.com\nimage_host=//cdn.kobo.com/book-images/\n\n[PowerOptions]\nAutoOffMinutes=60\n"
        let mine = "https://folio-kobo.example.workers.dev/kobo/abc"
        let connected = KoboConf.patched(conf, endpoint: mine)
        check(connected.contains("api_endpoint=\(mine)\nimage_host=") && connected.contains("AutoOffMinutes=60") && connected.contains("lang=en"),
              "connecting changes only api_endpoint")
        check(KoboConf.endpoint(in: connected) == mine && KoboConf.endpoint(in: conf) == nil, "it reads where the Kobo syncs")
        check(KoboConf.patched(connected, endpoint: nil) == conf, "disconnecting gives back the file as it was")
        let bare = KoboConf.patched("[ApplicationPreferences]\nlang=en\n", endpoint: mine)
        check(bare.hasSuffix("[OneStoreServices]\napi_endpoint=\(mine)\n"), "a file without the section gets one")
        let windows = KoboConf.patched(conf.replacingOccurrences(of: "\n", with: "\r\n"), endpoint: mine)
        check(windows.contains("api_endpoint=\(mine)\r\n") && !windows.contains("\r\r"), "Windows line endings stay")
    }
}
