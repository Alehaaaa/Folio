import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Settings › Sync › Your Devices: one switch for syncing everything, and
/// where devices meet: Folio's own store (pair by sync code) or a WebDAV server.
struct FolioCloudSyncSection: View {
    @Environment(FolioCloudSync.self) private var sync
    @State private var joining = false
    @State private var typedCode = ""
    @State private var badCode = false
    @State private var copied = false
    @State private var settingUpWebDAV = false

    var body: some View {
        Section {
            Toggle("Sync My Devices", isOn: Binding(
                get: { sync.isEnabled },
                set: { sync.isEnabled = $0 }
            ))
            if sync.isEnabled {
                Picker("Sync Through", selection: Binding(
                    get: { sync.backend },
                    set: { next in
                        if next == .folio { sync.useFolioServer() } else { settingUpWebDAV = true }
                    }
                )) {
                    Text("Folio").tag(FolioCloudSync.Backend.folio)
                    Text("WebDAV").tag(FolioCloudSync.Backend.webdav)
                }
                if sync.backend == .folio {
                    Button { copyCode() } label: {
                        LabeledContent("Sync Code") {
                            Text(copied ? "Copied" : CloudSyncMerge.display(sync.code))
                                .font(copied ? .body : .body.monospaced())
                                .foregroundStyle(FolioTheme.muted)
                        }
                    }
                    .tint(.primary)
                    Button("Pair with Another Device", systemImage: "link") {
                        typedCode = ""
                        joining = true
                    }
                    .folioFormButton()
                } else {
                    Button { settingUpWebDAV = true } label: {
                        LabeledContent("Server") {
                            Text(FolioWebDAV.baseURL(sync.webdavAddress)?.host ?? "Not set")
                                .foregroundStyle(FolioTheme.muted)
                                .lineLimit(1)
                        }
                    }
                    .tint(.primary)
                }
                Button { Task { await sync.syncNow() } } label: {
                    LabeledContent("Status") {
                        Text(status)
                            .foregroundStyle(sync.lastError == nil ? FolioTheme.muted : FolioTheme.caution)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .tint(.primary)
                .disabled(sync.syncing)
            }
        } header: {
            Text("Your Devices")
        } footer: {
            Text(footer)
        }
        .folioRow()
        .sheet(isPresented: $settingUpWebDAV) { FolioWebDAVSetup() }
        .alert("Pair with Another Device", isPresented: $joining) {
            TextField("XXXX-XXXX-XXXX-XXXX", text: $typedCode)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
            Button("Paste") {
                typedCode = pasteboardString() ?? typedCode
                join()
            }
            Button("Pair") { join() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the sync code shown on your other device.")
        }
        .alert("That isn't a sync code", isPresented: $badCode) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("A sync code has 16 letters and numbers, like ABCD-EFGH-JKLM-NPQR.")
        }
    }

    private var footer: String {
        guard sync.isEnabled else {
            return "Keeps your library and each book's file, progress, details, collections, Home nook and settings the same on your Mac, iPhone and iPad."
        }
        if sync.backend == .webdav {
            return "Everything, each book's file included, is kept in a Folio folder on your server (Nextcloud, a NAS, Koofr…), so your devices don't need to be open at the same time."
        }
        return "Enter this code on your other device. No account needed. A book added on one device comes to the others as the same file, sent by the device that has it."
    }

    private var status: String {
        if sync.syncing && sync.lastSync == nil { return "Syncing…" }
        if let error = sync.lastError { return error }
        guard sync.lastSync != nil else { return "Not synced yet" }
        if let peer = sync.peers.first {
            let others = sync.peers.count > 1 ? " +\(sync.peers.count - 1)" : ""
            return "Synced with \(peer.name)\(others)"
        }
        return "Waiting for another device"
    }

    private func join() {
        if !sync.join(typedCode) { badCode = true }
    }

    private func copyCode() {
        let text = CloudSyncMerge.display(sync.code)
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }

    private func pasteboardString() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        NSPasteboard.general.string(forType: .string)
        #endif
    }
}

extension View {
    /// Runs Folio Sync for the app: at launch, on returning to the app, and
    /// as the app leaves the screen.
    func folioCloudSync() -> some View { modifier(FolioCloudSyncLifecycle()) }

    /// Keeps Folio Sync from moving a book's position while it is open here.
    func folioSyncReader(_ id: UUID) -> some View {
        onAppear { FolioCloudSync.shared.readerOpened(id) }
            .onDisappear { FolioCloudSync.shared.readerClosed(id) }
    }
}

private struct FolioCloudSyncLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .task {
                FolioSyncedStores.register()
                FolioCloudSync.shared.start()
                FolioKoboSync.shared.start()
            }
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active:
                    FolioCloudSync.shared.requestSync(after: 0)
                    FolioKoboSync.shared.requestSync(after: 2)
                case .background: pushBeforeSuspending()
                default: break
                }
            }
    }

    private func pushBeforeSuspending() {
        #if os(iOS)
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "Folio Sync") {
            UIApplication.shared.endBackgroundTask(task)
        }
        Task {
            await FolioCloudSync.shared.syncNow(automatic: true)
            UIApplication.shared.endBackgroundTask(task)
        }
        #else
        Task { await FolioCloudSync.shared.syncNow(automatic: true) }
        #endif
    }
}

/// Signs in to a WebDAV server and makes Folio Sync use it.
struct FolioWebDAVSetup: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = FolioCloudSync.shared.webdavAddress
    @State private var user = FolioCloudSync.shared.webdavUser
    @State private var password = ""
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            Text("WebDAV Server")
                .font(.title2.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.top, 22)
            form
            HStack {
                if connecting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { Task { await connect() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canConnect)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .folioClosesOnOutsideClick()
        #else
        NavigationStack {
            form
                .navigationTitle("WebDAV Server")
                .navigationBarTitleDisplayMode(.inline)
                .folioScreen()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if connecting {
                            ProgressView()
                        } else {
                            Button("Connect") { Task { await connect() } }.disabled(!canConnect)
                        }
                    }
                }
        }
        #endif
    }

    private var form: some View {
        Form {
            Section {
                TextField("Address", text: $address, prompt: Text("https://cloud.example.com/remote.php/dav/files/me/"))
                    .folioMacLabelsHidden()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
            } header: {
                Text("Address")
            } footer: {
                Text("Folio keeps everything in a Folio folder there, and book files you drop into it join your library. For Nextcloud, use an app password. For pCloud, use webdav.pcloud.com (ewebdav.pcloud.com for EU accounts).")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Sign In") {
                TextField("User Name", text: $user, prompt: Text("User name"))
                    .folioMacLabelsHidden()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                SecureField("Password", text: $password,
                            prompt: Text(FolioWebDAVKeychain.read() == nil ? "Password" : "Saved password"))
                    .folioMacLabelsHidden()
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(FolioTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .folioRow()
        .onSubmit { if canConnect { Task { await connect() } } }
    }

    private var canConnect: Bool { !connecting && FolioWebDAV.baseURL(address) != nil }

    private func connect() async {
        connecting = true
        error = nil
        defer { connecting = false }
        do {
            let typed = password.isEmpty ? (FolioWebDAVKeychain.read() ?? "") : password
            try await FolioCloudSync.shared.useWebDAV(address: address, user: user, password: typed)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
