import SwiftUI
import FoundationModels

/// "Recap So Far": Apple's on-device model summarizes the pages just before
/// the reader's place, to help pick a book back up. Nothing leaves the
/// device, and only text already read is given to the model, so the recap
/// can't spoil what comes next. Offered only where Apple Intelligence is on.
enum FolioRecap {
    static var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    /// Up to `limit` characters of the text read so far, ending at the reader's
    /// place: the current chapter up to `fraction`, then earlier chapters.
    nonisolated static func textRead(chapters: [URL], chapter: Int, fraction: Double, limit: Int = 9_000) -> String {
        guard chapters.indices.contains(chapter) else { return "" }
        var pieces: [String] = []
        var length = 0
        var index = chapter
        while index >= 0, length < limit {
            let html = (try? String(contentsOf: chapters[index], encoding: .utf8)) ?? ""
            var text = plain(html)
            if index == chapter {
                text = String(text.prefix(Int(Double(text.count) * min(max(fraction, 0), 1))))
            }
            if !text.isEmpty {
                pieces.insert(text, at: 0)
                length += text.count
            }
            index -= 1
        }
        return String(pieces.joined(separator: "\n\n").suffix(limit))
    }

    private nonisolated static func plain(_ html: String) -> String {
        var text = html
        // The head, scripts and styles hold no story text.
        for pattern in [#"(?is)<head\b.*?</head>"#, #"(?is)<script\b.*?</script>"#, #"(?is)<style\b.*?</style>"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)</p>|<br\s*/?>|</h[1-6]>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        text = text.decodingHTMLEntities
        text = text.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s*\n\s*"#, with: "\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct FolioRecapView: View {
    let title: String
    let author: String
    let chapters: [URL]
    let chapter: Int
    let fraction: Double

    @Environment(\.dismiss) private var dismiss
    @State private var recap = ""
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let failure {
                        Text(failure).foregroundStyle(FolioTheme.muted)
                    } else if recap.isEmpty {
                        ProgressView("Remembering what you read…")
                            .frame(maxWidth: .infinity, minHeight: 130)
                    } else {
                        Text(recap).textSelection(.enabled)
                        Text("Written on this device from the pages you've read.")
                            .font(.footnote)
                            .foregroundStyle(FolioTheme.muted)
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Recap So Far")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.folioGlassPill()
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        let chapters = chapters, chapter = chapter, fraction = fraction
        let passage = await Task.detached(priority: .userInitiated) {
            FolioRecap.textRead(chapters: chapters, chapter: chapter, fraction: fraction)
        }.value
        guard passage.count > 200 else {
            failure = "Read a little further first: there isn't enough text before this page for a recap."
            return
        }
        let session = LanguageModelSession(instructions: """
            You help a reader pick a book back up. Summarize the passage they have already read: \
            who is involved and what has happened, most recent events last. Use only the passage; \
            never guess at what comes next. Write 4 to 6 short sentences in the passage's own language.
            """)
        do {
            let response = try await session.respond(to: "\(title) by \(author)\n\nThe pages read most recently:\n\n\(passage)")
            recap = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if recap.isEmpty { failure = "No recap came back. Try again in a moment." }
        } catch {
            FolioLog.log("Recap failed: \(error)", "recap")
            failure = "A recap couldn't be written for this passage."
        }
    }
}
