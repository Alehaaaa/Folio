import Foundation
import CryptoKit

// Folio Kobo: the parts of Kobo sync that don't need the app, so checks can
// run them. See server/kobo for the Worker the Kobo and Folio both talk to.

/// What the Worker keeps for a book Folio sent.
struct KoboServerBook: Codable, Equatable {
    var id: String
    var title: String?
    var author: String?
    var size: Int?
    var modified: String?
    var removed: Bool?
    var removedBy: String?
}

/// Where the Kobo is in a book: for KEPUBs a KoboSpan in a chapter file.
struct KoboLocation: Codable, Equatable {
    var value: String?
    var type: String?
    var source: String?

    enum CodingKeys: String, CodingKey {
        case value = "Value", type = "Type", source = "Source"
    }
}

/// Reading progress on the Worker, written by the Kobo or by Folio.
struct KoboServerState: Codable, Equatable {
    var percent: Double?
    var status: String?
    var location: KoboLocation?
    var modified: String?
    var by: String?
}

struct KoboServerLibrary: Codable {
    var books: [String: KoboServerBook]
    var states: [String: KoboServerState]
}

/// The details Folio sends for a book.
struct KoboBookDetails: Codable, Equatable {
    var title: String
    var author: String
    var description: String?
    var language: String?
    var publisher: String?
    var year: Int?
    var series: String?
    var seriesIndex: Double?
    var isbn: String?

    var fingerprint: String {
        (try? JSONEncoder.folioSync.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? title
    }
}

/// What this device remembers of each book's last exchange with the Kobo.
struct KoboMemo: Codable, Equatable {
    /// On the Worker as far as this device knows: when the Worker then says
    /// it was removed, someone removed it (on the Kobo or another device).
    var onServer = false
    var details: String?
    var coverSent = false
    /// The progress both sides agreed on last, 0...100, and the status.
    var known: Double?
    var knownStatus: String?
    /// The Worker's time for the state this device last saw or wrote.
    var stateModified: String?
}

enum KoboSyncPlan {
    /// The same book has the same id on the Worker from every Folio device.
    static func serverID(syncKey: String) -> String {
        var bytes = Array(SHA256.hash(data: Data("folio-kobo|\(syncKey)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let i = hex.startIndex
        func part(_ a: Int, _ b: Int) -> String { String(hex[hex.index(i, offsetBy: a)..<hex.index(i, offsetBy: b)]) }
        return [part(0, 8), part(8, 12), part(12, 16), part(16, 20), part(20, 32)].joined(separator: "-")
    }

    /// Folio's status (ReadingStatus raw value) as the Kobo names it.
    static func koboStatus(_ status: String, progress: Double) -> String {
        switch status {
        case "finished": "Finished"
        case "reading": "Reading"
        default: progress > 0.001 ? "Reading" : "ReadyToRead"
        }
    }

    enum Progress: Equatable {
        case none
        /// Take the Worker's progress into Folio.
        case take(KoboServerState)
        /// Send Folio's progress to the Worker.
        case send
        /// Nothing to move; just remember the Worker's state as seen.
        case seen
    }

    /// Who wins: a side that changed since the last exchange; when both did,
    /// the later one. `localChangedAt` is when Folio last moved the book.
    static func progress(localPercent: Double, localStatus: String, localChangedAt: Date?,
                         server: KoboServerState?, memo: KoboMemo?) -> Progress {
        let serverChanged = server != nil && server?.modified != memo?.stateModified
        let localChanged: Bool
        if let known = memo?.known {
            localChanged = abs(localPercent - known) > 0.5 || localStatus != memo?.knownStatus
        } else {
            localChanged = localPercent > 0.05 || localStatus != "ReadyToRead"
        }
        if let server, serverChanged {
            let same = abs((server.percent ?? 0) - localPercent) <= 0.5 && (server.status ?? "ReadyToRead") == localStatus
            if same { return .seen }
            if !localChanged { return .take(server) }
            let serverAt = server.modified.flatMap(isoDate) ?? .distantPast
            return serverAt > (localChangedAt ?? .distantPast) ? .take(server) : .send
        }
        return localChanged ? .send : .none
    }

    static func isoDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    /// Where an overall percentage falls: the chapter, and how far into it.
    /// A chapter named by the Kobo wins over the percentage alone.
    static func position(percent: Double, chapterSizes: [Double], chapterPaths: [String], source: String?) -> (chapter: Int, fraction: Double) {
        let sizes = chapterSizes.map { max($0, 1) }
        guard !sizes.isEmpty else { return (0, 0) }
        let total = sizes.reduce(0, +)
        let overall = min(max(percent / 100, 0), 1)
        var starts: [Double] = []
        var running = 0.0
        for s in sizes { starts.append(running / total); running += s }
        let chapter: Int
        if let source = source.map(normalPath), let i = chapterPaths.firstIndex(where: { normalPath($0) == source || normalPath($0).hasSuffix("/" + source) || source.hasSuffix("/" + normalPath($0)) }), i < sizes.count {
            chapter = i
        } else {
            chapter = starts.lastIndex(where: { $0 <= overall }) ?? 0
        }
        let width = sizes[chapter] / total
        let fraction = width > 0 ? min(max((overall - starts[chapter]) / width, 0), 1) : 0
        return (min(chapter, sizes.count - 1), fraction)
    }

    static func normalPath(_ p: String) -> String {
        var p = p.removingPercentEncoding ?? p
        if let hash = p.firstIndex(of: "#") { p = String(p[..<hash]) }
        while p.hasPrefix("/") { p.removeFirst() }
        return p
    }
}

/// The Kobo's own settings file (.kobo/Kobo/Kobo eReader.conf): where it syncs.
enum KoboConf {
    static let store = "https://storeapi.kobo.com"
    static let path = ".kobo/Kobo/Kobo eReader.conf"

    /// The file with api_endpoint under [OneStoreServices] set to `endpoint`,
    /// or back to Kobo's own when nil. Everything else stays as it was.
    static func patched(_ text: String, endpoint: String?) -> String {
        let value = "api_endpoint=\(endpoint ?? store)"
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: newline)
        if lines.last == "" { lines.removeLast() }
        var section: String?
        var sectionStart: Int?
        var sectionEnd = lines.count
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                if section == "[OneStoreServices]" { sectionEnd = i; break }
                section = trimmed
                if trimmed == "[OneStoreServices]" { sectionStart = i }
            }
        }
        if let start = sectionStart {
            if let i = lines[(start + 1)..<sectionEnd].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("api_endpoint=") }) {
                lines[i] = value
            } else {
                lines.insert(value, at: start + 1)
            }
        } else {
            if let last = lines.last, !last.isEmpty { lines.append("") }
            lines.append("[OneStoreServices]")
            lines.append(value)
        }
        return lines.joined(separator: newline) + newline
    }

    /// Where the file points now: nil for Kobo's own servers.
    static func endpoint(in text: String) -> String? {
        var inSection = false
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { inSection = trimmed == "[OneStoreServices]"; continue }
            if inSection, trimmed.hasPrefix("api_endpoint=") {
                let value = String(trimmed.dropFirst("api_endpoint=".count))
                return value.hasPrefix(store) ? nil : value
            }
        }
        return nil
    }
}
