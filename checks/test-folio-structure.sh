#!/bin/bash
# Production merge, progress queue, and EPUB manifest code, using local data only.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/home"
export FOLIO_TEST_ID="$(basename "$tmp")"
export CLANG_MODULE_CACHE_PATH="$tmp/clang"
python3 - "$tmp/main.swift" <<'PY'
from pathlib import Path
import sys
source=Path("app/Core/CloudSyncCore.swift").read_text()
source=source[:source.index("/// Seals a channel")]+source[source.index("/// What this device remembers"):]
source=source.replace("import CryptoKit\n","")+"\n"+Path("app/Core/CatalogWorkID.swift").read_text()
progress=Path("app/iOS/Sources/Sync/HardcoverSync.swift").read_text().split("@MainActor\nenum FolioPendingProgress {",1)[1].split("\n@MainActor\nenum FolioHardcoverProgressSync",1)[0]
progress=progress.replace('UserDefaults.standard','UserDefaults(suiteName: "folio.structure." + ProcessInfo.processInfo.environment["FOLIO_TEST_ID"]!)!')
Path(sys.argv[1]).write_text(source+"\n@MainActor\nenum FolioPendingProgress {"+progress+'''
@MainActor func verifyProgressIsolation() {
    let work = 123
    FolioPendingProgress.set(30, for: work, account: 1)
    precondition(FolioPendingProgress.value(for: work, account: 2) == nil)
    precondition(FolioPendingProgress.value(for: work, account: nil) == nil)
    FolioPendingProgress.set(40, for: work, account: 1)
    FolioPendingProgress.acknowledge(30, for: work, account: 1)
    precondition(FolioPendingProgress.value(for: work, account: 1) == 40)
    FolioPendingProgress.acknowledge(40, for: work, account: 2)
    precondition(FolioPendingProgress.value(for: work, account: 1) == 40)
    FolioPendingProgress.acknowledge(40, for: work, account: 1)
    precondition(FolioPendingProgress.value(for: work, account: 1) == nil)
}
await MainActor.run { verifyProgressIsolation() }
precondition(FolioCatalogWorkID(legacyID: 8)?.hardcoverID == 8)
precondition(FolioCatalogWorkID(legacyID: -8)?.openLibraryKey == "OL8W")
precondition(FolioCatalogWorkID(legacyID: FolioCatalogWorkID.googleLegacyBase)?.isGoogle == true)
precondition(FolioCatalogWorkID(legacyID: 0) == nil)
let id = UUID()
let base = Date(timeIntervalSince1970: 1_800_000_000)
func make(_ progress: Double, isbn: String = "111", collections: [String] = []) -> CloudSyncRecord {
    CloudSyncRecord(keys: ["hc:7", "isbn:" + isbn], title: "Book", author: "Author", progress: progress,
                    chapter: Int(progress * 20), fraction: 0, pdfPage: 0, status: "reading", finishedAt: nil,
                    lastOpenedAt: base, collections: collections, updatedAt: .distantPast)
}
func stamp(_ r: CloudSyncRecord, on state: inout CloudSyncState, offset: Double) -> CloudSyncRecord {
    CloudSyncMerge.stamp([(id, r)], state: &state, now: base.addingTimeInterval(offset))[id]!
}
func doc(_ r: CloudSyncRecord, version: Int? = 2) -> CloudSyncDeviceDoc {
    .init(deviceName: "Test", platform: "fixture", savedAt: r.updatedAt, books: [r], readingMergeVersion: version)
}
var phone = CloudSyncState(deviceID: "phone"), mac = CloudSyncState(deviceID: "mac"), ipad = CloudSyncState(deviceID: "ipad")
_ = stamp(make(0.2), on: &phone, offset: 0)
_ = stamp(make(0.2), on: &mac, offset: 0)
_ = stamp(make(0.2), on: &ipad, offset: 0)
let read = stamp(make(0.65), on: &phone, offset: 5)
let shelved = stamp(make(0.2, collections: ["Favourites"]), on: &mac, offset: 8)
let combined = CloudSyncMerge.incoming(local: [id: read], peers: [doc(shelved)])[id]!.record!
precondition(combined.progress == 0.65 && combined.collections == ["Favourites"])
precondition(combined.fieldClocks?.position == read.fieldClocks?.position)
precondition(CloudSyncMerge.incoming(local: [id: combined], peers: [doc(combined)]).isEmpty)
var old = shelved
old.fieldClocks = nil
let legacy = CloudSyncMerge.incoming(local: [id: read], peers: [doc(old, version: nil)])[id]?.record
precondition(legacy?.progress == 0.2 && legacy?.collections == ["Favourites"])
let oldBytes = try JSONEncoder().encode(doc(old, version: nil))
precondition(try! JSONDecoder().decode(CloudSyncDeviceDoc.self, from: oldBytes).readingMergeVersion == nil)
let newBytes = try JSONEncoder().encode(doc(combined))
precondition(try! JSONDecoder().decode(CloudSyncDeviceDoc.self, from: newBytes).books[0].fieldClocks == combined.fieldClocks)
let translated = stamp(make(0.9, isbn: "222"), on: &ipad, offset: 10)
let keepPosition = CloudSyncMerge.incoming(local: [id: combined], peers: [doc(translated)])[id]?.record ?? combined
precondition(keepPosition.progress == combined.progress && keepPosition.chapter == combined.chapter)
let tie1 = stamp(make(0.7), on: &mac, offset: 20)
let tie2 = stamp(make(0.9), on: &ipad, offset: 20)
let forward = CloudSyncMerge.incoming(local: [id: read], peers: [doc(tie1), doc(tie2)])
let reverse = CloudSyncMerge.incoming(local: [id: read], peers: [doc(tie2), doc(tie1)])
precondition(forward == reverse && forward[id]?.record?.progress == 0.7)
print("PASS: field clocks, mixed versions, edition positions, deterministic ties and account-scoped acknowledgments")
''')
PY
swiftc -module-cache-path "$tmp/clang" "$tmp/main.swift" -o "$tmp/verify"
"$tmp/verify"
