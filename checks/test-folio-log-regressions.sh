#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
python3 - "$tmp/main.swift" <<'PY'
from pathlib import Path
import sys
sync = Path("app/Core/CloudSync.swift").read_text()
dav = Path("app/Core/WebDAVSync.swift").read_text()
queue = Path("app/Core/DownloadQueue.swift").read_text()
hardcover = Path("app/Core/Hardcover.swift").read_text()
# Verify the actual transport paths use the tested policy, without touching
# production servers, user accounts or sync documents.
assert "var latest = try await loadChannel(url, code: code)" in sync
assert "?? channel" not in sync
assert "guard !latest.devices.isEmpty || channel.devices.isEmpty" in sync
assert "rewriting it" not in sync and "rewriting it" not in dav
assert "HTTP 200 can still be an error page" in dav
assert "await self.syncNow(automatic: true)" in sync
assert "if queueIfBusy { followUp = true }" in sync
assert "if !unavailable.isEmpty, !inaccessible" in queue
assert "BookLanguage.matches(declaredLanguage, expected: language) == true" in queue
retry = sync.split("struct CloudSyncRetry {", 1)[1].split("// MARK: - Engine", 1)[0]
sources = queue.split("    nonisolated static func unavailableCatalogues", 1)[1].split("\n    }", 1)[0] + "\n    }"
expiry = hardcover.split("    nonisolated static func recentReadLifetime", 1)[1].split("    private struct EditionKey", 1)[0]
Path(sys.argv[1]).write_text("import Foundation\nstruct CloudSyncRetry {" + retry +
    "\nenum DownloadQueue { static func unavailableCatalogues" + sources + "}\n" +
    "enum HardcoverClient { static func recentReadLifetime" + expiry + "}\n" + '''
var retry = CloudSyncRetry()
let now = Date(timeIntervalSince1970: 1000)
for delay in [15.0, 30, 60, 120, 180, 180] {
    retry.recordFailure(at: now)
    precondition(retry.nextAttempt == now.addingTimeInterval(delay))
}
retry.reset()
precondition(retry.failures == 0 && retry.nextAttempt < now)
retry.recordFailure(at: now, minimumDelay: 180)
precondition(retry.nextAttempt == now.addingTimeInterval(180))

let unavailable = DownloadQueue.unavailableCatalogues([
    "Anna's Archive: verification required: HTTP 403",
    "OAPEN: unavailable",
    "Anna's Archive: timed out",
    "bad metadata",
    ": missing provider",
])
precondition(unavailable == ["Anna's Archive", "OAPEN"])
precondition(DownloadQueue.unavailableCatalogues([]).isEmpty)
precondition(HardcoverClient.recentReadLifetime("query TrendingDays($days: Int!)") == 120)
precondition(HardcoverClient.recentReadLifetime("query BookExtras { books { id } }") == 120)
precondition(HardcoverClient.recentReadLifetime("query ShelfHistory { me { id } }") == 20)
precondition(HardcoverClient.recentReadLifetime("{ me { id } }") == 20)
print("PASS: sync backoff, incomplete catalogue searches and Hardcover cache lifetimes")
''')
PY
swiftc "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
