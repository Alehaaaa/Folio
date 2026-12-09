import SwiftUI
import UniformTypeIdentifiers

/// Settings › Sync › Kobo: your Kobo server's address, and connecting the
/// Kobo itself to it by editing its settings file over USB.
struct FolioKoboSection: View {
    @Environment(FolioKoboSync.self) private var kobo
    @State private var editingAddress = false
    @State private var typed = ""
    @State private var pickingDrive = false
    @State private var connecting = true
    @State private var driveMessage: String?

    var body: some View {
        Section {
            Button {
                typed = kobo.address
                editingAddress = true
            } label: {
                LabeledContent("Kobo") {
                    Text(kobo.isConfigured ? status : "Off")
                        .foregroundStyle(kobo.lastError == nil ? FolioTheme.muted : FolioTheme.caution)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(1)
                }
            }
            .tint(.primary)
            if kobo.isConfigured {
                Button("Connect Kobo", systemImage: "cable.connector") { chooseDrive(connect: true) }
                    .folioFormButton()
                Button("Disconnect Kobo", systemImage: "cable.connector.slash") { chooseDrive(connect: false) }
                    .folioFormButton()
                Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await kobo.syncNow() } }
                    .folioFormButton()
                    .disabled(kobo.syncing)
            }
        } header: {
            Text("Kobo")
        } footer: {
            Text(kobo.isConfigured
                 ? "Plug the Kobo in by USB, tap Connect Kobo and choose the Kobo drive (KOBOeReader). Then send books with Send to Kobo in a book's menu; progress syncs both ways. Disconnect Kobo puts it back on Kobo's own servers."
                 : "Tap Kobo and paste your Kobo server's address to sync books and progress with a Kobo.")
        }
        .folioRow()
        .alert("Kobo Server", isPresented: $editingAddress) {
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
            Text("The address of your Folio Kobo server.")
        }
        .fileImporter(isPresented: $pickingDrive, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { driveMessage = FolioKoboDevice.apply(drive: url, connect: connecting) }
        }
        .alert("Kobo", isPresented: Binding(get: { driveMessage != nil }, set: { if !$0 { driveMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(driveMessage ?? "")
        }
    }

    private var status: String {
        if kobo.syncing && kobo.lastSync == nil { return "Syncing…" }
        if let error = kobo.lastError { return error }
        guard kobo.lastSync != nil else { return "On" }
        return kobo.booksOnKobo == 1 ? "1 book" : "\(kobo.booksOnKobo) books"
    }

    /// On the Mac a plugged-in Kobo is found by itself; otherwise pick its drive.
    private func chooseDrive(connect: Bool) {
        connecting = connect
        if let drive = FolioKoboDevice.mountedDrive() {
            driveMessage = FolioKoboDevice.apply(drive: drive, connect: connect)
        } else {
            pickingDrive = true
        }
    }
}

/// The Kobo as a USB drive: points its sync at your server or back at Kobo's.
@MainActor
enum FolioKoboDevice {
    /// A Kobo mounted on this Mac, when the app can reach it without asking.
    static func mountedDrive() -> URL? {
        #if os(macOS)
        let volumes = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: nil)) ?? []
        return volumes.first { FileManager.default.isReadableFile(atPath: $0.appendingPathComponent(KoboConf.path).path) }
        #else
        return nil
        #endif
    }

    static func apply(drive: URL, connect: Bool) -> String {
        let scoped = drive.startAccessingSecurityScopedResource()
        defer { if scoped { drive.stopAccessingSecurityScopedResource() } }
        let file = drive.appendingPathComponent(KoboConf.path)
        guard let data = try? Data(contentsOf: file) else {
            return "That isn't a Kobo. Plug the Kobo in by USB, tap Connect on its screen, and choose its drive (usually KOBOeReader)."
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let endpoint = connect ? FolioKoboSync.shared.address.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if KoboConf.endpoint(in: text) == endpoint {
            return connect ? "This Kobo is already connected to Folio. Eject it, then tap Sync on the Kobo."
                           : "This Kobo already syncs with Kobo's own servers."
        }
        // A copy of the Kobo's own settings, in case it's ever needed.
        let backup = file.deletingLastPathComponent().appendingPathComponent("Kobo eReader.conf.folio-backup")
        if !FileManager.default.fileExists(atPath: backup.path) { try? data.write(to: backup) }
        do {
            try Data(KoboConf.patched(text, endpoint: endpoint).utf8).write(to: file)
        } catch {
            return "Couldn't change the Kobo's settings: \(error.localizedDescription)"
        }
        if connect { FolioKoboSync.shared.requestSync(after: 0) }
        return connect
            ? "Kobo connected. Eject it, then tap Sync on the Kobo: the books you send with Send to Kobo show up in its library."
            : "The Kobo syncs with Kobo's own servers again. Eject it, then tap Sync on the Kobo."
    }
}
