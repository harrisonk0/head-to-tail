import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct LiteConnection {
    var host = ""
    var port = ""
    var username = ""
    var password = ""
    var login = "key"
    var key = ""
    var passphrase = ""
    var share = ""
    var domain = ""

    func request(_ action: String, smb: Bool = false) -> LiteRequest? {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = name.hasPrefix("[") && name.hasSuffix("]") ? String(name.dropFirst().dropLast()) : name
        guard !address.isEmpty, !address.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let defaultPort: UInt16 = smb ? 445 : 22
        guard let number = port.isEmpty ? defaultPort : UInt16(port), number > 0 else { return nil }
        if !smb, login == "tailssh", number != 22 { return nil }
        if !smb, login == "key", key.isEmpty { return nil }
        let endpoint = (address.contains(":") ? "[\(address)]" : address) + ":\(number)"
        return LiteRequest(action: action, address: endpoint, username: username, password: password,
            key: key, passphrase: passphrase, fingerprint: Self.fingerprint(for: endpoint),
            protocol: smb ? "smb" : login, share: share, domain: domain)
    }

    static func fingerprint(for address: String) -> String {
        UserDefaults.standard.string(forKey: "liteSSHHost:" + address.lowercased()) ?? ""
    }

    static func trust(_ fingerprint: String, address: String) {
        UserDefaults.standard.set(fingerprint, forKey: "liteSSHHost:" + address.lowercased())
    }
}

struct LiteConnectionFields: View {
    @Binding var connection: LiteConnection
    let smb: Bool
    @State private var importingKey = false
    @State private var keyError = ""

    var body: some View {
        TextField("Host or tailnet IP", text: $connection.host).h2tInput()
        if smb || connection.login != "tailssh" {
            TextField(smb ? "Port (445)" : "Port (22)", text: $connection.port).keyboardType(.numberPad)
        }
        TextField("Username", text: $connection.username).h2tInput()
        if smb {
            TextField("Share name", text: $connection.share).h2tInput()
            TextField("Domain (optional)", text: $connection.domain).h2tInput()
            SecureField("Password", text: $connection.password)
        } else {
            Picker("Authentication", selection: $connection.login) {
                Text("SSH key").tag("key")
                Text("Password").tag("password")
                Text("Tailscale SSH").tag("tailssh")
            }
            .onChange(of: connection.login) { if $0 == "tailssh" { connection.port = "" } }
            if connection.login == "password" { SecureField("Password", text: $connection.password) }
            if connection.login == "key" {
                Button(connection.key.isEmpty ? "Import private key" : "Replace private key") { importingKey = true }
                SecureField("Key passphrase (optional)", text: $connection.passphrase)
                if !keyError.isEmpty { Text(keyError).font(.footnote).foregroundStyle(.orange) }
            }
        }
        Color.clear.frame(height: 0).listRowInsets(EdgeInsets()).accessibilityHidden(true)
            .fileImporter(isPresented: $importingKey, allowedContentTypes: [.data]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size > 0, size <= 256 * 1024 else {
                        throw LiteBridge.Failure(message: "Choose a private key file smaller than 256 KB.")
                    }
                    connection.key = try String(contentsOf: url, encoding: .utf8)
                    keyError = ""
                } catch { keyError = error.localizedDescription }
            }
    }
}

private struct LiteTrust: Identifiable {
    var id: String { request.address }
    var request: LiteRequest
    let fingerprint: String
}

