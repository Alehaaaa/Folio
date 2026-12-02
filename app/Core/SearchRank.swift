import Foundation

// MARK: - Search ranking
//
// How Folio orders and merges search results from Hardcover, Open Library and
// Google Books. Pure functions on the catalogues' answers, so
// checks/test-search-edge-cases.sh can run them against recorded edge cases
// (renamed translations, non-Latin scripts, typos, books only one catalogue has).

enum FolioSearchRank {
    /// 0: the same title, 1: every typed title word is in the title, 2: anything else.
    /// Words of the author's name typed after the title ("nombre del viento rothfuss") are ignored.
    static func titleMatch(_ query: String, _ title: String, authors: String) -> Int {
        let typed = BookAutoMatch.words(query)
        let words = BookAutoMatch.words(title)
        guard !words.isEmpty else { return 2 }
        let authorWords = Set(BookAutoMatch.words(authors))
        var wanted = typed.filter { !authorWords.contains($0) || words.contains($0) }
        if wanted.isEmpty { wanted = typed }
        if words == wanted { return 0 }
        let all = Set(words)
        let last = wanted.last ?? ""
        let covered = wanted.dropLast().allSatisfy(all.contains) && (all.contains(last) || words.contains { $0.hasPrefix(last) })
        if covered { return 1 }
        // "isabel allende": every typed word names the author, so each of their books matches.
        let names = BookAutoMatch.words(authors)
        let typedLast = typed.last ?? ""
        let byAuthor = !names.isEmpty && typed.dropLast().allSatisfy(authorWords.contains)
            && (authorWords.contains(typedLast) || names.contains { $0.hasPrefix(typedLast) })
        return byAuthor ? 1 : 2
    }

    /// The typed title as an edition would likely be catalogued: as typed,
    /// sentence case ("El nombre del viento") and title case.
    static func titleSpellings(_ text: String) -> [String] {
        let typed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let sentence = typed.prefix(1).uppercased() + String(typed.dropFirst())
        let lowerSentence = typed.prefix(1).uppercased() + String(typed.dropFirst()).lowercased()
        let titled = typed.lowercased().capitalized
        var out: [String] = []
        for t in [typed, sentence, lowerSentence, titled] where !out.contains(t) { out.append(t) }
        return out
    }

    /// Titles in the search results that are the typed title once accents and
    /// case are ignored, spelled as catalogued, and not already asked for.
    static func accentedSpellings(_ typed: String, docs: [JSON], besides asked: [String]) -> [String] {
        let wanted = BookAutoMatch.words(typed)
        guard !wanted.isEmpty else { return [] }
        var out: [String] = []
        for doc in docs {
            let titles = [doc["title"].string].compactMap { $0 } + doc["alternative_titles"].array.compactMap(\.string)
            for title in titles where BookAutoMatch.words(title) == wanted && !asked.contains(title) && !out.contains(title) {
                out.append(title)
            }
        }
        return Array(out.prefix(6))
    }

