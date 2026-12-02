import SwiftUI
import Combine
import Charts
#if os(macOS)
import AppKit
#else
import UIKit
import NetworkExtension
#endif

enum H2TConfig {
    static let defaultControlURL = ""
    static let group = (Bundle.main.object(forInfoDictionaryKey: "H2TAppGroup") as? String ?? "group.dev.headtotail.ios")
    static var extensionID: String { (Bundle.main.bundleIdentifier ?? "dev.headtotail.ios") + ".PacketTunnel" }
}

struct H2TDevice: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let dnsName: String
    let ips: [String]
    let os: String
    let online: Bool
    let exitNodeOption: Bool
    let exitNode: Bool
    let selfDevice: Bool
    let rxBytes: Int64
    let txBytes: Int64
    let relay: String
    let directAddress: String

    enum CodingKeys: String, CodingKey {
        case id, name, dnsName, ips, os, online, exitNodeOption, exitNode, rxBytes, txBytes, relay, directAddress
        case selfDevice = "self"
    }

    var title: String { name.isEmpty ? (dnsName.isEmpty ? id : dnsName) : name }
    var address: String { ips.first ?? "No address" }
    var symbol: String {
        let platform = os.lowercased()
        if platform.contains("ios") || platform.contains("android") { return "iphone" }
        if platform.contains("mac") { return "laptopcomputer" }
        if platform.contains("windows") { return "desktopcomputer" }
        if platform.contains("linux") { return "server.rack" }
        return "network"
    }
}

private struct H2TSnapshot: Decodable {
    let ok: Bool
    let error: String?
    let devices: [H2TDevice]?
    let exitNodeID: String?
    let hostname: String?
    let rxBytes: Int64?
    let txBytes: Int64?
    let dnsDomains: [String]?
    let dnsServers: [String]?
    let magicDNS: Bool?
}

struct H2TRateSample: Identifiable {
    let id = UUID()
    let timestamp: Date
    let download: Double
    let upload: Double
}

private struct H2TPing: Decodable {
    let ip: String
    let latencyMS: Double
    let path: String
    let derp: String?
}

private struct H2TReply: Decodable {
    let ok: Bool
    let error: String?
    let snapshot: H2TSnapshot?
    let ping: H2TPing?
}

#if !os(macOS) && !H2T_LITE
@MainActor
final class H2TVPNController: ObservableObject {
    static let shared = H2TVPNController()
    @Published var state = "Loading VPN profiles…"
    @Published var details = ""
    @Published var connectedIP = ""
    @Published var registrationURL: URL?
    @Published var busy = false
    @Published var active = false
    @Published var running = false
    @Published var devices: [H2TDevice] = []
    @Published var hostname = ""
    @Published var exitNodeID = ""
    @Published var managementError = ""
    @Published var managementBusy = false
    @Published var pingResults: [String: String] = [:]
    @Published var pingBusy: Set<String> = []
    @Published var rxBytes: Int64 = 0
    @Published var txBytes: Int64 = 0
    @Published var downloadBytesPerSecond: Int64 = 0
    @Published var uploadBytesPerSecond: Int64 = 0
    @Published var rateHistory: [H2TRateSample] = []
    @Published var dnsDomains: [String] = []
    @Published var dnsServers: [String] = []
    @Published private(set) var profileDocument: H2TProfileDocument?
    @Published private(set) var appliedProfile = ""
    @Published private(set) var profileReason = ""
    @Published private(set) var profileNetwork = ""
    @Published private(set) var appliedProfileRevision = ""
    @Published private(set) var profileStatus = ""
    @Published private(set) var profileExitUnavailable = false
    @Published private(set) var profileError = ""
    @Published var localJITEnabled = false
    @Published var localJITActive = false
    @Published var onDemandEnabled = false
    @Published var connectionPaused = false
    @Published var observedSSID = ""
    @Published var publicIP = ""
    @Published var publicIPError = ""
    @Published var publicIPBusy = false
    @Published var publicIPCheckedAt: Date?
    @Published var recoveryStatus = ""
    @Published var recoveryLastCheck = ""
    @Published var recoveryEvents: [String] = []
    @Published var recoveryCheckedAt: Date?
    @Published var diagnosticsRunning = false
    @Published var diagnosticResults: [H2TDiagnosticResult] = []
    @Published var diagnosticsCheckedAt: Date?
    @Published private(set) var recoveryNextCheck: Date?
    @Published private(set) var recoveryLastSuccess: Date?
    @Published private(set) var recoveryExitUnavailable = false
    var bookmarkScope: String {
        guard let raw = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?["controlURL"] as? String,
              var parts = URLComponents(string: raw), let host = parts.host else { return "" }
        parts.host = host.lowercased()
        parts.query = nil; parts.fragment = nil
        return parts.string?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
    }
    private var publicIPRequestedAt = Date.distantPast

    private var manager: NETunnelProviderManager?
    private var notification: NSObjectProtocol?
    private var refreshing = false
    private var lastStats: (date: Date, rx: Int64, tx: Int64)?