struct LiteFiles: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var connection: LiteConnection
    @State private var protocolName = "sftp"
    @State private var folder = "/"
    @State private var files: [LiteFile]?
    @State private var busy = false
    @State private var error = ""
    @State private var importing = false
    @State private var downloaded: LiteDownload?
    @State private var exporting = false
    @State private var trust: LiteTrust?
    @State private var showingTrust = false

    init(vpn: H2TVPNController, host: String = "") {
        self.vpn = vpn
        _connection = State(initialValue: LiteConnection(host: host))
    }

    var body: some View {
        List {
            if let files {
                Section {
                    PocktermPathBar(path: folder, busy: busy)
                    if folder != "/" {
                        Button { list(parent) } label: { Label("..", systemImage: "arrow.up.left") }
                            .disabled(busy)
                    }
                    if files.isEmpty { Text("Folder is empty").foregroundStyle(.secondary) }
                    ForEach(files) { file in
                        if file.directory {
                            Button {
                                if let path = child(file.name) { list(path) }
                            } label: {
                                PocktermRemoteFileRow(file: file).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        } else {
                            Menu {
                                Button { download(file) } label: {
                                    Label("Preview or download", systemImage: "square.and.arrow.down")
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    PocktermRemoteFileRow(file: file)
                                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                                        .frame(width: 36, height: 36)
                                }.foregroundStyle(.primary)
                            }.buttonStyle(.plain)
                        }
                    }.disabled(busy)
                }
            } else {
                Section("Remote server") {
                    Picker("Protocol", selection: $protocolName) {
                        Text("SFTP").tag("sftp")
                        Text("SMB").tag("smb")
                    }.onChange(of: protocolName) { _ in connection.port = "" }
                    LiteConnectionFields(connection: $connection, smb: protocolName == "smb")
                    if protocolName == "sftp" {
                        TextField("Start folder", text: $folder).h2tInput()
                    }
                    Button("Open files") { list(protocolName == "smb" ? "/" : folder) }
                        .disabled(!vpn.running || busy || connection.request("list", smb: protocolName == "smb") == nil)
                }
            }
            if busy { ProgressView("Working…") }
            if !vpn.running { Text("Connect to Headscale to open remote files.").foregroundStyle(.secondary) }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
        }
        .navigationTitle("Files")
        .toolbar {
            if files != nil {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("Refresh folder") { list(folder) }
                        Button("Close share") { files = nil; folder = "/" }
                    } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Folder actions") }
                    .disabled(busy)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if files != nil {
                Button { importing = true } label: {
                    Label("Upload", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(Color.accentColor, in: Capsule())
                        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                }.buttonStyle(.plain).padding(.bottom, 8).disabled(busy)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do {
                let selected = try result.get()
                guard let path = child(selected.lastPathComponent),
                      var request = connection.request("upload", smb: protocolName == "smb") else { return }
                request.path = path
                request.local = selected.path
                run(request, imported: selected)
            } catch { self.error = error.localizedDescription }
        }
        .sheet(item: $downloaded, onDismiss: { exporting = false }) { file in
            H2TNavigation {
                VStack {
                    LiteQuickLook(url: file.url)
                    Button("Save to Files") { exporting = true }.padding()
                }
                .navigationTitle(file.url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { downloaded = nil } } }
                .sheet(isPresented: $exporting) {
                    LiteDocumentExport(url: file.url) { exporting = false }
                }
            }
        }
        .confirmationDialog("Verify SSH host key", isPresented: $showingTrust, titleVisibility: .visible) {
            Button("Trust and retry") {
                guard let trust else { return }
                LiteConnection.trust(trust.fingerprint, address: trust.request.address)
                var request = trust.request
                request.fingerprint = trust.fingerprint
                run(request)
            }
        } message: {
            Text((trust?.fingerprint ?? "") + "\nCompare this fingerprint with the server before continuing.")
        }
    }

    private var parent: String {
        let path = (folder as NSString).deletingLastPathComponent
        return path.isEmpty ? "/" : path
    }

    private func child(_ name: String) -> String? {
        guard name != ".", name != "..", !name.isEmpty, !name.contains("/"), !name.contains("\\") else { return nil }
        if folder.isEmpty { return name }
        return folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    private func download(_ file: LiteFile) {
        guard let path = child(file.name),
              var request = connection.request("download", smb: protocolName == "smb") else { return }
        request.path = path
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            request.local = root.appendingPathComponent(file.name).path
            run(request)
        } catch { self.error = error.localizedDescription }
    }

    private func list(_ path: String) {
        guard var request = connection.request("list", smb: protocolName == "smb") else { return }
        request.path = path
        run(request)
    }

    private func run(_ request: LiteRequest, imported: URL? = nil) {
        guard !busy else { return }
        busy = true
        error = ""
        Task {
            let access = imported?.startAccessingSecurityScopedResource() ?? false
            defer { busy = false; if access { imported?.stopAccessingSecurityScopedResource() } }
            let reply = await LiteBridge.command(request)
            if !reply.fingerprint.isEmpty, request.fingerprint.isEmpty, request.action == "list" {
                trust = LiteTrust(request: request, fingerprint: reply.fingerprint)
                showingTrust = true
                return
            }
            guard reply.error.isEmpty else {
                if request.action == "download" {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: request.local).deletingLastPathComponent())
                }
                error = reply.error
                return
            }
            switch request.action {
            case "list":
                folder = request.path
                files = (reply.files ?? []).sorted {
                    if $0.directory != $1.directory { return $0.directory }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            case "download": downloaded = LiteDownload(url: URL(fileURLWithPath: request.local))
            case "upload": listAfterUpload()
            default: break
            }
        }
    }

    private func listAfterUpload() {
        Task { @MainActor in list(folder) }
    }
}

private final class LiteDownload: Identifiable {
    let url: URL
    init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct LiteQuickLook: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Source { Source(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

private struct LiteDocumentExport: UIViewControllerRepresentable {
    let url: URL
    let finished: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finished: finished) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finished: () -> Void
        init(finished: @escaping () -> Void) { self.finished = finished }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finished() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finished() }
    }
}

// Adapted from Pockterm’s RemoteFileRow and FilesBrowserView (Apache-2.0).
// Lite supplies its own client and file model for SFTP and SMB.
struct PocktermRemoteFileRow: View {
    let file: LiteFile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(file.directory ? Color.accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1)
                Text(subtitle)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if file.directory {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private var icon: String {
        file.directory ? "folder.fill" : "doc"
    }

    private var subtitle: String {
        file.directory ? "Folder" : byteSize
    }

    private var byteSize: String {
        ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
    }
}

private struct PocktermPathBar: View {
    let path: String
    let busy: Bool

    var body: some View {
        HStack {
            Image(systemName: "folder")
            Text(path).lineLimit(1).truncationMode(.head)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
        }
        .font(.system(.footnote, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
    }
}
