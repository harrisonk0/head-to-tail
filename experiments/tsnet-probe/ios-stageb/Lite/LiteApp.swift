import Combine
import Foundation
import SwiftUI

struct LiteRequest: Codable {
    var action: String
    var address = ""
    var username = ""
    var password = ""
    var key = ""
    var passphrase = ""
    var fingerprint = ""
    var `protocol` = ""
    var share = ""
    var domain = ""
    var path = ""
    var local = ""
    var exitID = ""
    var id: UInt64 = 0
    var width = 0
    var height = 0
}

struct LiteFile: Codable, Identifiable {
    var id: String { name }
    let name: String
    let directory: Bool
    let size: Int64
    enum CodingKeys: String, CodingKey { case name = "Name", directory = "Directory", size = "Size" }
}

struct LiteReply: Decodable {
    var error = ""
    var fingerprint = ""
    var password = ""
    var output = ""
    var port: UInt16 = 0
    var id: UInt64 = 0
    var ended = false
    var files: [LiteFile]?
    enum CodingKeys: String, CodingKey {
        case error = "Error", fingerprint = "Fingerprint", password = "Password", output = "Output"
        case port = "Port", id = "ID", ended = "Ended", files = "Files"
    }
}

enum LiteBridge {
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    static func decode<T: Decodable>(_ result: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let result else { throw Failure(message: "Engine response unavailable.") }
        defer { H2TFreeCString(result) }
        return try JSONDecoder().decode(T.self, from: Data(String(cString: result).utf8))
    }

    static func command(_ request: LiteRequest) async -> LiteReply {
        await Task.detached(priority: .userInitiated) {
            do {
                let raw = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                return try raw.withCString { try decode(H2TLiteCommand(UnsafeMutablePointer(mutating: $0))) }
            } catch {
                return LiteReply(error: error.localizedDescription)
            }
        }.value
    }

    static func input(_ data: Data, id: UInt64) {
        data.withUnsafeBytes { raw in
            H2TLiteSSHInput(id, UnsafeMutableRawPointer(mutating: raw.baseAddress), Int32(raw.count))
        }
    }
}

private struct LiteStatus: Decodable {
    var state: String
    var error: String?
    var ips: [String]?
    var authURL: URL?
}

private struct LiteManagement: Decodable {
    struct PeerSnapshot: Decodable {
        let devices: [H2TDevice]?
        let hostname: String
    }
    struct Ping: Decodable {
        let latencyMS: Double
        let path: String
        let derp: String?
    }
    let ok: Bool
    let error: String?
    let snapshot: PeerSnapshot?
    let ping: Ping?
}