    init() {
        let defaults = UserDefaults(suiteName: H2TConfig.group)
        localJITEnabled = defaults?.bool(forKey: "localJITEnabled") ?? false
        connectionPaused = defaults?.bool(forKey: "connectionPaused") ?? false
        if let defaults { readProfiles(from: defaults) }
        notification = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateConnectionState() }
        }
        reloadProfile()
    }

    deinit {
        if let notification { NotificationCenter.default.removeObserver(notification) }
    }

    func reloadProfile() {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.state = "Cannot load VPN profiles"
                    self.details = error.localizedDescription
                    return
                }
                self.manager = managers?.first(where: {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == H2TConfig.extensionID
                })
                self.updateConnectionState()
                self.onDemandEnabled = self.manager?.isOnDemandEnabled ?? false
                if let manager = self.manager, !manager.isOnDemandEnabled, !self.connectionPaused, !self.busy {
                    // Upgrade existing VPN profiles without changing their Headscale identity.
                    self.enableOnDemand(manager)
                }
            }
        }
    }

    private func enableOnDemand(_ manager: NETunnelProviderManager) {
        let connect = NEOnDemandRuleConnect()
        connect.interfaceTypeMatch = .any
        manager.onDemandRules = [connect]
        manager.isOnDemandEnabled = true
        manager.isEnabled = true
        manager.saveToPreferences { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error { self.managementError = "VPN On Demand: " + error.localizedDescription }
                else {
                    self.onDemandEnabled = true
                    manager.loadFromPreferences { _ in }
                }
            }
        }
    }

    private func updateConnectionState() {
        guard let connection = manager?.connection else {
            active = false; running = false; state = "Not configured"; return
        }
        switch connection.status {
        case .connected: active = true; running = true; state = "Connected"
        case .connecting: active = true; running = false; state = "Connecting…"
        case .reasserting: active = true; running = true; state = "Recovering connection…"
        case .disconnecting: active = true; running = false; state = "Disconnecting…"
        case .disconnected: active = false; running = false; state = "Disconnected"
        case .invalid: active = false; running = false; state = "VPN configuration invalid"
        @unknown default: active = false; running = false; state = "Unknown VPN state"
        }
        if !running {
            devices = []
            exitNodeID = ""
            lastStats = nil
            rateHistory = []
            rxBytes = 0
            txBytes = 0
            downloadBytesPerSecond = 0
            uploadBytesPerSecond = 0
        }
    }

    func prepareForShortcut() async throws {
        guard !busy else { throw NSError(domain: "HeadToTail", code: 1, userInfo: [NSLocalizedDescriptionKey: "A VPN change is in progress."]) }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        manager = managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == H2TConfig.extensionID
        }
        updateConnectionState()
        refreshExtensionStatus()
    }

    func connect(controlURL: String, hostname: String, completion: ((Bool) -> Void)? = nil) {
        guard !busy else { completion?(false); return }
        guard let url = URL(string: controlURL),
              url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              (url.path.isEmpty || url.path == "/"),
              !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            details = "Enter an HTTPS Headscale base URL and a node name."
            completion?(false)
            return
        }
        busy = true
        details = "Saving VPN configuration…"
        let selected = manager ?? NETunnelProviderManager()
        let provider = NETunnelProviderProtocol()
        provider.providerBundleIdentifier = H2TConfig.extensionID
        provider.serverAddress = url.host ?? "Headscale"
        provider.providerConfiguration = [
            "controlURL": controlURL.trimmingCharacters(in: .whitespacesAndNewlines),
            "hostname": hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        selected.protocolConfiguration = provider
        selected.localizedDescription = "Head to Tail"
        selected.isEnabled = true
        let onDemand = NEOnDemandRuleConnect()
        onDemand.interfaceTypeMatch = .any
        selected.onDemandRules = [onDemand]
        selected.isOnDemandEnabled = true
        selected.saveToPreferences { [weak self] error in
            guard let self else { return }
            if let error {
                Task { @MainActor in self.failure("Saving VPN profile failed", error); completion?(false) }
                return
            }
            selected.loadFromPreferences { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error { self.failure("Loading saved profile failed", error); completion?(false); return }
                    self.manager = selected
                    self.onDemandEnabled = selected.isOnDemandEnabled
                    self.connectionPaused = false
                    UserDefaults(suiteName: H2TConfig.group)?.set(false, forKey: "connectionPaused")
                    do {
                        try selected.connection.startVPNTunnel()
                        self.details = "Waiting for the tunnel extension…"
                        completion?(true)
                    } catch { self.failure("Starting VPN failed", error); completion?(false) }
                    self.busy = false
                    self.updateConnectionState()
                }
            }
        }
    }

    func disconnect(completion: ((Bool) -> Void)? = nil) {
        guard !busy, let manager else { completion?(false); return }
        busy = true
        let wasOnDemandEnabled = manager.isOnDemandEnabled
        manager.isOnDemandEnabled = false
        // An explicit disconnect must survive On Demand and app relaunches.
        // Retain the profile and extension state so reconnect uses the same node.
        manager.saveToPreferences { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                if let error {
                    manager.isOnDemandEnabled = wasOnDemandEnabled
                    self.failure("Pausing automatic connection failed", error)
                    completion?(false)
                    return
                }
                self.connectionPaused = true
                self.onDemandEnabled = false
                UserDefaults(suiteName: H2TConfig.group)?.set(true, forKey: "connectionPaused")
                manager.connection.stopVPNTunnel()
                completion?(true)
                self.updateConnectionState()
            }
        }
    }

    func refreshExtensionStatus() {
        guard let defaults = UserDefaults(suiteName: H2TConfig.group) else { return }
        let stateValue = defaults.string(forKey: "tunnelState") ?? ""
        readProfiles(from: defaults)
        appliedProfile = running ? defaults.string(forKey: "profileAppliedName") ?? "" : ""
        profileReason = running ? defaults.string(forKey: "profileAppliedReason") ?? "" : ""
        let savedStatus = defaults.string(forKey: "profileStatus") ?? ""
        let requestedRevision = defaults.string(forKey: "profileRequestedRevision")
        let startupFailure = !running && !connectionPaused && !savedStatus.isEmpty &&
            (stateValue == "error" || stateValue == "stopped") &&
            (requestedRevision == nil || requestedRevision == profileDocument?.revision.uuidString)
        let showProfileStatus = running || startupFailure
        profileNetwork = showProfileStatus ? defaults.string(forKey: "profileNetworkKey") ?? "" : ""
        appliedProfileRevision = running ? defaults.string(forKey: "profileAppliedRevision") ?? "" : ""
        profileStatus = running ? savedStatus : (startupFailure ? "Last connection attempt: " + savedStatus : "")
        profileExitUnavailable = showProfileStatus && defaults.bool(forKey: "profileExitUnavailable")
        localJITActive = running && defaults.bool(forKey: "localJITActive")
        connectedIP = defaults.string(forKey: "tunnelIP") ?? ""
        observedSSID = defaults.string(forKey: "networkSSID") ?? ""
        recoveryStatus = defaults.string(forKey: "recoveryStatus") ?? ""
        recoveryLastCheck = defaults.string(forKey: "recoveryLastCheck") ?? ""
        recoveryEvents = defaults.stringArray(forKey: "recoveryEvents") ?? []
        recoveryCheckedAt = defaults.object(forKey: "recoveryCheckedAt") as? Date
        recoveryNextCheck = defaults.object(forKey: "recoveryNextCheck") as? Date
        recoveryLastSuccess = defaults.object(forKey: "recoveryLastSuccess") as? Date
        recoveryExitUnavailable = running && defaults.bool(forKey: "recoveryExitUnavailable")
        if running { state = recoveryStatus.isEmpty ? "Connected" : recoveryStatus }
        if running { refreshPacketStatistics() }
        if let raw = defaults.string(forKey: "registrationURL"),
           let url = URL(string: raw), url.scheme == "https" { registrationURL = url }
        else { registrationURL = nil }
        let message = defaults.string(forKey: "tunnelError") ?? ""
        if !message.isEmpty { details = message }
        else if stateValue == "awaiting-registration" { details = "Approve your device on Headscale." }
        else if stateValue == "connected" { details = (defaults.bool(forKey: "fullTunnel") ? "Exit node active · IPv4 internet traffic protected." : "Private tailnet · split tunnel active.") }
        else if stateValue == "starting" { details = "Contacting Headscale…" }
        else if stateValue == "stopped" && !active { details = "Tunnel stopped." }
    }

    private func refreshPacketStatistics() {
        guard let defaults = UserDefaults(suiteName: H2TConfig.group), running else { return }
        let now = Date()
        let received = Int64(defaults.integer(forKey: "packetRxBytes"))
        let sent = Int64(defaults.integer(forKey: "packetTxBytes"))
        if let previous = lastStats {
            let seconds = now.timeIntervalSince(previous.date)
            // Extension restarts reset counters; do not show negative speeds.
            if seconds >= 1 {
                downloadBytesPerSecond = Int64(Double(max(0, received - previous.rx)) / seconds)
                uploadBytesPerSecond = Int64(Double(max(0, sent - previous.tx)) / seconds)
                rateHistory.append(H2TRateSample(timestamp: now,
                    download: Double(downloadBytesPerSecond),
                    upload: Double(uploadBytesPerSecond)))
                if rateHistory.count > 40 { rateHistory.removeFirst(rateHistory.count - 40) }
            }
        }
        if lastStats == nil { rateHistory = [] }
        lastStats = (now, received, sent)
        rxBytes = received
        txBytes = sent
    }

    func refreshDevices() {
        guard running, !refreshing else { return }
        refreshing = true
        send(action: "status", value: "") { [weak self] reply in
            guard let self else { return }
            self.refreshing = false
            if reply.ok, let snapshot = reply.snapshot {
                self.devices = snapshot.devices ?? []
                self.hostname = snapshot.hostname ?? ""
                let nextExitID = UserDefaults(suiteName: H2TConfig.group)?.string(forKey: "activeExitNodeID") ?? ""
                let routeChanged = self.exitNodeID != nextExitID
                self.exitNodeID = nextExitID
                if routeChanged { self.publicIP = ""; self.refreshPublicIP(force: true) }
                self.dnsDomains = snapshot.dnsDomains ?? []
                self.dnsServers = snapshot.dnsServers ?? []
                self.managementError = ""
            } else { self.managementError = reply.error ?? "Cannot read peer status" }
        }
    }

    func refreshPublicIP(force: Bool = false) {
        guard !publicIPBusy, force || Date().timeIntervalSince(publicIPRequestedAt) >= 30 else { return }
        publicIPRequestedAt = Date()
        publicIPBusy = true
        let requestedRoute = exitNodeID
        let requestedTunnelIP = connectedIP
        let defaults = UserDefaults(suiteName: H2TConfig.group)
        let epoch = defaults?.string(forKey: "recoveryEpoch") ?? ""
        let wasRunning = running
        func report(_ observation: String) {
            guard wasRunning, running, !epoch.isEmpty,
                  epoch == defaults?.string(forKey: "recoveryEpoch") else { return }
            send(action: "healthObservation", value: observation,
                 fields: ["route": requestedRoute, "ip": requestedTunnelIP, "epoch": epoch]) { _ in }
        }
        Task {
            defer { publicIPBusy = false }
            do {
                let address = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.ipv4URL)
                guard requestedRoute == exitNodeID, requestedTunnelIP == connectedIP else {
                    publicIPRequestedAt = .distantPast
                    return
                }
                publicIP = address
                report("ok")
                publicIPError = ""
                publicIPCheckedAt = Date()
            } catch {
                guard requestedRoute == exitNodeID, requestedTunnelIP == connectedIP else {
                    publicIPRequestedAt = .distantPast
                    return
                }
                publicIP = ""
                publicIPError = error.localizedDescription
                report("failed")
            }
        }
    }

    func runConnectivityChecks() {
        guard !diagnosticsRunning else { return }
        diagnosticsRunning = true
        diagnosticResults = []
        let initialRoute = exitNodeID
        let initialIP = connectedIP
        let peer = devices.first { $0.exitNode && $0.online && !$0.selfDevice }
            ?? devices.first { $0.online && !$0.selfDevice && !$0.dnsName.isEmpty }
        diagnosticResults.append(H2TDiagnosticResult(id: "VPN connection", passed: running,
            detail: running ? "Connected · \(connectedIP)" : "VPN is disconnected."))
        Task {
            defer { diagnosticsRunning = false; diagnosticsCheckedAt = Date() }
            do {
                let ip = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.ipv4URL)
                publicIP = ip
                publicIPError = ""
                publicIPCheckedAt = Date()
                diagnosticResults.append(H2TDiagnosticResult(id: "Internet · IPv4", passed: true, detail: "Public IP · \(ip)"))
            } catch {
                diagnosticResults.append(H2TDiagnosticResult(id: "Internet · IPv4", passed: false, detail: error.localizedDescription))
            }
            do {
                let ip = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.namedURL)
                diagnosticResults.append(H2TDiagnosticResult(id: "Public DNS", passed: true, detail: "Resolved and reached cloudflare.com · \(ip)"))
            } catch {
                diagnosticResults.append(H2TDiagnosticResult(id: "Public DNS", passed: false, detail: error.localizedDescription))
            }
            if let peer, running {
                do {
                    let addresses = try await H2TConnectivityProbe.resolve(peer.dnsName)
                    let matched = !Set(addresses).isDisjoint(with: Set(peer.ips))
                    diagnosticResults.append(H2TDiagnosticResult(id: "Headscale DNS", passed: matched,
                        detail: "\(peer.dnsName) → \(addresses.joined(separator: ", "))"))
                } catch {
                    diagnosticResults.append(H2TDiagnosticResult(id: "Headscale DNS", passed: false, detail: error.localizedDescription))
                }
                if let address = peer.ips.first(where: { $0.contains(".") }) ?? peer.ips.first {
                    let reply: H2TReply = await withCheckedContinuation { continuation in
                        send(action: "ping", value: address) { continuation.resume(returning: $0) }
                    }
                    let detail = reply.ping.map { String(format: "\(peer.title) · %.1f ms · \($0.path)", $0.latencyMS) }
                        ?? reply.error ?? "Peer did not answer."
                    diagnosticResults.append(H2TDiagnosticResult(id: "Peer ping", passed: reply.ok && reply.ping != nil, detail: detail))
                }
            } else {
                diagnosticResults.append(H2TDiagnosticResult(id: "Headscale DNS", passed: false, detail: "Connect the VPN with a visible peer to test private DNS."))
                diagnosticResults.append(H2TDiagnosticResult(id: "Peer ping", passed: false, detail: "No online peer is available to test."))
            }
            if initialRoute != exitNodeID || initialIP != connectedIP {
                diagnosticResults.append(H2TDiagnosticResult(id: "Network changed", passed: false,
                    detail: "Routing changed during these checks. Run them again for the current connection."))
            }
        }
    }

    func rename(to name: String, completion: @escaping (Bool) -> Void) {
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, !managementBusy else { completion(false); return }
        managementBusy = true
        send(action: "rename", value: newName) { [weak self] reply in
            guard let self else { completion(false); return }
            self.managementBusy = false
            self.managementError = reply.error ?? ""
            if reply.ok {
                self.hostname = newName
                self.devices = reply.snapshot?.devices ?? self.devices
            }
            completion(reply.ok)
        }
    }

    private func readProfiles(from defaults: UserDefaults) {
        do {
            let document = try H2TProfileDocument.load(from: defaults)
            if document.revision != profileDocument?.revision || document.override != profileDocument?.override {
                profileDocument = document
            }
        } catch {
            profileDocument = nil
            profileError = error.localizedDescription
        }
    }

    private func editProfiles(_ edit: (inout H2TProfileDocument) throws -> Void) -> Bool {
        guard let defaults = UserDefaults(suiteName: H2TConfig.group) else {
            profileError = "Network profiles are unavailable."
            return false
        }
        do {
            var document = try H2TProfileDocument.load(from: defaults)
            try edit(&document)
            try document.save(to: defaults)
            profileDocument = document
            profileError = ""
            refreshPolicy()
            return true
        } catch {
            profileError = error.localizedDescription
            return false
        }
    }

    @discardableResult func saveNetworkProfile(_ profile: H2TNetworkProfile, original: H2TNetworkProfile?) -> Bool {
        editProfiles { document in
            if let original {
                guard let index = document.profiles.firstIndex(where: { $0.id == original.id }),
                      document.profiles[index] == original else {
                    throw H2TProfileUIError("This profile changed while you were editing. Open it again to see the latest version.")
                }
                document.profiles[index] = profile
            } else {
                document.profiles.append(profile)
            }
        }
    }

    @discardableResult func deleteNetworkProfile(_ profile: H2TNetworkProfile) -> Bool {
        editProfiles { document in
            guard profile.match != .fallback, document.profiles.contains(profile) else {
                throw H2TProfileUIError("This profile cannot be deleted.")
            }
            document.profiles.removeAll { $0.id == profile.id }
        }
    }

    @discardableResult func applyNetworkProfile(id: String, temporarily: Bool = false) -> Bool {
        editProfiles { document in
            guard let profile = document.profiles.first(where: { $0.id == id }) else {
                throw H2TProfileUIError("The selected profile is unavailable.")
            }
            var selection = try override(for: profile.route, temporary: temporarily)
            selection.profileName = profile.name
            document.override = selection
        }
    }

    @discardableResult func overrideRoute(_ route: H2TProfileRoute, temporarily: Bool) -> Bool {
        editProfiles { $0.override = try override(for: route, temporary: temporarily) }
    }

    private func override(for route: H2TProfileRoute, temporary: Bool) throws -> H2TRouteOverride {
        if temporary {
            guard running, let key = UserDefaults(suiteName: H2TConfig.group)?.string(forKey: "profileNetworkKey"), !key.isEmpty else {
                throw H2TProfileUIError("Wait until Head to Tail identifies the current network.")
            }
            return H2TRouteOverride(route: route, networkKey: key)
        }
        return H2TRouteOverride(route: route, networkKey: nil)
    }

    @discardableResult func resumeNetworkProfiles() -> Bool {
        editProfiles { $0.override = nil }
    }

    func setLocalJITEnabled(_ enabled: Bool) {
        localJITEnabled = enabled
        UserDefaults(suiteName: H2TConfig.group)?.set(enabled, forKey: "localJITEnabled")
    }

    func checkHealthNow() {
        guard running else { return }
        send(action: "checkHealth", value: "") { [weak self] reply in
            if !reply.ok { self?.managementError = reply.error ?? "Could not start the check." }
        }
    }

    func repairConnection() {
        guard running else { return }
        send(action: "repair", value: "") { [weak self] reply in
            if !reply.ok { self?.managementError = reply.error ?? "Could not request recovery" }
        }
    }

    func refreshPolicy() {
        guard running else { return }
        send(action: "policyRefresh", value: "") { [weak self] reply in
            if !reply.ok { self?.profileError = reply.error ?? "Could not apply the saved profile." }
        }
    }

    func ping(_ device: H2TDevice) {
        guard running, device.online, !device.selfDevice, !pingBusy.contains(device.id),
              let ip = device.ips.first(where: { $0.contains(".") }) else { return }
        pingBusy.insert(device.id)
        pingResults[device.id] = "Testing…"
        send(action: "ping", value: ip) { [weak self] reply in
            guard let self else { return }
            self.pingBusy.remove(device.id)
            if let ping = reply.ping, reply.ok {
                let route = ping.path == "DERP" ? "DERP " + (ping.derp ?? "") : ping.path
                self.pingResults[device.id] = String(format: "%.1f ms · %@", ping.latencyMS, route)
            } else {
                self.pingResults[device.id] = reply.error ?? "Ping failed"
            }
        }
    }

    func formattedBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func send(action: String, value: String, fields: [String: String] = [:], completion: @escaping (H2TReply) -> Void) {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            completion(H2TReply(ok: false, error: "VPN is not running", snapshot: nil, ping: nil))
            return
        }
        let payload = fields.merging(["action": action, "value": value]) { _, command in command }
        guard let request = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(H2TReply(ok: false, error: "Could not encode request", snapshot: nil, ping: nil))
            return
        }
        do {
            try session.sendProviderMessage(request) { response in
                Task { @MainActor in
                    guard let response, let reply = try? JSONDecoder().decode(H2TReply.self, from: response) else {
                        completion(H2TReply(ok: false, error: "No valid response from VPN extension", snapshot: nil, ping: nil)); return
                    }
                    completion(reply)
                }
            }
        } catch {
            completion(H2TReply(ok: false, error: error.localizedDescription, snapshot: nil, ping: nil))
        }
    }

    private func failure(_ label: String, _ error: Error) {
        details = "\(label): \(error.localizedDescription)"
        busy = false
        updateConnectionState()
    }
}

