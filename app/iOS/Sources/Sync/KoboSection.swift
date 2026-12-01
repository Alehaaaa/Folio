import SwiftUI

/// Settings › Sync › Kobo: the address of your Folio Kobo Worker.
struct FolioKoboSection: View {
    @State private var kobo = FolioKoboSync.shared
    @State private var typed = ""
    @State private var editing = false

    var body: some View {
        Section {
            Button {
                typed = kobo.address
                editing = true
            } label: {
                LabeledContent("Kobo") {
                    Text(kobo.isConfigured ? (kobo.endpoint?.origin.host ?? "On") : "Off")
                        .foregroundStyle(FolioTheme.muted)
                        .lineLimit(1)
                }
            }
            .tint(.primary)
            if kobo.isConfigured {
                Button { Task { await kobo.syncNow() } } label: {
                    LabeledContent("Status") {
                        Text(status)
                            .foregroundStyle(kobo.lastError == nil ? FolioTheme.muted : FolioTheme.caution)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .tint(.primary)
                .disabled(kobo.syncing)
            }
        } footer: {
            Text(kobo.isConfigured
                 ? "Books in your Kobo collection go to your Kobo, and progress syncs both ways."
                 : "Sync books and progress with a Kobo through your own free server. Set it up with server/kobo/setup.sh in the Folio repository.")
        }
        .folioRow()
        .alert("Kobo", isPresented: $editing) {
            TextField("https://…workers.dev/kobo/…", text: $typed)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            Button("Save") { kobo.address = typed.trimmingCharacters(in: .whitespacesAndNewlines) }
            if kobo.isConfigured {
                Button("Turn Off", role: .destructive) { kobo.address = "" }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paste the address setup.sh printed.")
        }
    }

    private var status: String {
        if kobo.syncing && kobo.lastSync == nil { return "Syncing…" }
        if let error = kobo.lastError { return error }
        guard kobo.lastSync != nil else { return "Not synced yet" }
        return kobo.booksOnKobo == 1 ? "1 book on your Kobo" : "\(kobo.booksOnKobo) books on your Kobo"
    }
}