@MainActor
final class H2TVPNController: ObservableObject {
    @Published private(set) var state = "Disconnected"
    @Published private(set) var active = false
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var connectedIP = ""
    @Published private(set) var hostname = ""
    @Published private(set) var devices: [H2TDevice] = []
    @Published private(set) var registrationURL: URL?
    @Published private(set) var pingBusy: Set<String> = []
    @Published private(set) var pingResults: [String: String] = [:]
    @Published private(set) var bookmarkScope = ""
    var registrationUsesAlias: Bool {
        guard let url = registrationURL, let configured = URL(string: bookmarkScope) else { return false }
        return url.host?.lowercased() != configured.host?.lowercased() || url.port != configured.port
    }
    var connectionScope: String {
        if active, !bookmarkScope.isEmpty { return bookmarkScope }
        return (UserDefaults.standard.string(forKey: "headscaleControlURL") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    private var attemptStarted = Date.distantPast
    @Published var error = ""
    private var refreshInFlight = false
    private var epoch = UUID()

    func connect(server: String, name: String) {
        guard !active, !busy else { return }
        guard let url = URLComponents(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil, ["", "/"].contains(url.path),
              let address = url.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
              let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            error = "Enter a valid HTTPS Headscale server URL."
            return
        }
        let scope = Data(address.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let directory = base.appendingPathComponent("LiteNodes", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
        let status = address.withCString { control in
            name.withCString { node in
                directory.path.withCString { state in
                    H2TLiteStart(UnsafeMutablePointer(mutating: control), UnsafeMutablePointer(mutating: node),
                                 UnsafeMutablePointer(mutating: state))
                }
            }
        }
        guard status == 0 else { error = "Could not start Headscale (\(status))."; return }
        epoch = UUID()
        bookmarkScope = address
        registrationURL = nil
        error = ""
        active = true
        state = "Connecting…"
        attemptStarted = Date()
        refreshDevices()
    }

    func disconnect() {
        guard active, !busy else { return }
        busy = true
        active = false
        running = false
        devices = []
        connectedIP = ""
        hostname = ""
        registrationURL = nil
        pingBusy.removeAll()
        pingResults.removeAll()
        epoch = UUID()
        error = ""
        state = "Disconnecting…"
        Task {
            await Task.detached { H2TLiteStop() }.value
            busy = false
            state = "Disconnected"
        }
    }

    private static func manage(_ action: String, _ value: String = "") async throws -> LiteManagement {
        try await Task.detached {
            let json = String(decoding: try JSONEncoder().encode(["action": action, "value": value]), as: UTF8.self)
            return try json.withCString { try LiteBridge.decode(H2TManageJSON(UnsafeMutablePointer(mutating: $0))) }
        }.value
    }

    func refreshDevices() {
        guard active, !refreshInFlight else { return }
        refreshInFlight = true
        let token = epoch
        Task {
            defer { refreshInFlight = false }
            let status = try? await Task.detached {
                try LiteBridge.decode(H2TLiteStatus()) as LiteStatus
            }.value
            guard let status, token == epoch else { return }
            if registrationURL != status.authURL { registrationURL = status.authURL }
            let live = status.state == "connected"
            if running != live { running = live }
            let nextState: String
            switch status.state {
            case "connected":
                nextState = "Connected"
                let ip = status.ips?.first ?? ""
                if connectedIP != ip { connectedIP = ip }
            case "error":
                nextState = "Connection failed"
                let message = status.error ?? "Unknown engine error."
                if error != message { error = message }
            default:
                if registrationURL != nil {
                    nextState = "Waiting for approval"
                } else if Date().timeIntervalSince(attemptStarted) > 25 {
                    nextState = "Still waiting for Headscale"
                } else {
                    nextState = "Connecting…"
                }
            }
            if state != nextState { state = nextState }
            if !live, !devices.isEmpty { devices = [] }
            if live, let result = try? await Self.manage("status"), token == epoch, result.ok,
               let snapshot = result.snapshot, let peers = snapshot.devices {
                if devices != peers { devices = peers }
                if hostname != snapshot.hostname { hostname = snapshot.hostname }
            }
        }
    }

    func ping(_ device: H2TDevice) {
        guard running, let ip = device.ips.first, pingBusy.insert(device.id).inserted else { return }
        let token = epoch
        Task {
            let result = try? await Self.manage("ping", ip)
            guard token == epoch else { return }
            pingBusy.remove(device.id)
            if let ping = result?.ping {
                pingResults[device.id] = String(format: "%.1f ms", ping.latencyMS) + " · " + ping.path + (ping.derp.map { " · " + $0 } ?? "")
            } else { pingResults[device.id] = result?.error ?? "No reply." }
        }
    }

    func rename(_ name: String) {
        guard running else { return }
        Task {
            let result = try? await Self.manage("rename", name)
            if result?.ok == true { refreshDevices() }
            else { error = result?.error ?? "Could not rename this device." }
        }
    }
}

@main
struct HeadToTailLiteApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var vpn = H2TVPNController()
    @StateObject private var admin = H2TAdminStore()
    @StateObject private var presets = LitePresets()
    @AppStorage("headscaleControlURL") private var server = ""
    @AppStorage("headscaleNodeName") private var name = "head-to-tail-lite"
    @State private var selectedTab = "home"
    @Environment(\.openURL) private var openURL
    @State private var showApprovalHost = false

    private var versionFooter: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let version, let build else { return "Head to Tail Lite" }
        return "Head to Tail Lite \(version) (build \(build))"
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                H2TNavigation {
                    List {
                        Section {
                            H2TConnectionHeading(state: vpn.state,
                                detail: vpn.connectedIP.isEmpty ? "Headscale · In-app connection" : "Tailnet IP: " + vpn.connectedIP,
                                connected: vpn.running, attention: !vpn.error.isEmpty)
                                .padding(.vertical, 6)
                            if let url = vpn.registrationURL {
                                if vpn.registrationUsesAlias {
                                    Button("Approve this device") { showApprovalHost = true }
                                } else {
                                    Link("Approve this device", destination: url)
                                }
                            }
                            if vpn.active {
                                Button("Disconnect") { vpn.disconnect() }.disabled(vpn.busy)
                            } else {
                                Button(server.isEmpty ? "Set up Headscale" : "Connect to Headscale") {
                                    if server.isEmpty { selectedTab = "settings" }
                                    else { vpn.connect(server: server, name: name) }
                                }.disabled(vpn.busy)
                            }
                            if !vpn.error.isEmpty { H2TInlineIssue(message: vpn.error) }
                        } footer: {
                            Text("Only tools inside Head to Tail Lite use this connection. Other apps keep using your usual network.")
                        }
                        Section("Tools") {
                            NavigationLink { LiteBrowser(vpn: vpn) } label: { Label("Browser", systemImage: "globe") }
                            NavigationLink { LiteFiles(vpn: vpn) } label: { Label("Files", systemImage: "folder") }
                            NavigationLink { LiteTerminal(vpn: vpn) } label: { Label("SSH terminal", systemImage: "terminal") }
                            NavigationLink { LiteDesktop(vpn: vpn) } label: { Label("Remote desktop", systemImage: "desktopcomputer") }
                        }
                        Section("Recent connections") {
                            let recent = presets.recent(in: vpn.connectionScope)
                            if recent.isEmpty { Text("Your successful connections will appear here.").foregroundStyle(.secondary) }
                            ForEach(recent) { LitePresetRow(vpn: vpn, preset: $0) }
                        }
                        Section("Saved services") {
                            let saved = presets.saved(in: vpn.connectionScope)
                            if saved.isEmpty { Text("Use Save as Service while connected to keep a shortcut here.").foregroundStyle(.secondary) }
                            ForEach(saved) { LitePresetRow(vpn: vpn, preset: $0) }
                        }
                        if !presets.error.isEmpty { H2TInlineIssue(message: presets.error) }
                        H2TPinnedDevices(vpn: vpn)
                    }
                    .navigationTitle("Head to Tail Lite")
                }.tabItem { Label("Home", systemImage: "house.fill") }.tag("home")
                H2TNavigation { H2TDevicesView(vpn: vpn) }
                    .tabItem { Label("Devices", systemImage: "desktopcomputer") }.tag("devices")
                H2TNavigation { H2TAdminDestination() }
                    .tabItem { Label("Admin", systemImage: "person.badge.key.fill") }.tag("admin")
                H2TNavigation {
                    Form {
                        Section("Headscale") {
                            TextField("HTTPS server URL", text: $server).h2tInput(url: true).disabled(vpn.active)
                            TextField("Device name", text: $name).h2tInput()
                            if vpn.running { Button("Rename this device") { vpn.rename(name) } }
                        }
                        Section {
                            NavigationLink(admin.enabled ? "Administrator connection" : "Add administrator access") {
                                H2TAdminAccessView()
                            }
                        } header: {
                            Text("Administration")
                        } footer: {
                            Text(versionFooter)
                        }
                    }.navigationTitle("Settings")
                }.tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag("settings")
            }
            .h2tPlatformTabs()
            .environmentObject(admin)
            .environmentObject(presets)
            .onChange(of: phase) { if $0 == .active { presets.reload() } }
            .alert("Open the Headscale approval page?", isPresented: $showApprovalHost) {
                Button("Continue") { if let url = vpn.registrationURL { openURL(url) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Headscale sent the approval page at \(vpn.registrationURL?.host ?? ""). Continue if you recognise that server.")
            }
            .tint(H2TStyle.mint)
            .onAppear { admin.refresh() }
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                if phase == .active { vpn.refreshDevices(); admin.refresh() }
            }
        }
    }
}