#endif

enum H2TStyle {
    static let mint = adaptive(light: 0x00665B, dark: 0x67DFCA)
    static let purple = adaptive(light: 0x5540A0, dark: 0xC0ACFF)

    #if os(macOS)
    static let surface = Color(nsColor: .controlBackgroundColor)
    #else
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    #endif

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        func channels(_ rgb: UInt32) -> (CGFloat, CGFloat, CGFloat) {
            (CGFloat(rgb >> 16) / 255, CGFloat((rgb >> 8) & 255) / 255, CGFloat(rgb & 255) / 255)
        }
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let (r, g, b) = channels(isDark ? dark : light)
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        })
        #else
        return Color(uiColor: UIColor { traits in
            let (r, g, b) = channels(traits.userInterfaceStyle == .dark ? dark : light)
            return UIColor(red: r, green: g, blue: b, alpha: 1)
        })
        #endif
    }
}

/// Stacks labeled content when accessibility text would crowd a horizontal row.
struct H2TAdaptiveRow<Content: View>: View {
    @Environment(\.sizeCategory) private var sizeCategory
    var spacing: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: spacing, content: content)
        } else {
            HStack(alignment: .center, spacing: spacing, content: content)
        }
    }
}

struct H2TInlineIssue: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.subheadline)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct H2TConnectionHeading: View {
    let state: String
    let detail: String
    let connected: Bool
    var attention = false

