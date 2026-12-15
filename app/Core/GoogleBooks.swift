import Foundation

// MARK: - Google Books: translated editions the other catalogues lack
//
// Hardcover, Open Library and Wikidata are thin on recent translations: Wolf
// Haas's "Wackelkontakt" is "Short Circuit" on Hardcover and Wikidata, but its
// Spanish edition "Cortocircuito" (Seix Barral, 2026) is on none of them.
// Google Books carries publishers' own feeds in most languages, needs no key
// for search, and gives the edition's ISBN, so search asks it alongside Open
// Library and a book found only there opens like any other.
//
// Books found here are HCBooks with ids at or below `idBase` (far below Open
// Library's -N work ids), so they never pass for an Open Library work.

enum FolioGoogleBooks {
    static let idBase = FolioCatalogWorkID.googleLegacyBase

    static func isGoogle(_ book: HCBook) -> Bool { FolioCatalogWorkID(legacyID: book.id)?.isGoogle == true }

    /// A stable Folio id for a Google Books volume id.
    static func id(volume: String) -> Int {
        var hash: UInt64 = 1469598103934665603
        for byte in volume.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return idBase - Int(hash % 1_000_000_000_000_000)
    }

    /// Volumes for a typed title, each edition once, with an author. A cover is not
    /// required: new and forthcoming books often have none yet.
    static func search(_ text: String, limit: Int = 20) async -> [HCBook] {
        var parts = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        parts.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "printType", value: "books"),
                            URLQueryItem(name: "maxResults", value: String(limit))]
        guard let url = parts.url,
              let items = try? await FolioOpenData.shared.json(url, fresh: 6 * 60 * 60)["items"].array else { return [] }
        var seen = Set<Int>()
        return items.compactMap(book).filter { seen.insert($0.id).inserted }
    }

    static func book(_ item: JSON) -> HCBook? {
        let info = item["volumeInfo"]
        guard let volume = item["id"].string, let title = info["title"].string?.trimmingCharacters(in: .whitespaces),
              !title.isEmpty else { return nil }
        let names = info["authors"].array.compactMap(\.string)
        guard !names.isEmpty else { return nil }
        let cover = (info["imageLinks"]["thumbnail"].string ?? info["imageLinks"]["smallThumbnail"].string)
            .map { $0.replacingOccurrences(of: "http://", with: "https://").replacingOccurrences(of: "&edge=curl", with: "") }
            .flatMap(URL.init(string:))
        let year = info["publishedDate"].string.flatMap { Int($0.prefix(4)) }
        let pages = info["pageCount"].int.flatMap { $0 > 0 ? $0 : nil }
        var book = HCBook(id: id(volume: volume), title: title, authors: names.prefix(3).joined(separator: ", "),
                          imageURL: cover, year: year, pages: pages,
                          rating: nil, ratingsCount: nil, description: info["description"].string.map(plainText),
                          slug: nil)
        book.authorRefs = names.prefix(3).map { HCAuthorRef(id: nil, name: $0) }
        // The edition's own title, kept when the page matches it to the original work.
        book.editionTitle = title
        let isbns = info["industryIdentifiers"].array
        book.isbn = (isbns.first { $0["type"].string == "ISBN_13" } ?? isbns.first { $0["type"].string == "ISBN_10" })?["identifier"].string
        book.language = BookLanguage.code(info["language"].string)
        return book
    }

    /// Google's descriptions may carry simple HTML (<p>, <br>, <i>).
    static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "</p>", with: "\n\n")
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in ["&amp;": "&", "&quot;": "\"", "&#39;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " "] {
            text = text.replacingOccurrences(of: entity, with: char)
        }
        return text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
