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
        let devices: [H2TDevice]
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
            guard let status: LiteStatus = try? LiteBridge.decode(H2TStatusJSON()), token == epoch else { return }
            registrationURL = status.authURL
            running = status.state == "connected"
            switch status.state {
            case "connected":
                state = "Connected"
                connectedIP = status.ips?.first ?? ""
            case "error":
                state = "Connection failed"
                error = status.error ?? "Unknown engine error."
            default:
                state = registrationURL == nil ? "Connecting…" : "Waiting for approval"
            }
            if running, let result = try? await Self.manage("status"), token == epoch, result.ok, let snapshot = result.snapshot {
                devices = snapshot.devices
                hostname = snapshot.hostname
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
    @AppStorage("headscaleControlURL") private var server = ""
    @AppStorage("headscaleNodeName") private var name = "head-to-tail-lite"
    @State private var selectedTab = "home"

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                H2TNavigation {
                    List {
                        Section {
                            Label(vpn.state, systemImage: vpn.running ? "checkmark.shield.fill" : "shield")
                                .font(.title2.bold()).foregroundStyle(vpn.running ? H2TStyle.mint : .secondary)
                            if !vpn.connectedIP.isEmpty { Text(vpn.connectedIP).font(.system(.body, design: .monospaced)) }
                            if let url = vpn.registrationURL { Link("Approve this device", destination: url) }
                            if vpn.active {
                                Button("Disconnect", role: .destructive) { vpn.disconnect() }.disabled(vpn.busy)
                            } else {
                                Button("Connect to Headscale") {
                                    if server.isEmpty { selectedTab = "settings" }
                                    else { vpn.connect(server: server, name: name) }
                                }.disabled(vpn.busy)
                            }
                            if !vpn.error.isEmpty { Text(vpn.error).foregroundStyle(.orange) }
                        } footer: {
                            Text("The tailnet connection is available to Head to Tail Lite’s tools.")
                        }
                        Section("Tools") {
                            NavigationLink("Browser") { LiteBrowser(vpn: vpn) }
                            NavigationLink("Files") { LiteFiles(vpn: vpn) }
                            NavigationLink("SSH terminal") { LiteTerminal(vpn: vpn) }
                            NavigationLink("Remote desktop") { LiteDesktop(vpn: vpn) }
                        }
                        H2TPinnedDevices(vpn: vpn)
                    }
                    .navigationTitle("Head to Tail Lite")
                }.tabItem { Label("Home", systemImage: "house.fill") }.tag("home")
                H2TNavigation { H2TDevicesView(vpn: vpn) }
                    .tabItem { Label("Devices", systemImage: "desktopcomputer") }.tag("devices")
                if admin.enabled {
                    H2TNavigation { H2TAdminOverviewView() }
                        .tabItem { Label("Admin", systemImage: "person.badge.key.fill") }.tag("admin")
                }
                H2TNavigation {
                    Form {
                        Section("Headscale") {
                            TextField("HTTPS server URL", text: $server).h2tInput(url: true).disabled(vpn.active)
                            TextField("Device name", text: $name).h2tInput()
                            if vpn.running { Button("Rename this device") { vpn.rename(name) } }
                        }
                        Section("Administration") {
                            NavigationLink(admin.enabled ? "Administrator connection" : "Add administrator access") {
                                H2TAdminAccessView()
                            }
                        }
                    }.navigationTitle("Settings")
                }.tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag("settings")
            }
            .environmentObject(admin)
            .tint(H2TStyle.mint)
            .onChange(of: admin.enabled) { if !$0 && selectedTab == "admin" { selectedTab = "settings" } }
            .onAppear { admin.refresh() }
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                if phase == .active { vpn.refreshDevices(); admin.refresh() }
            }
        }
    }
}
