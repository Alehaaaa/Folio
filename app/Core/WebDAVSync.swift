import Foundation
import CryptoKit
import Security

/// A WebDAV folder (Nextcloud, a NAS, Koofr, Box…) that holds Folio Sync:
/// the shared library document, every book's own file and picked covers,
/// in a "Folio" folder. Devices sync through it without waiting for each
/// other, and the files stay readable on the server.
struct FolioWebDAV: Sendable {
    var base: URL
    var user: String
    var password: String

    static let root = "Folio"
    static let document = "library.json"

    /// The folder address as typed, with a trailing slash.
    static func baseURL(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") { t = "https://" + t }
        if !t.hasSuffix("/") { t += "/" }
        guard let url = URL(string: t), url.host?.isEmpty == false else { return nil }
        return url
    }

    func url(_ path: String) -> URL {
        var url = base.appendingPathComponent(Self.root, isDirectory: true)
        for part in path.split(separator: "/") { url.appendPathComponent(String(part)) }
        return url
    }

    /// Where a book's file goes: readable, and unique by its sync name.
    static func bookPath(name: String, fileName: String) -> String {
        let tag = SHA256.hash(data: Data(name.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let clean = fileName.map { "/\\:?*\"<>|".contains($0) ? "_" : $0 }
        return "Books/\(tag) \(String(clean))"
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 60 * 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    struct Failure: LocalizedError {
        let status: Int
        var errorDescription: String? {
            switch status {
            case 401, 403: "The WebDAV server refused the user name or password"
            case 404: "The WebDAV folder wasn't found"
            case 507: "The WebDAV server is full"
            default: "WebDAV unavailable (\(status))"
            }
        }
    }

    private func request(_ method: String, _ url: URL, body: Data? = nil, type: String? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        if !user.isEmpty || !password.isEmpty {
            r.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        r.httpBody = body
        return r
    }

    private func send(_ r: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await Self.session.data(for: r)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The file's bytes, or nil when there is none yet.
    func get(_ path: String) async throws -> Data? {
        let (data, status) = try await send(request("GET", url(path)))
        if status == 404 { return nil }
        guard (200..<300).contains(status) else { throw Failure(status: status) }
        return data
    }

    func put(_ path: String, _ data: Data, type: String = "application/octet-stream") async throws {
        var (_, status) = try await send(request("PUT", url(path), body: data, type: type))
        if status == 409 || status == 404 {
            // The folder isn't there yet.
            try await makeFolders(for: path)
            (_, status) = try await send(request("PUT", url(path), body: data, type: type))
        }
        guard (200..<300).contains(status) else { throw Failure(status: status) }
    }

    func delete(_ path: String) async throws {
        let (_, status) = try await send(request("DELETE", url(path)))
        guard (200..<300).contains(status) || status == 404 else { throw Failure(status: status) }
    }

    private func makeFolders(for path: String) async throws {
        var folders = [""]
        let parts = path.split(separator: "/").dropLast()
        for i in parts.indices { folders.append(parts[...i].joined(separator: "/")) }
        for folder in folders {
            let (_, status) = try await send(request("MKCOL", url(folder).appendingPathComponent("", isDirectory: true)))
            // 405: already there.
            guard (200..<300).contains(status) || status == 405 || status == 301 else { throw Failure(status: status) }
        }
    }

    /// Checks the address and sign-in by making the Folio folder.
    func check() async throws {
        var r = request("PROPFIND", base, body: Data(), type: "application/xml")
        r.setValue("0", forHTTPHeaderField: "Depth")
        let (_, status) = try await send(r)
        guard (200..<300).contains(status) else { throw Failure(status: status) }
        try await makeFolders(for: "Books/x")
    }

    /// The last document read, by its ETag, so an unchanged one isn't downloaded again.
    private final class DocumentCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [URL: (etag: String, channel: CloudSyncChannel)] = [:]
        func get(_ url: URL) -> (etag: String, channel: CloudSyncChannel)? { lock.withLock { entries[url] } }
        func set(_ url: URL, _ value: (etag: String, channel: CloudSyncChannel)?) { lock.withLock { entries[url] = value } }
    }
    private static let cache = DocumentCache()

    func loadChannel() async throws -> CloudSyncChannel {
        let address = url(Self.document)
        var r = request("GET", address)
        let cached = Self.cache.get(address)
        if let cached { r.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }
        let (body, response) = try await Self.session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 304, let cached { return cached.channel }
        if status == 404 { return CloudSyncChannel() }
        guard (200..<300).contains(status) else { throw Failure(status: status) }
        let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        guard !body.isEmpty else { return CloudSyncChannel() }
        let data = body
        do {
            let channel = try JSONDecoder.folioSync.decode(CloudSyncChannel.self, from: data)
            Self.cache.set(address, etag.map { (etag: $0, channel: channel) })
            return channel
        } catch {
            FolioLog.log("Folio Sync: the WebDAV document was unreadable, rewriting it", "sync")
            return CloudSyncChannel()
        }
    }

    func saveChannel(_ channel: CloudSyncChannel) async throws {
        let encoder = JSONEncoder.folioSync
        encoder.outputFormatting = [.sortedKeys]
        try await put(Self.document, try encoder.encode(channel), type: "application/json")
    }
}

/// The WebDAV password, kept in the keychain.
enum FolioWebDAVKeychain {
    private static let service = "Folio.WebDAV"
    private static let account = "password"

    static func read() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ password: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let password, !password.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}
