#!/bin/bash
# Search edge cases: renamed translations, books only Google Books or Open Library
# has, typos, non-Latin scripts, very short titles. Runs FolioSearchRank and the
# Google Books parser on recorded catalogue answers (no network). Needs swiftc.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
python3 - "$scratch" <<'PY'
from pathlib import Path
import sys
out = Path(sys.argv[1])
hc = Path('app/Core/Hardcover.swift').read_text()
models = hc[hc.index('// MARK: - Loose JSON'):hc.index('// MARK: - Models')] + hc[hc.index('struct HCBook: '):hc.index('struct HCBookStats')]
(out / 'Models.swift').write_text('import Foundation\n' + models + '''
actor FolioOpenData {
    static let shared = FolioOpenData()
    func json(_ url: URL, fresh: TimeInterval) async throws -> JSON { .null }
}
''')
PY
swiftc -swift-version 5 -parse-as-library "$scratch/Models.swift" app/Core/BookAutoMatch.swift app/Core/EditionTitle.swift \
    app/Core/GoogleBooks.swift app/Core/CatalogWorkID.swift app/Core/SearchRank.swift checks/test-search-edge-cases.swift -o "$scratch/test"
"$scratch/test"
