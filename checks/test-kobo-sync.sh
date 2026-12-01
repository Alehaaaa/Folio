#!/bin/bash
# Folio Kobo: the Worker (Node) and the app's merge rules (swiftc).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
node "$ROOT/checks/test-kobo-worker.mjs"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp "$ROOT/checks/test-kobo-sync.swift" "$TMP/main.swift"
swiftc -O -o "$TMP/kobo" "$ROOT/app/Core/CloudSyncCore.swift" "$ROOT/app/Core/KoboSyncCore.swift" "$TMP/main.swift"
"$TMP/kobo"