    /// Puts exact title matches first, in any language, and names each book by
    /// the title the reader typed when that is one of its edition titles.
    static func rank(query: String, docs: [JSON], editions: [JSON], openLibrary: [HCBook] = []) -> [HCBook] {
        func match(_ title: String, authors: String) -> Int { titleMatch(query, title, authors: authors) }
        var ranked: [(score: Int, readers: Int, book: HCBook)] = []
        var index: [Int: Int] = [:]
        func add(_ book: HCBook, score: Int, readers: Int) {
            if let i = index[book.id] {
                if score < ranked[i].score { ranked[i] = (score, max(readers, ranked[i].readers), book) }
                return
            }
            index[book.id] = ranked.count
            ranked.append((score, readers, book))
        }
        func readers(_ j: JSON) -> Int { j["users_count"].int ?? j["ratings_count"].int ?? 0 }
        for doc in docs {
            guard var book = HCBook.from(searchDocument: doc) else { continue }
            var score = match(book.title, authors: book.authors)
            if score > 0 {
                for alt in doc["alternative_titles"].array.compactMap(\.string) {
                    let s = match(alt, authors: book.authors)
                    if s < score { score = s; book.title = alt; book.editionTitle = alt }
                    if s == 0 { break }
                }
            }
            add(book, score: score, readers: readers(doc))
        }
        for row in editions {
            guard var book = HCBook.from(book: row["book"]), let title = row["title"].string else { continue }
            if !BookAutoMatch.sameTitle(book.title, title) {
                book.title = title
                book.editionTitle = title
                book.editionID = row["id"].int
                if let cover = row["image"]["url"].string.flatMap(URL.init(string:)) { book.imageURL = cover }
            }
            add(book, score: 0, readers: readers(row["book"]))
        }
        // Hardcover keeps some translations as books of their own, often unread and
        // without the author ("Amanecer rojo" next to "Red Rising"). When the real work
        // is found under the same title, the copy is left out: the work's page shows
        // that edition anyway, with its ratings, series and shelves.
        func sharesAuthor(_ a: HCBook, _ b: HCBook) -> Bool {
            let names = b.authors.components(separatedBy: ", ")
            if a.authors.components(separatedBy: ", ").contains(where: { name in names.contains { BookAutoMatch.sameAuthor(name, $0) } }) {
                return true
            }
            // The same title with the author in another script ("三体" by 刘慈欣 on Google Books,
            // by Liu Cixin on Hardcover) is the same book: the names can't be compared.
            return !a.authors.isEmpty && !b.authors.isEmpty && nonLatin(a.authors) != nonLatin(b.authors)
        }
        // Open Library books only fill gaps: a title Hardcover didn't find, once per author.
        // A near miss of the typed title ("cortocircut") only when nothing matched it.
        let nothingMatched = !ranked.contains { $0.score < 2 }
            && !openLibrary.contains { match($0.title, authors: $0.authors) < 2 }
        for var book in openLibrary {
            var score = match(book.title, authors: book.authors)
            for alt in book.alternateTitles ?? [] where score > 0 {
                let s = match(alt, authors: book.authors)
                if s < score { score = s; book.title = alt }
            }
            // Hardcover found nothing by that name: a near miss of the typed title counts.
            if score == 2, nothingMatched, nearlyMatches(query, book.title, authors: book.authors) { score = 1 }
            guard score < 2 else { continue }
            // Google Books lists every edition in every language: only titles the reader
            // typed, never all of an author's books for a name search.
            if FolioGoogleBooks.isGoogle(book) {
                let byline = Set(BookAutoMatch.words(book.authors))
                let titleWords = Set(BookAutoMatch.words(book.title))
                guard BookAutoMatch.words(query).contains(where: { !byline.contains($0) || titleWords.contains($0) }) else { continue }
            }
            let key = BookAutoMatch.words(book.title)
            let known = ranked.contains { other in
                BookAutoMatch.words(other.book.title) == key && (other.book.authors.isEmpty || sharesAuthor(book, other.book))
            }
            if !known { add(book, score: score, readers: book.ratingsCount ?? 0) }
        }
        // The same work listed twice (a translation kept as its own record, an Open
        // Library copy, a second edition record) shows once: the best match, then the
        // most read. A copy without an author goes only when the work is far more read.
        let preferred = ranked.indices.sorted { a, b in
            let x = ranked[a], y = ranked[b]
            if x.score != y.score { return x.score < y.score }
            if x.readers != y.readers { return x.readers > y.readers }
            return a < b
        }
        var keptIndices = Set<Int>()
        var shown: [(key: [String], readers: Int, book: HCBook)] = []
        for i in preferred {
            let entry = ranked[i]
            let key = BookAutoMatch.words(entry.book.title)
            let duplicate = !key.isEmpty && shown.contains { other in
                guard other.key == key else { return false }
                if entry.book.authors.isEmpty { return other.readers >= max(10, entry.readers * 5) }
                return !other.book.authors.isEmpty && sharesAuthor(entry.book, other.book)
            }
            if duplicate { continue }
            keptIndices.insert(i)
            shown.append((key, entry.readers, entry.book))
        }
        let kept = ranked.indices.filter(keptIndices.contains).map { ranked[$0] }
        // Matches first; among them the most-read work. Otherwise Hardcover's own order.
        return kept.enumerated().sorted { a, b in
            if a.element.score != b.element.score { return a.element.score < b.element.score }
            if a.element.score < 2, a.element.readers != b.element.readers { return a.element.readers > b.element.readers }
            return a.offset < b.offset
        }.map(\.element.book)
    }

    /// A slip of the keyboard ("cortocircut", "curtcircuit" for "Cortocircuito"):
    /// every typed title word of four letters or more is one or two edits from a
    /// title word, and at least one word of five letters or more was typed. Only used to let another
    /// catalogue's hit in when nothing matched exactly.
    static func nearlyMatches(_ query: String, _ title: String, authors: String) -> Bool {
        let words = BookAutoMatch.words(title)
        let authorWords = Set(BookAutoMatch.words(authors))
        let typed = BookAutoMatch.words(query).filter { !authorWords.contains($0) }
        guard !typed.isEmpty, !words.isEmpty, typed.contains(where: { $0.count >= 5 }) else { return false }
        // Words joined or split differently ("corto circuito" for "Cortocircuito") count too.
        let joinedTyped = typed.joined(), joinedTitle = words.joined()
        if joinedTyped.count >= 6, edits(joinedTyped, joinedTitle, limit: allowed(joinedTyped)) { return true }
        return typed.allSatisfy { word in
            if word.count < 4 { return words.contains(word) }
            return words.contains { edits(word, $0, limit: allowed(word)) || ($0.count > word.count && edits(word, String($0.prefix(word.count)), limit: allowed(word))) }
        }
    }

    /// Written in a script other than Latin (Greek, Cyrillic, Arabic, CJK...).
    static func nonLatin(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            // Vietnamese letters ("Nguyễn") sit in Latin Extended Additional.
            $0.properties.isAlphabetic && $0.value >= 0x0370 && !(0x1E00...0x1EFF).contains($0.value)
        }
    }

    private static func allowed(_ word: String) -> Int { word.count >= 8 ? 2 : 1 }

    /// Whether two words are at most `limit` insertions, deletions or substitutions apart.
    static func edits(_ a: String, _ b: String, limit: Int) -> Bool {
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= limit else { return false }
        if x == y { return true }
        var previous = Array(0...y.count)
        for i in 1...max(1, x.count) where !x.isEmpty {
            var current = [i] + Array(repeating: 0, count: y.count)
            var best = current[0]
            for j in stride(from: 1, through: y.count, by: 1) {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                best = min(best, current[j])
            }
            if best > limit { return false }
            previous = current
        }
        return previous[y.count] <= limit
    }
}