    var body: some View {
        H2TAdaptiveRow {
            Image(systemName: attention ? "exclamationmark.shield" : connected ? "checkmark.shield.fill" : "shield")
                .font(.title2)
                .foregroundStyle(connected && !attention ? H2TStyle.mint : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(state).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    func h2tPanel() -> some View {
        padding(16).background(H2TStyle.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder func h2tTouchTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #else
        self
        #endif
    }

    @ViewBuilder func h2tPlatformTabs() -> some View {
        #if os(iOS)
        if #available(iOS 18, *), UIDevice.current.userInterfaceIdiom == .pad {
            tabViewStyle(.sidebarAdaptable)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

// Small reusable surfaces, built with native SwiftUI and SF Symbols.
// The throughput graph uses Apple's Swift Charts (iOS 16+).
private struct H2TTrafficChart: View {
    let samples: [H2TRateSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Live throughput").font(.headline).accessibilityAddTraits(.isHeader)
                H2TAdaptiveRow {
                    Label("Download · solid line", systemImage: "arrow.down")
                        .foregroundStyle(H2TStyle.mint)
                    Label("Upload · dashed line", systemImage: "arrow.up")
                        .foregroundStyle(H2TStyle.purple)
                }
                .font(.caption)
            }
            if samples.count < 2 || !samples.contains(where: { $0.download > 0 || $0.upload > 0 }) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path")
                        .foregroundStyle(.secondary)
                    Text("Waiting for VPN traffic")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            } else if #available(iOS 16, macOS 13, *) {
                Chart {
                    ForEach(samples) { sample in
                        LineMark(x: .value("Time", sample.timestamp),
                                 y: .value("Download", sample.download),
                                 series: .value("Direction", "Download"))
                            .foregroundStyle(H2TStyle.mint)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        LineMark(x: .value("Time", sample.timestamp),
                                 y: .value("Upload", sample.upload),
                                 series: .value("Direction", "Upload"))
                            .foregroundStyle(H2TStyle.purple)
                            .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisGridLine()
                        AxisValueLabel()
                    }
                }
                .chartYAxisLabel("Bytes/s")
                .chartXAxis(.hidden)
                .frame(height: 108)
                .accessibilityLabel("Live upload and download throughput")
            } else {
                Text("See live speeds above.").foregroundStyle(.secondary)
            }
        }
        .h2tPanel()
    }
}

private struct ContentUnavailableViewPlaceholder: View {
    var body: some View {
        HStack(spacing: 9) {
            ProgressView()
            Text("Collecting traffic samples…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 98)
    }
}

struct H2TDeviceRow: View {
    @EnvironmentObject var admin: H2TAdminStore
    let device: H2TDevice
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: device.symbol)
                .font(.title3)
                .frame(minWidth: 36, minHeight: 36)
                .foregroundStyle(H2TStyle.mint)
                .background(H2TStyle.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(admin.node(for: device.ips)?.title ?? device.title).font(.headline)
                Text(device.address).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                H2TAdaptiveRow(spacing: 8) {
                    Label(device.online ? "Online" : "Offline",
                          systemImage: device.online ? "circle.fill" : "circle")
                        .foregroundStyle(device.online ? H2TStyle.mint : .secondary)
                    if device.selfDevice { Text("This device").foregroundStyle(.secondary) }
                    if device.exitNodeOption {
                        Label("Exit node", systemImage: "globe").foregroundStyle(H2TStyle.purple)
                    }
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

#if !H2T_LITE
struct H2THomeView: View {
    @ObservedObject var vpn: H2TVPNController
    let connect: () -> Void
    var needsSetup = false

    private var needsAttention: Bool {
        guard vpn.running else { return false }
        #if os(macOS)
        return vpn.recoveryStatus != "Internet reachable" || vpn.profileExitUnavailable
        #else
        return vpn.recoveryStatus != "Connection healthy"
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                H2TConnectionHeading(state: vpn.state,
                    detail: vpn.connectedIP.isEmpty ? "Headscale VPN" : "Tailnet IP: " + vpn.connectedIP,
                    connected: vpn.running, attention: needsAttention)
                    .h2tPanel()

                if let url = vpn.registrationURL {
                    Link(destination: url) {
                        Label("Complete Headscale registration", systemImage: "arrow.up.right.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                if vpn.active {
                    Button(action: { vpn.disconnect() }) {
                        Text("Disconnect VPN").frame(maxWidth: .infinity).h2tTouchTarget()
                    }.buttonStyle(.bordered).disabled(vpn.busy)
                } else {
                    Button(action: connect) {
                        Text(needsSetup ? "Set up Headscale" : "Connect to Headscale")
                            .frame(maxWidth: .infinity).h2tTouchTarget()
                    }.buttonStyle(.borderedProminent).tint(Color(red: 0, green: 0.35, blue: 0.31)).disabled(vpn.busy)
                }

                if !vpn.managementError.isEmpty { H2TInlineIssue(message: vpn.managementError) }
                H2TProfileSummary(vpn: vpn)
                H2TAdaptiveRow {
                    NavigationLink { H2TConnectivityView(vpn: vpn) } label: {
                        Label("Connectivity tests", systemImage: "stethoscope").h2tTouchTarget()
                    }
                    if vpn.running {
                        Button { vpn.checkHealthNow() } label: { Text("Check now").h2tTouchTarget() }
                    }
                }
                if vpn.running, let date = vpn.recoveryLastSuccess {
                    Text("Last verified \(date.formatted(date: .omitted, time: .standard))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                H2TAdaptiveRow(spacing: 16) {
                    transferSummary("Download", symbol: "arrow.down", color: H2TStyle.mint,
                                    rate: vpn.downloadBytesPerSecond, total: vpn.rxBytes)
                    transferSummary("Upload", symbol: "arrow.up", color: H2TStyle.purple,
                                    rate: vpn.uploadBytesPerSecond, total: vpn.txBytes)
                }
                .h2tPanel()

                H2TTrafficChart(samples: vpn.rateHistory)
                H2TPinnedDevices(vpn: vpn)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
        .refreshable { vpn.refreshDevices() }
        .navigationTitle("Head to Tail")
    }

    private func transferSummary(_ title: String, symbol: String, color: Color,
                                                    rate: Int64, total: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.subheadline).foregroundStyle(color)
            Text(vpn.formattedBytes(rate) + "/s")
                .font(.title3.weight(.semibold)).monospacedDigit()
            Text(vpn.formattedBytes(total) + " transferred")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

}

#endif

struct H2TEmptyView: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "network").font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

struct H2TPeerDetailView: View {
    #if H2T_LITE
    @EnvironmentObject private var presets: LitePresets
    #endif
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    let device: H2TDevice

    private var routeDescription: String {
        if !device.online { return "Unavailable while offline" }
        if !device.directAddress.isEmpty { return "Direct · " + device.directAddress }
        if !device.relay.isEmpty { return "DERP region advertised: " + device.relay }
        return "Path not established"
    }

    var body: some View {
        List {
            Section {
                H2TAdaptiveRow(spacing: 15) {
                    Image(systemName: device.symbol)
                        .font(.title2)
                        .accessibilityHidden(true)
                        .foregroundStyle(H2TStyle.mint)
                        .frame(width: 64, height: 64)
                        .background(H2TStyle.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(admin.node(for: device.ips)?.title ?? device.title).font(.title2.weight(.bold))
                        Text(device.online ? "Online" : "Offline")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(device.online ? H2TStyle.mint : .secondary)
                    }
                }
                .padding(.vertical, 8)
            }
            Section("Connectivity") {
                H2TLabelRow("Path", value: routeDescription)
                H2TLabelRow("Tailscale IP", value: device.address)
                if device.exitNodeOption {
                    Label("Exit node available", systemImage: "globe.europe.africa.fill")
                        .foregroundStyle(H2TStyle.purple)
                }
                Button {
                    vpn.ping(device)
                } label: {
                    HStack {
                        Label("Ping peer", systemImage: "waveform.path")
                        Spacer()
                        if vpn.pingBusy.contains(device.id) { ProgressView() }
                    }
                }
                .disabled(!vpn.running || !device.online || device.selfDevice || vpn.pingBusy.contains(device.id))
                if let result = vpn.pingResults[device.id] {
                    Text(result)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if let managed = admin.node(for: device.ips) {
                Section("Administration") {
                    NavigationLink("Manage this device") {
                        H2TAdminDeviceView(nodeID: managed.id, currentIPs: [vpn.connectedIP])
                    }
                    H2TLabelRow("Owner", value: managed.user?.title ?? "Tagged device")
                }
            }
            #if H2T_LITE
            if !device.selfDevice {
                Section("Open connection") {
                    NavigationLink("SSH terminal") { LiteTerminal(vpn: vpn, host: device.address) }
                    NavigationLink("Files") { LiteFiles(vpn: vpn, host: device.address) }
                    NavigationLink("Remote desktop") { LiteDesktop(vpn: vpn, initialHost: device.address) }
                }
            }
            #endif
            #if H2T_LITE
            let saved = presets.saved(for: device, in: vpn.connectionScope)
            if !saved.isEmpty {
                Section("Saved Services") {
                    ForEach(saved) { LitePresetRow(vpn: vpn, preset: $0) }
                }
            }
            #endif
            H2TPeerBookmarks(vpn: vpn, device: device)
            Section("Device information") {
                H2TLabelRow("Operating system", value: device.os.isEmpty ? "Unknown" : device.os)
                if !device.dnsName.isEmpty {
                    H2TLabelRow("DNS name", value: device.dnsName)
                }
                Button {
                    h2tCopy(device.address)
                } label: {
                    Label("Copy IP address", systemImage: "doc.on.doc")
                }
            }
            Section {
                Text("Per-peer transfer totals are not yet supported by this custom TUN. Home shows measured tunnel-wide traffic.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Peer details")
        #if !os(macOS) && !H2T_LITE
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

struct H2TDevicesView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @State private var search = ""

    private var filtered: [H2TDevice] {
        vpn.devices.filter {
            search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
                || $0.address.contains(search)
                || $0.dnsName.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        if admin.enabled { H2TManagedDevicesView(vpn: vpn) }
        else {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(H2TStyle.mint)
                    Text("\(vpn.devices.filter { $0.online }.count) online")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(vpn.devices.count) total")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
            }
            if filtered.isEmpty {
                H2TEmptyView(title: vpn.running ? "No matching devices" : "Not connected",
                             subtitle: vpn.running ? "Try another search." : "Connect to Headscale to see peers.")
                    .listRowBackground(Color.clear)
            } else {
                Section("Tailnet") {
                    ForEach(filtered) { device in
                        NavigationLink {
                            H2TPeerDetailView(vpn: vpn, device: device)
                        } label: {
                            H2TDeviceRow(device: device)
                        }
                        .contextMenu {
                            Button {
                                h2tCopy(device.address)
                            } label: {
                                Label("Copy IP address", systemImage: "doc.on.doc")
                            }
                            Button {
                                vpn.ping(device)
                            } label: {
                                Label("Ping", systemImage: "waveform.path")
                            }
                            .disabled(!device.online || device.selfDevice || !vpn.running)
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .h2tSearchable(text: $search, prompt: "Search devices")
        .refreshable { vpn.refreshDevices() }
        .navigationTitle("Devices")
        }
    }
}

#if !H2T_LITE
struct H2TSettingsView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @Binding var controlURL: String
    @Binding var nodeName: String
    @State private var renameDraft = ""
    @State private var showingRename = false

    var body: some View {
        List {
            Section("Headscale server") {
                Text("Server URL").font(.subheadline).foregroundStyle(.secondary)
                TextField("https://", text: $controlURL)
                    .h2tInput(url: true).accessibilityLabel("Headscale server URL")
                Text("Changing the server takes effect on the next connection.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Device identity") {
                H2TLabelRow("Name", value: vpn.hostname.isEmpty ? nodeName : vpn.hostname)
                Button("Rename this device") { renameDraft = vpn.hostname.isEmpty ? nodeName : vpn.hostname; showingRename = true }
                    .disabled(!vpn.running || vpn.managementBusy)
                H2TLabelRow("Tailnet IP", value: vpn.connectedIP.isEmpty ? "—" : vpn.connectedIP)
                H2TLabelRow("Public IP · IPv4") {
                    if vpn.publicIPBusy && vpn.publicIP.isEmpty { ProgressView() }
                    else { Text(vpn.publicIP.isEmpty ? "Unavailable" : vpn.publicIP).font(.system(.body, design: .monospaced)) }
                }
                if !vpn.publicIPError.isEmpty {
                    Text(vpn.publicIPError).font(.footnote).foregroundStyle(.secondary)
                }
                NavigationLink("Connectivity tests") { H2TConnectivityView(vpn: vpn) }
            }
            Section("Routing") {
                NavigationLink {
                    H2TNetworkProfilesView(vpn: vpn)
                } label: {
                    Label("Network profiles", systemImage: "list.bullet.rectangle")
                }
            }
            Section("Administration") {
                NavigationLink(admin.enabled ? "Administrator connection" : "Add administrator access") { H2TAdminAccessView() }
            }
            #if os(macOS)
            Section("VPN service") {
                Text("The VPN runs at startup and stays connected when you close this window. Disconnect pauses it until you reconnect.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #else
            Section("Developer tools") {
                Toggle("Local JIT compatibility", isOn: Binding(
                    get: { vpn.localJITEnabled }, set: { vpn.setLocalJITEnabled($0) }
                ))
                if vpn.active && vpn.localJITEnabled != vpn.localJITActive {
                    Text("Disconnect and reconnect to apply.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("Lets compatible JIT tools reach this iPhone at 10.7.0.1 while Head to Tail is connected. Your JIT tool handles pairing and enabling JIT.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("VPN On Demand") {
                H2TLabelRow("Automatically connect", value: vpn.connectionPaused ? "Paused" : (vpn.onDemandEnabled ? "Enabled" : "Configuring…"))
                Text(vpn.connectionPaused ? "Automatic connection is paused. Tap Connect on Home to resume." : "The VPN starts on Wi-Fi and mobile data, even while this app is closed. Disconnect pauses automatic connection until you reconnect.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
            Section("Traffic · current session") {
                H2TLabelRow("Downloaded", value: vpn.formattedBytes(vpn.rxBytes))
                H2TLabelRow("Uploaded", value: vpn.formattedBytes(vpn.txBytes))
                H2TLabelRow("Download speed", value: vpn.formattedBytes(vpn.downloadBytesPerSecond) + "/s")
                H2TLabelRow("Upload speed", value: vpn.formattedBytes(vpn.uploadBytesPerSecond) + "/s")
                Text("Bytes crossing the VPN tunnel in this session. Split-tunnel internet traffic is excluded.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !vpn.managementError.isEmpty {
                Section("Last action") { Text(vpn.managementError).foregroundStyle(.red) }
            }
            Section("Diagnostics") {
                H2TLabelRow("VPN", value: vpn.state)
                H2TLabelRow("Peers", value: "\(max(0, vpn.devices.count - 1))")
                H2TLabelRow("Headscale resolvers", value: vpn.dnsServers.isEmpty ? "System default" : vpn.dnsServers.joined(separator: ", "))
                H2TLabelRow("Search domains", value: vpn.dnsDomains.isEmpty ? "None" : vpn.dnsDomains.joined(separator: ", "))
                Button("Refresh devices") { vpn.refreshDevices() }.disabled(!vpn.running)
                Button("Reload VPN configuration") { vpn.reloadProfile() }
            }
            Section {
                Text("Head to Tail \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—") · Native Headscale VPN with Tailscale's Go engine.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .pickerStyle(.menu)
        .navigationTitle("Settings")
        .alert("Rename device", isPresented: $showingRename) {
            TextField("Hostname", text: $renameDraft)
                .h2tInput()
            Button("Cancel", role: .cancel) { }
            Button("Save") {
                vpn.rename(to: renameDraft) { ok in
                    if ok { nodeName = renameDraft }
                }
            }
        } message: { Text("Keep the same Headscale identity and update its hostname.") }
    }
}

struct H2TConnectivityView: View {
    @ObservedObject var vpn: H2TVPNController
    #if os(iOS)
    @State private var sharing = false
    #endif
    var body: some View {
        List {
            Section {
                H2TLabelRow("VPN", value: vpn.state)
                H2TLabelRow("Public IPv4", value: vpn.publicIP.isEmpty ? "—" : vpn.publicIP)
                H2TLabelRow("Route", value: vpn.exitNodeID.isEmpty ? "Split tunnel" : "Exit node")
                Button { vpn.runConnectivityChecks() } label: {
                    HStack {
                        Text(vpn.diagnosticsRunning ? "Running checks…" : "Run connectivity checks")
                        if vpn.diagnosticsRunning { Spacer(); ProgressView() }
                    }
                }.disabled(vpn.diagnosticsRunning || vpn.managementBusy)
            } footer: {
                Text("Checks internet access, public DNS, a private Headscale name, and a peer ping. Internet checks contact Cloudflare. Results describe the connection at the time of the test.")
            }
            Section("Automatic recovery") {
                H2TLabelRow("Status", value: vpn.running ? (vpn.recoveryStatus.isEmpty ? "Starting checks" : vpn.recoveryStatus) : "Inactive")
                #if os(macOS)
                Text("The VPN engine handles network changes. Checks contact Cloudflare. If repeated checks fail while using an exit node, Head to Tail can verify its connection to your Headscale server before refreshing the tunnel.")
                    .font(.footnote).foregroundStyle(.secondary)
                #else
                Text("Checks run after network changes and periodically while connected. Confirmation can contact Cloudflare, Google and your Headscale server. Disconnect pauses recovery.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
                Button("Check now") { vpn.checkHealthNow() }.disabled(!vpn.running)
                if vpn.running, let next = vpn.recoveryNextCheck {
                    H2TLabelRow("Next check", value: next.formatted(date: .omitted, time: .standard))
                }
                Button("Repair connection now") { vpn.repairConnection() }
                    .disabled(!vpn.running || vpn.managementBusy)
                if let checked = vpn.recoveryCheckedAt {
                    H2TLabelRow("Last automatic check", value: checked.formatted(date: .omitted, time: .standard))
                    Text(vpn.recoveryLastCheck).font(.footnote).foregroundStyle(.secondary)
                }
                if !vpn.recoveryEvents.isEmpty {
                    DisclosureGroup("Recent connection events") {
                        ForEach(Array(vpn.recoveryEvents.reversed().enumerated()), id: \.offset) { _, event in
                            Text(event).font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
            Section {
                NavigationLink("Printer diagnostics") { H2TPrinterDiagnostics() }
                if !vpn.recoveryEvents.isEmpty {
                    #if os(macOS)
                    ShareLink(item: vpn.recoveryEvents.joined(separator: "\n")) {
                        Text("Share connection history")
                    }
                    #else
                    Button("Share connection history") { sharing = true }
                    #endif
                }
            }
            if !vpn.diagnosticResults.isEmpty {
                Section("Results") {
                    ForEach(vpn.diagnosticResults) { result in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: result.passed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(result.passed ? H2TStyle.mint : .secondary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(result.id).font(.headline)
                                Text(result.passed ? "Passed" : "Didn’t pass").font(.subheadline)
                                Text(result.detail).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }.padding(.vertical, 3)
                    }
                }
            }
            if let checked = vpn.diagnosticsCheckedAt, !vpn.diagnosticsRunning {
                Text("Last checked \(checked.formatted(date: .omitted, time: .standard))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $sharing) {
            H2TShareReport(text: vpn.recoveryEvents.joined(separator: "\n"))
        }
        #endif
        .navigationTitle("Connectivity")
        .onAppear { vpn.refreshPublicIP() }
    }
}

#endif

#if !os(macOS) && !H2T_LITE
@main
struct HeadToTailApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var refreshTick = 0
    @StateObject private var vpn = H2TVPNController.shared
    @StateObject private var admin = H2TAdminStore()
    @State private var selectedTab = "home"
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @AppStorage("headscaleNodeName") private var nodeName = "head-to-tail-ios"

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                H2TNavigation {
                    H2THomeView(vpn: vpn, connect: {
                        if controlURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            selectedTab = "settings"
                        } else {
                            vpn.connect(controlURL: controlURL, hostname: nodeName)
                        }
                    }, needsSetup: controlURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .tabItem { Label("Home", systemImage: "house.fill") }.tag("home")
                H2TNavigation { H2TDevicesView(vpn: vpn) }
                    .tabItem { Label("Devices", systemImage: "desktopcomputer") }.tag("devices")
                H2TNavigation { H2TAdminDestination() }
                    .tabItem { Label("Admin", systemImage: "person.badge.key.fill") }.tag("admin")
                H2TNavigation { H2TSettingsView(vpn: vpn, controlURL: $controlURL, nodeName: $nodeName) }
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag("settings")
            }
            .h2tPlatformTabs()
            .environmentObject(admin)
            .tint(H2TStyle.mint)
            .onAppear { vpn.refreshExtensionStatus(); vpn.refreshDevices(); vpn.refreshPublicIP(force: true); admin.refresh() }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    refreshTick = 0
                    admin.refresh(force: true)
                    vpn.refreshPublicIP(force: true)
                    vpn.refreshExtensionStatus()
                    vpn.refreshDevices()
                }
            }
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                guard scenePhase == .active else { return }
                vpn.refreshExtensionStatus()
                vpn.refreshPublicIP()
                admin.refresh()
                refreshTick += 1
                if refreshTick >= 3 {
                    refreshTick = 0
                    vpn.refreshDevices()
                }
            }
        }
    }
}

#endif


func h2tCopy(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

extension View {
    @ViewBuilder func h2tInput(url: Bool = false) -> some View {
        #if os(macOS)
        autocorrectionDisabled()
        #else
        textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(url ? .URL : .default)
        #endif
    }

    @ViewBuilder func h2tSearchable(text: Binding<String>, prompt: String) -> some View {
        #if os(macOS)
        searchable(text: text, prompt: prompt)
        #else
        searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        #endif
    }
}


struct H2TLabelRow<Content: View>: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                content
            }
            .accessibilityElement(children: .combine)
        } else {
            #if os(macOS)
            LabeledContent(title) { content }
            #else
            if #available(iOS 16, *) {
                LabeledContent(title) { content }
            } else {
                HStack {
                    Text(title).layoutPriority(1)
                    Spacer(minLength: 12)
                    content.multilineTextAlignment(.trailing)
                }
                .accessibilityElement(children: .combine)
            }
            #endif
        }
    }
}

extension H2TLabelRow where Content == Text {
    init(_ title: String, value: String) {
        self.init(title) { Text(value).foregroundColor(.secondary) }
    }
}

struct H2TNavigation<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        NavigationStack { content() }
        #else
        if #available(iOS 16, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }.navigationViewStyle(.stack)
        }
        #endif
    }
}
