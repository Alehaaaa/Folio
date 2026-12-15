/// Namespaces catalogue identity while preserving old integer routes and
/// on-disk records at the adapter boundary. A work ID never identifies a file.
enum FolioCatalogWorkID: Hashable, Sendable {
    case hardcover(Int)
    case openLibrary(Int)
    case googleLegacy(Int)

    static let googleLegacyBase = -1_000_000_000_000

    init?(legacyID: Int) {
        if legacyID > 0 { self = .hardcover(legacyID) }
        else if legacyID <= Self.googleLegacyBase { self = .googleLegacy(legacyID) }
        else if legacyID < 0 { self = .openLibrary(-legacyID) }
        else { return nil }
    }

    var openLibraryKey: String? {
        guard case .openLibrary(let id) = self else { return nil }
        return "OL\(id)W"
    }

    var hardcoverID: Int? {
        guard case .hardcover(let id) = self else { return nil }
        return id
    }

    var isGoogle: Bool {
        if case .googleLegacy = self { return true }
        return false
    }
}
