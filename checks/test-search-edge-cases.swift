// Run through checks/test-search-edge-cases.sh, which builds the models from app/Core/Hardcover.swift.
import Foundation

func json(_ text: String) -> JSON {
    try! JSONDecoder().decode(JSON.self, from: Data(text.utf8))
}

/// A Hardcover search document.
func hc(_ id: Int, _ title: String, _ authors: [String], alt: [String] = [], readers: Int = 100) -> JSON {
    let names = authors.map { "\"\($0)\"" }.joined(separator: ",")
    let alts = alt.map { "\"\($0)\"" }.joined(separator: ",")
    return json("""
    {"id": \(id), "title": "\(title)", "author_names": [\(names)], "alternative_titles": [\(alts)], "users_count": \(readers)}
    """)
}

/// A Google Books volume, as its API returns it.
func google(_ volume: String, _ title: String, _ authors: [String], isbn: String? = nil, cover: Bool = true,
            language: String = "es", description: String? = nil) -> HCBook {
    let names = authors.map { "\"\($0)\"" }.joined(separator: ",")
    let image = cover ? #", "imageLinks": {"thumbnail": "http://books.google.com/books/content?id=\#(volume)&printsec=frontcover&img=1&zoom=1&edge=curl"}"# : ""
    let ids = isbn.map { #", "industryIdentifiers": [{"type": "ISBN_10", "identifier": "0000000000"}, {"type": "ISBN_13", "identifier": "\#($0)"}]"# } ?? ""
    let text = description.map { #", "description": "\#($0)""# } ?? ""
    return FolioGoogleBooks.book(json("""
    {"id": "\(volume)", "volumeInfo": {"title": "\(title)", "authors": [\(names)], "language": "\(language)",
     "publishedDate": "2026-03-04", "pageCount": 240\(image)\(ids)\(text)}}
    """))!
}

/// An Open Library work as search shows it.
func openLibrary(_ id: Int, _ title: String, _ authors: String, alt: [String] = []) -> HCBook {
    var book = HCBook(id: -id, title: title, authors: authors, imageURL: URL(string: "https://covers.openlibrary.org/b/id/1-L.jpg"),
                      year: nil, pages: nil, rating: nil, ratingsCount: 3, description: nil, slug: nil)
    book.alternateTitles = alt.isEmpty ? nil : alt
    return book
}

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS " : "FAIL ") + what)
    if !ok { failures += 1 }
}
func titles(_ books: [HCBook]) -> [String] { books.map(\.title) }

@main struct SearchEdgeCases {
    static func main() {
        let shortCircuit = hc(1, "Short Circuit", ["Wolf Haas"], alt: ["Wackelkontakt"], readers: 12)
        let cortocircuito = google("vol-corto-1", "Cortocircuito", ["Wolf Haas"], isbn: "9788432250156",
                                   description: "<p>Una novela <i>brillante</i>.</p><p>De Wolf Haas &amp; más.</p>")
        let cortocircuitoPaperback = google("vol-corto-2", "Cortocircuito", ["Wolf Haas"], isbn: "9788432244551")

        // 1. A new translation only Google Books has (Spanish "Short Circuit").
        var found = FolioSearchRank.rank(query: "cortocircuito", docs: [shortCircuit], editions: [],
                                         openLibrary: [cortocircuito, cortocircuitoPaperback])
        check(found.first?.title == "Cortocircuito" && found.first?.authors == "Wolf Haas",
              "Cortocircuito is found through Google Books, first: \(titles(found))")
        check(found.filter { $0.title == "Cortocircuito" }.count == 1, "two Google editions of one book show once")
        check(found.first.map(FolioGoogleBooks.isGoogle) == true && found.first?.isbn == "9788432250156",
              "the Google hit keeps its ISBN-13 for matching and downloads")
        check(found.first?.editionTitle == "Cortocircuito", "the Google hit keeps its edition title once matched")
        check(cortocircuito.description == "Una novela brillante.\n\nDe Wolf Haas & más.",
              "Google's HTML description becomes plain text: \(cortocircuito.description ?? "nil")")
        check(cortocircuito.imageURL?.absoluteString.hasPrefix("https://") == true
              && cortocircuito.imageURL?.absoluteString.contains("edge=curl") == false, "Google covers use https, no page curl")
        check(cortocircuito.year == 2026 && cortocircuito.pages == 240 && cortocircuito.language == "es", "year, pages and language are kept")

        // 2. The title typed with the author's surname.
        found = FolioSearchRank.rank(query: "cortocircuito haas", docs: [shortCircuit], editions: [], openLibrary: [cortocircuito])
        check(found.first?.title == "Cortocircuito", "\"cortocircuito haas\" finds it: \(titles(found))")

        // 3. Hardcover has another book with the same title: the translation still shows.
        let otherCorto = hc(2, "Cortocircuito", ["Ana Pérez"], readers: 3)
        found = FolioSearchRank.rank(query: "cortocircuito", docs: [otherCorto], editions: [], openLibrary: [cortocircuito])
        check(found.count == 2 && found.contains { $0.authors == "Wolf Haas" },
              "a same-titled book by another author doesn't hide the translation: \(found.map { $0.title + " / " + $0.authors })")

        // 4. Typos, as in the log ("cortocircut"), when nothing matches exactly.
        found = FolioSearchRank.rank(query: "cortocircut", docs: [shortCircuit], editions: [], openLibrary: [cortocircuito])
        check(found.first?.title == "Cortocircuito", "a one-letter typo still finds Cortocircuito: \(titles(found))")
        check(FolioSearchRank.nearlyMatches("cortocircut", "Cortocircuito", authors: "Wolf Haas"), "nearlyMatches cortocircut")
        check(FolioSearchRank.nearlyMatches("corto circuito", "Cortocircuito", authors: ""), "words split differently still match")
        check(!FolioSearchRank.nearlyMatches("dune", "June", authors: ""), "short words never match by typo (dune / June)")
        check(!FolioSearchRank.nearlyMatches("circuito", "Cortocircuito", authors: ""), "a different word is not a typo")
        let june = google("vol-june", "June", ["Someone Else"])
        found = FolioSearchRank.rank(query: "dune", docs: [hc(3, "Dune", ["Frank Herbert"], readers: 9000)], editions: [], openLibrary: [june])
        check(titles(found) == ["Dune"], "an exact Hardcover match keeps typo hits out: \(titles(found))")

        // 5. An author's name: Google's editions in every language stay out.
        let haasBooks = [hc(1, "Short Circuit", ["Wolf Haas"]), hc(4, "The Bone Man", ["Wolf Haas"])]
        found = FolioSearchRank.rank(query: "wolf haas", docs: haasBooks, editions: [],
                                     openLibrary: [cortocircuito, google("vol-hueso", "El hombre de hueso", ["Wolf Haas"])])
        check(!found.contains(where: FolioGoogleBooks.isGoogle), "an author search shows no Google editions: \(titles(found))")

        // 6. The original title Hardcover lists among the work's titles.
        found = FolioSearchRank.rank(query: "wackelkontakt", docs: [shortCircuit], editions: [],
                                     openLibrary: [openLibrary(42650555, "Wackelkontakt", "Wolf Haas")])
        check(found.count == 1 && found.first?.id == 1 && found.first?.editionTitle == "Wackelkontakt",
              "the original title finds the Hardcover work, once: \(found.map { "\($0.id) \($0.title)" })")

        // 7. Chinese: Hardcover's English work vs Google's edition with the author in Chinese.
        let threeBody = hc(5, "The Three-Body Problem", ["Liu Cixin"], alt: ["三体", "El problema de los tres cuerpos"], readers: 50000)
        found = FolioSearchRank.rank(query: "三体", docs: [threeBody], editions: [],
                                     openLibrary: [google("vol-santi", "三体", ["刘慈欣"], language: "zh")])
        check(found.count == 1 && found.first?.id == 5 && found.first?.title == "三体",
              "三体 shows the Hardcover work once, under the typed title: \(found.map { "\($0.id) \($0.title) \($0.authors)" })")
        found = FolioSearchRank.rank(query: "活着", docs: [], editions: [],
                                     openLibrary: [google("vol-huozhe-1", "活着", ["余华"], language: "zh"),
                                                   google("vol-huozhe-2", "活着", ["余华"], language: "zh")])
        check(found.count == 1, "two Google editions by a Chinese author (one word) show once: \(found.count)")
        check(BookAutoMatch.sameAuthor("村上春樹", "村上春樹") && !BookAutoMatch.sameAuthor("村上", "村上春樹"),
              "a CJK name matches only whole")
        check(!BookAutoMatch.sameAuthor("Homer", "Homer Simpson"), "a one-word Latin name still never matches")
        check(!FolioSearchRank.nonLatin("Nguyễn Phan Quế Mai") && FolioSearchRank.nonLatin("Михаил Булгаков"),
              "Vietnamese is Latin script, Cyrillic is not")

        // 8. Cyrillic typed in lower case finds the Hardcover work through its Russian title.
        let master = hc(6, "The Master and Margarita", ["Mikhail Bulgakov"], alt: ["Мастер и Маргарита"], readers: 80000)
        found = FolioSearchRank.rank(query: "мастер и маргарита", docs: [master], editions: [],
                                     openLibrary: [google("vol-master", "Мастер и Маргарита", ["Михаил Булгаков"], language: "ru")])
        check(found.count == 1 && found.first?.title == "Мастер и Маргарита",
              "Cyrillic search shows the work once, in Russian: \(found.map { "\($0.id) \($0.title)" })")

        // 9. Typed without accents.
        let cien = hc(7, "One Hundred Years of Solitude", ["Gabriel García Márquez"], alt: ["Cien años de soledad"], readers: 90000)
        found = FolioSearchRank.rank(query: "cien anos de soledad", docs: [cien], editions: [])
        check(found.first?.title == "Cien años de soledad", "accents left out still match: \(titles(found))")
        check(FolioSearchRank.accentedSpellings("cien anos de soledad", docs: [cien], besides: []) == ["Cien años de soledad"],
              "the accented spelling is asked for")

        // 10. Very short titles only Google answers for (Open Library refuses under 3 letters).
        found = FolioSearchRank.rank(query: "ru", docs: [], editions: [], openLibrary: [google("vol-ru", "Ru", ["Kim Thúy"], language: "fr")])
        check(titles(found) == ["Ru"], "\"ru\" finds Kim Thúy's Ru: \(titles(found))")

        // 11. A forthcoming book without a cover yet.
        let noCover = google("vol-new", "La hora azul", ["Paula Hawkins"], cover: false)
        check(noCover.imageURL == nil, "a Google edition without a cover is kept")
        found = FolioSearchRank.rank(query: "la hora azul", docs: [], editions: [], openLibrary: [noCover])
        check(titles(found) == ["La hora azul"], "and found")

        // 12. Leading article left out, and a Hardcover hit stays ahead of Google's copy.
        let sombra = hc(8, "La sombra del viento", ["Carlos Ruiz Zafón"], readers: 30000)
        found = FolioSearchRank.rank(query: "sombra del viento", docs: [sombra], editions: [],
                                     openLibrary: [google("vol-sombra", "La sombra del viento", ["Carlos Ruiz Zafón"])])
        check(found.count == 1 && found.first?.id == 8, "\"sombra del viento\" shows Hardcover's book once: \(found.map(\.id))")

        // 13. Ids: Google books never pass for Open Library works and are stable.
        let id = FolioGoogleBooks.id(volume: "vol-corto-1")
        check(id <= FolioGoogleBooks.idBase && id == FolioGoogleBooks.id(volume: "vol-corto-1"), "Google ids are stable and below idBase")
        check(!FolioGoogleBooks.isGoogle(openLibrary(42650555, "Wackelkontakt", "Wolf Haas")), "an Open Library id is not Google's")
        check(cortocircuito.webURL?.absoluteString == "https://books.google.com/books?vid=ISBN9788432250156", "Google books link to Google Books")
        check(openLibrary(42650555, "Wackelkontakt", "Wolf Haas").webURL?.absoluteString == "https://openlibrary.org/works/OL42650555W",
              "Open Library books still link to Open Library")

        // 14. A volume without an author is left out.
        check(FolioGoogleBooks.book(json(#"{"id": "x", "volumeInfo": {"title": "Cortocircuito"}}"#)) == nil, "no author, no book")

        if failures > 0 {
            print("\(failures) search edge case(s) failed")
            exit(1)
        }
        print("All search edge cases pass")
    }
}
