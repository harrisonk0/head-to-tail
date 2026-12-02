import AppKit
import SwiftUI
import CoreWLAN
import CoreLocation
import Combine
import Network

private struct MacPeer: Decodable {
    let ID, HostName, DNSName, OS, Relay, CurAddr: String?
    let TailscaleIPs: [String]?
    let Online, ExitNodeOption, ExitNode: Bool?

    func device(selfDevice: Bool) -> H2TDevice? {
        guard let ID, !ID.isEmpty else { return nil }
        return H2TDevice(id: ID, name: HostName ?? "", dnsName: DNSName ?? "",
            ips: TailscaleIPs ?? [], os: OS ?? "", online: selfDevice || Online == true,
            exitNodeOption: ExitNodeOption == true, exitNode: ExitNode == true,
            selfDevice: selfDevice, rxBytes: 0, txBytes: 0, relay: Relay ?? "", directAddress: CurAddr ?? "")
    }
}

private struct MacStatus: Decodable {
    struct Exit: Decodable { let ID: String }
    let BackendState: String
    let AuthURL: String?
    let TailscaleIPs: [String]?
    let SelfNode: MacPeer?
    let Peer: [String: MacPeer]?
    let ExitNodeStatus: Exit?
    enum CodingKeys: String, CodingKey {
        case BackendState, AuthURL, TailscaleIPs, Peer, ExitNodeStatus
        case SelfNode = "Self"
    }
}

private struct MacDNS: Decodable {
    struct Resolver: Decodable { let Addr: String }
    struct Tailnet: Decodable { let MagicDNSSuffix: String? }
    let CurrentTailnet: Tailnet?
    let Resolvers: [Resolver]?
    let SplitDNSRoutes: [String: [Resolver]]?
}

private struct MacPreferences: Decodable {
    let ControlURL, Hostname: String?
    let ExitNodeID: String?
    let ExitNodeAllowLANAccess, CorpDNS: Bool?
}

private struct Traffic {
    let name: String
    let received, sent: Int64

    static func sample(ip: String) -> Traffic? {
        guard !ip.isEmpty,
              let data = try? Engine.command(URL(fileURLWithPath: "/usr/sbin/netstat"), ["-ibn", "-f", "inet"]),
              let table = String(data: data, encoding: .utf8) else { return nil }
        for line in table.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 10, fields[0].hasPrefix("utun"), fields[3] == ip,
               let rx = Int64(fields[6]), let tx = Int64(fields[9]) {
                return Traffic(name: String(fields[0]), received: rx, sent: tx)
            }
        }
        return nil
    }
}

private struct Engine {
    static let socket = "/var/db/head-to-tail/tailscaled.sock"
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func command(_ executable: URL, _ arguments: [String]) throws -> Data {
        let task = Process()
        let output = Pipe()
        task.executableURL = executable
        task.arguments = arguments
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure("The VPN command did not complete.") }
        return data
    }

    func call(_ arguments: [String], socket: String = Self.socket) throws -> Data {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "tailscale") else {
            throw Failure("The bundled VPN client is missing.")
        }
        return try Self.command(executable, ["--socket", socket] + arguments)
    }

    func read<T: Decodable>(_ type: T.Type, _ arguments: [String], socket: String = Self.socket) throws -> T {
        try JSONDecoder().decode(type, from: call(arguments, socket: socket))
    }

    func status(socket: String = Self.socket) throws -> MacStatus {
        try read(MacStatus.self, ["status", "--json"], socket: socket)
    }

    func snapshot() throws -> (MacStatus, MacPreferences?, MacDNS?, Traffic?) {
        let status = try status()
        let prefs = try? read(MacPreferences.self, ["debug", "prefs"])
        let dns = status.BackendState == "Running" ? try? read(MacDNS.self, ["dns", "status", "--json"]) : nil
        let ip = status.TailscaleIPs?.first(where: { $0.contains(".") }) ?? ""
        return (status, prefs, dns, status.BackendState == "Running" ? Traffic.sample(ip: ip) : nil)
    }

    func ping(_ ip: String) throws -> String {
        for flags in [[], ["--tsmp"]] {
            if let data = try? call(["ping", "--c=1", "--timeout=4s"] + flags + [ip]),
               let pong = String(data: data, encoding: .utf8)?.split(separator: "\n").first(where: { $0.hasPrefix("pong ") }) {
                return String(pong)
            }
        }
        throw Failure("Peer did not answer.")
    }
}

private enum MenuConnectionState {
    case disconnected, connecting, connected, exitNode, needsApproval, error

    var color: NSColor {
        switch self {
        case .disconnected: .systemGray
        case .connecting: .white
        case .connected: .systemGreen
        case .exitNode: .systemBlue
        case .needsApproval: .systemOrange
        case .error: .systemRed
        }
    }

    var label: String {
        switch self {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .exitNode: "Exit node active"
        case .needsApproval: "Headscale approval required"
        case .error: "Connection error"
        }
    }
}

@MainActor
final class H2TVPNController: ObservableObject {
    @Published private(set) var state = "Loading VPN…" {
        didSet { if state != oldValue { updateMenuPulse() } }
    }
    @Published private(set) var menuPulseBright = true
    private var connectInFlight = false {
        didSet { if connectInFlight != oldValue { updateMenuPulse() } }
    }
    private var menuPulse: Task<Void, Never>?

    fileprivate var menuConnectionState: MenuConnectionState {
        if !managementError.isEmpty || state == "VPN service unavailable" || recoveryStatus == "Repair failed" {
            return .error
        }
        if connectInFlight || state == "Starting" { return .connecting }
        if state == "Waiting for device approval" || state == "Headscale sign-in required" { return .needsApproval }
        if running {
            if profileExitUnavailable || recoveryStatus.contains("unavailable") || recoveryStatus.contains("unverified") ||
                recoveryStatus == "Waiting for a network" { return .error }
            return exitNodeID.isEmpty ? .connected : .exitNode
        }
        return .disconnected
    }

    private func updateMenuPulse() {
        if connectInFlight || state == "Starting" {
            guard menuPulse == nil else { return }
            menuPulseBright = true
            menuPulse = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(600)) }
                    catch { return }
                    guard let self else { return }
                    self.menuPulseBright.toggle()
                }
            }
        } else {
            menuPulse?.cancel()
            menuPulse = nil
            menuPulseBright = true
        }
    }
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var devices: [H2TDevice] = []
    @Published private(set) var hostname = ""
    @Published private(set) var connectedIP = ""
    @Published private(set) var registrationURL: URL?
    @Published private(set) var exitNodeID = ""
    @Published private(set) var managementError = ""
    @Published private(set) var allowLocalNetwork = false
    @Published private(set) var pingResults: [String: String] = [:]
    @Published private(set) var pingBusy: Set<String> = []
    @Published private(set) var rxBytes: Int64 = 0
    @Published private(set) var txBytes: Int64 = 0
    @Published private(set) var downloadBytesPerSecond: Int64 = 0
    @Published private(set) var uploadBytesPerSecond: Int64 = 0
    @Published private(set) var rateHistory: [H2TRateSample] = []
    @Published private(set) var publicIP = ""
    @Published private(set) var publicIPError = ""
    @Published private(set) var publicIPBusy = false
    @Published private(set) var dnsServers: [String] = []
    @Published private(set) var dnsDomains: [String] = []
    @Published private(set) var diagnosticsRunning = false
    @Published private(set) var diagnosticResults: [H2TDiagnosticResult] = []
    @Published private(set) var diagnosticsCheckedAt: Date?
    @Published private(set) var recoveryStatus = "Engine monitoring"
    @Published private(set) var recoveryCheckedAt: Date?
    @Published private(set) var recoveryLastCheck = ""
    @Published private(set) var recoveryEvents = UserDefaults.standard.stringArray(forKey: "macRecoveryEvents") ?? []
    @Published private(set) var profileDocument: H2TProfileDocument?
    @Published private(set) var appliedProfile = ""
    @Published private(set) var appliedProfileRevision = ""
    @Published private(set) var profileReason = ""
    @Published private(set) var profileStatus = ""
    @Published private(set) var profileError = ""
    @Published private(set) var profileNetwork = ""
    @Published private(set) var observedSSID = ""
    @Published private(set) var profileExitUnavailable = false
    @Published private(set) var recoveryExitUnavailable = false
    @Published private(set) var recoveryNextCheck: Date?
    @Published private(set) var recoveryLastSuccess: Date?
    var bookmarkScope: String { prefs?.ControlURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "" }
    var connectionPaused: Bool { state == "Disconnected" }

    private static let cliOverrideID = "mac-cli"
    private let pathMonitor = NWPathMonitor()
    private var network: H2TProfileNetwork?
    private var pendingNetwork: H2TProfileNetwork?
    private var networkSince: TimeInterval = 0
    private var pathAvailable = false
    private var wifiActive = false
    private var pathInterfaces: [String] = []
    private var physicalInterface: String?
    private var healthTask: Task<Void, Never>?
    private var nextHealth: TimeInterval = 0
    private var healthEpoch = UUID()
    private var repairAwaitingCheck = false
    private let healthIntervals: [TimeInterval] = [5, 10, 20, 30]
    private var healthFailures = 0
    private let location = CLLocationManager()
    private var refreshInFlight = false
    private var traffic: (Traffic, Date)?
    private var publicIPRequestedAt = Date.distantPast
    private var lastPolicyAttempt = Date.distantPast
    private var lastRepair = Date.distantPast
    private var prefs: MacPreferences?
    private var canResumeProfile = false
    private var revision = 0
    private var polling: Task<Void, Never>?

    func startPolling(admin: H2TAdminStore) {
        guard polling == nil else { return }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi)
            let interfaces = path.availableInterfaces.map(\.name).sorted()
            let physical = path.availableInterfaces.first {
                ($0.type == .wifi || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
            }?.name
            Task { @MainActor in
                guard let self else { return }
                let changed = self.pathAvailable != available || self.wifiActive != wifi || self.pathInterfaces != interfaces
                self.pathAvailable = available
                self.wifiActive = wifi
                self.pathInterfaces = interfaces
                self.physicalInterface = physical
                if changed { self.resetHealth(delay: 4) }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "dev.headtotail.mac.path"))
        polling = Task { [weak self, weak admin] in
            while let self, !Task.isCancelled {
                self.refreshDevices()
                self.checkHealthIfDue()
                admin?.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    var active: Bool { running }
    var managementBusy: Bool { busy }

    func reloadProfile() { refreshDevices() }

    func refreshDevices() {
        guard !refreshInFlight, !busy else { return }
        refreshInFlight = true
        let revisionAtStart = revision
        Task {
            let snapshot = try? await Task.detached { try Engine().snapshot() }.value
            refreshInFlight = false
            guard revisionAtStart == revision else { return }
            if let snapshot { apply(snapshot) }
            else {
                if running { log("Lost contact with VPN service") }
                state = "VPN service unavailable"
                running = false
                devices = []
                connectedIP = ""
                exitNodeID = ""
                registrationURL = nil
                canResumeProfile = false
                updateTraffic(nil)
            }
        }
    }

    private func apply(_ snapshot: (MacStatus, MacPreferences?, MacDNS?, Traffic?)) {
        let (status, prefs, dns, traffic) = snapshot
        self.prefs = prefs
        canResumeProfile = ["Running", "Stopped", "Starting"].contains(status.BackendState)
            && status.TailscaleIPs?.isEmpty == false
        let wasRunning = running
        running = status.BackendState == "Running"
        switch status.BackendState {
        case "Running": state = "Connected"
        case "Stopped": state = "Disconnected"
        case "NeedsLogin": state = "Headscale sign-in required"
        case "NeedsMachineAuth": state = "Waiting for device approval"
        default: state = status.BackendState
        }
        if wasRunning != running {
            log(running ? "VPN connected" : "VPN disconnected")
            if !running {
                profileNetwork = ""
                network = nil
                pendingNetwork = nil
                repairAwaitingCheck = false
                appliedProfileRevision = ""
                profileStatus = ""
                profileExitUnavailable = false
            }
            resetHealth(delay: running ? 1 : 0)
        }
        connectedIP = running ? status.TailscaleIPs?.first(where: { $0.contains(".") }) ?? "" : ""
        hostname = status.SelfNode?.HostName ?? ""
        let peers = (status.Peer ?? [:]).values.compactMap { $0.device(selfDevice: false) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        devices = running ? [status.SelfNode?.device(selfDevice: true)].compactMap { $0 } + peers : []
        let route = status.ExitNodeStatus?.ID ?? ""
        if route != exitNodeID {
            exitNodeID = route
            publicIP = ""
            publicIPRequestedAt = .distantPast
            log(route.isEmpty ? "Split tunnel active" : "Exit node active")
            resetHealth(delay: 4)
        }
        if let raw = status.AuthURL, let url = URL(string: raw), url.scheme == "https",
           url.host != nil, url.user == nil, url.password == nil {
            registrationURL = url
        } else { registrationURL = nil }
        if let lan = prefs?.ExitNodeAllowLANAccess { allowLocalNetwork = lan }
        dnsServers = dns?.Resolvers?.map(\.Addr) ?? []
        dnsDomains = Array(Set((dns?.SplitDNSRoutes ?? [:]).keys).union([dns?.CurrentTailnet?.MagicDNSSuffix].compactMap { $0 })).sorted()
        updateTraffic(traffic)
        if let prefs, profileDocument == nil { loadProfiles(prefs) }
        if running { applyExitPolicy() }
    }

    private func updateTraffic(_ sample: Traffic?) {
        guard let sample else {
            traffic = nil
            rxBytes = 0; txBytes = 0
            downloadBytesPerSecond = 0; uploadBytesPerSecond = 0
            rateHistory = []
            return
        }
        let now = Date()
        if let (old, date) = traffic, old.name == sample.name,
           sample.received >= old.received, sample.sent >= old.sent {
            let seconds = max(0.1, now.timeIntervalSince(date))
            rxBytes += sample.received - old.received
            txBytes += sample.sent - old.sent
            downloadBytesPerSecond = Int64(Double(sample.received - old.received) / seconds)
            uploadBytesPerSecond = Int64(Double(sample.sent - old.sent) / seconds)
            rateHistory = Array((rateHistory + [H2TRateSample(timestamp: now,
                download: Double(downloadBytesPerSecond), upload: Double(uploadBytesPerSecond))]).suffix(60))
        } else {
            rxBytes = 0; txBytes = 0
            downloadBytesPerSecond = 0; uploadBytesPerSecond = 0
            rateHistory = []
        }
        traffic = (sample, now)
    }

    private func change(_ arguments: [String], completion: ((Bool) -> Void)? = nil) {
        guard !busy else { completion?(false); return }
        busy = true
        revision += 1
        managementError = ""
        connectInFlight = arguments.first == "up"
        Task {
            let (ok, snapshot) = await Task.detached {
                let engine = Engine()
                let ok = (try? engine.call(arguments)) != nil
                return (ok, try? engine.snapshot())
            }.value
            if let snapshot { apply(snapshot) }
            let reachedRunning = arguments.first == "up" && snapshot?.0.BackendState == "Running"
            let waitingForApproval = arguments.first == "up" && registrationURL != nil
            if !ok && !reachedRunning && !waitingForApproval {
                managementError = arguments.first == "up" ? "Could not connect to Headscale." : "The VPN command did not complete."
            }
            connectInFlight = false
            busy = false
            completion?(ok)
        }
    }

    func connect(controlURL: String, hostname: String) {
        guard let url = URLComponents(string: controlURL), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path) else {
            managementError = "Enter an HTTPS Headscale server URL."
            return
        }
        // Bare up resumes the daemon's existing profile, including preferences
        // changed by the menu or CLI. Any up flag can trigger preference matching.
        let savedURL = prefs?.ControlURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if canResumeProfile && savedURL == controlURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            change(["up"])
            return
        }
        let name = (prefs?.Hostname).flatMap { $0.isEmpty ? nil : $0 } ?? hostname
        change(["up", "--login-server=\(controlURL)", "--hostname=\(name)", "--timeout=10s"])
    }

    func disconnect() { change(["down"]) }

    func rename(to name: String, completion: @escaping (Bool) -> Void) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", options: .regularExpression) != nil else {
            managementError = "Use a hostname of up to 63 letters, digits or hyphens."
            completion(false)
            return
        }
        change(["set", "--hostname=\(trimmed)"], completion: completion)
    }

    func setExitNode(_ id: String) {
        let route = H2TProfileRoute(exitID: id.isEmpty ? nil : id, allowLAN: allowLocalNetwork,
                                    networkDNS: prefs?.CorpDNS == false)
        overrideRoute(route, temporarily: false)
    }

    func setAllowLocalNetwork(_ enabled: Bool) {
        let selected = prefs?.ExitNodeID ?? exitNodeID
        let route = H2TProfileRoute(exitID: selected.isEmpty ? nil : selected,
                                    allowLAN: enabled, networkDNS: prefs?.CorpDNS == false)
        overrideRoute(route, temporarily: false)
    }

    func requestWiFiAccess() { location.requestWhenInUseAuthorization() }

    private func loadProfiles(_ prefs: MacPreferences) {
        let defaults = UserDefaults.standard
        do {
            profileDocument = try H2TProfileDocument.load(from: defaults) {
                let split = H2TProfileRoute(allowLAN: prefs.ExitNodeAllowLANAccess == true, networkDNS: prefs.CorpDNS == false)
                var exit = split
                exit.exitID = defaults.string(forKey: "macPreferredExit") ?? ""
                exit.legacyFallback = true
                let names = Set(defaults.stringArray(forKey: "macExitSSIDs") ?? [])
                    .filter { !$0.isEmpty && $0.utf8.count <= 32 }.sorted()
                let fallback = H2TNetworkProfile(id: "default", name: "Default", match: .fallback, route: split)
                var profiles = [fallback]
                if !names.isEmpty {
                    profiles.insert(.init(id: "wifi", name: "Selected Wi-Fi",
                                          match: .wifi, ssids: names, route: exit), at: 0)
                }
                var document = H2TProfileDocument(profiles: profiles)
                switch defaults.string(forKey: "macExitPolicy") {
                case "automatic": break
                case "on": document.override = .init(route: exit, networkKey: nil)
                case "off": document.override = .init(route: split, networkKey: nil)
                default:
                    var liveRoute = split
                    if let id = prefs.ExitNodeID, !id.isEmpty { liveRoute.exitID = id }
                    document.override = .init(id: Self.cliOverrideID, route: liveRoute, networkKey: nil, profileName: "Manual · Mac or CLI")
                }
                return document
            }
            profileError = ""
        } catch {
            profileError = error.localizedDescription
        }
    }

    private func editProfiles(_ edit: (inout H2TProfileDocument) throws -> Void) -> Bool {
        guard var document = profileDocument else { return false }
        do {
            try edit(&document)
            try document.save(to: .standard)
            profileDocument = document
            profileError = ""
            lastPolicyAttempt = .distantPast
            applyExitPolicy()
            return true
        } catch {
            profileError = error.localizedDescription
            return false
        }
    }

    @discardableResult func saveNetworkProfile(_ profile: H2TNetworkProfile, original: H2TNetworkProfile?) -> Bool {
        editProfiles { document in
            if let original {
                guard let index = document.profiles.firstIndex(of: original) else {
                    throw H2TProfileUIError("This profile changed. Reopen it and try again.")
                }
                document.profiles[index] = profile
            } else { document.profiles.append(profile) }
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
        guard let profile = profileDocument?.profiles.first(where: { $0.id == id }) else { return false }
        return setOverride(profile.route, name: profile.name, temporarily: temporarily)
    }

    @discardableResult func overrideRoute(_ route: H2TProfileRoute, temporarily: Bool) -> Bool {
        setOverride(route, name: nil, temporarily: temporarily)
    }

    private func setOverride(_ route: H2TProfileRoute, name: String?, temporarily: Bool) -> Bool {
        editProfiles { document in
            guard !temporarily || (running && !profileNetwork.isEmpty) else {
                throw H2TProfileUIError("Wait until Head to Tail identifies the current network.")
            }
            document.override = .init(route: route, networkKey: temporarily ? profileNetwork : nil, profileName: name)
        }
    }

    @discardableResult func resumeNetworkProfiles() -> Bool {
        editProfiles { $0.override = nil }
    }

    private func applyExitPolicy() {
        guard running, pathAvailable, !busy, var document = profileDocument,
              let prefs, let dns = prefs.CorpDNS, let lan = prefs.ExitNodeAllowLANAccess else { return }
        let ssid = wifiActive ? CWWiFiClient.shared().interface()?.ssid() : nil
        let observed: H2TProfileNetwork = wifiActive ? .wifi(ssid) : .other
        let now = ProcessInfo.processInfo.systemUptime
        if pendingNetwork != observed {
            pendingNetwork = observed
            networkSince = now
        }
        if network != observed {
            guard now - networkSince >= (observed == .wifi(nil) ? 8 : 2) else { return }
            network = observed
            resetHealth(delay: 1)
        }
        observedSSID = ssid ?? ""
        profileNetwork = observed == .wifi(nil) ? "" : observed.key
        if let key = document.override?.networkKey, observed != .wifi(nil), key != observed.key {
            document.override = nil
            do { try document.save(to: .standard); profileDocument = document }
            catch { profileError = error.localizedDescription; return }
        }

        let selection = document.selection(for: observed)
        let route = selection.route
        let current = prefs.ExitNodeID ?? exitNodeID
        if document.override?.id == Self.cliOverrideID {
            recordApplied(selection, revision: document.revision)
            return
        }
        // Wait for a known network before expiring or replacing a temporary route.
        if observed == .wifi(nil), document.override?.networkKey != nil { return }
        let exits = devices.filter { $0.exitNodeOption && !$0.selfDevice }
        let online = exits.filter(\.online).map(\.id)
        let wanted = route.selectedExit(current: current, available: online, online: online)
        let peerIP = exits.first(where: { $0.id == wanted })?.ips.first
        profileExitUnavailable = wanted == nil || (wanted != "" && peerIP == nil)
        guard !profileExitUnavailable, let wanted else {
            profileStatus = "\(selection.name) · Exit node unavailable"
            return
        }
        let acceptDNS = !route.networkDNS
        guard current != wanted || lan != route.allowLAN || dns != acceptDNS else {
            recordApplied(selection, revision: document.revision)
            return
        }
        profileStatus = "Applying \(selection.name)…"
        guard Date().timeIntervalSince(lastPolicyAttempt) >= 10 else { return }
        lastPolicyAttempt = Date()
        let args = ["set", "--exit-node=\(peerIP ?? "")",
                    "--exit-node-allow-lan-access=\(route.allowLAN)", "--accept-dns=\(acceptDNS)"]
        change(args) { ok in
            self.profileStatus = ok ? "Verifying \(selection.name)…" : "Could not apply \(selection.name). Retrying shortly."
        }
    }

    private func recordApplied(_ selection: H2TProfileSelection, revision: UUID) {
        appliedProfile = selection.name
        appliedProfileRevision = revision.uuidString
        profileReason = selection.reason
        profileStatus = ""
        profileExitUnavailable = false
    }

    func ping(_ device: H2TDevice) {
        guard let ip = device.ips.first, pingBusy.insert(device.id).inserted else { return }
        Task {
            let result = await Task.detached { Result { try Engine().ping(ip) } }.value
            pingBusy.remove(device.id)
            switch result {
            case .success(let pong): pingResults[device.id] = pong
            case .failure(let error): pingResults[device.id] = error.localizedDescription
            }
        }
    }

    func formattedBytes(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func scheduleHealth(after seconds: TimeInterval) {
        nextHealth = ProcessInfo.processInfo.systemUptime + seconds
        recoveryNextCheck = running && pathAvailable ? Date().addingTimeInterval(seconds) : nil
    }

    private func resetHealth(delay: TimeInterval) {
        healthEpoch = UUID()
        healthTask?.cancel()
        healthFailures = 0
        recoveryExitUnavailable = false
        scheduleHealth(after: delay)
        recoveryStatus = !running ? "Inactive" : pathAvailable ? "Checking connection…" : "Waiting for a network"
    }

    private func checkHealthIfDue() {
        guard running, pathAvailable, ProcessInfo.processInfo.systemUptime >= nextHealth else { return }
        refreshPublicIP(force: true)
    }

    func checkHealthNow() { refreshPublicIP(force: true) }

    func refreshPublicIP(force: Bool = false) {
        guard !publicIPBusy, !busy, !running || pathAvailable,
              force || Date().timeIntervalSince(publicIPRequestedAt) >= 30 else { return }
        publicIPBusy = true
        publicIPRequestedAt = Date()
        let epoch = healthEpoch
        let checkVPN = running
        recoveryNextCheck = nil
        healthTask = Task {
            defer { publicIPBusy = false; healthTask = nil }
            async let numeric = Result { try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.ipv4URL) }
            async let named = Result { try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.namedURL) }
            let (ipv4, web) = await (numeric, named)
            guard !Task.isCancelled, epoch == healthEpoch else { return }
            let address = try? ipv4.get()
            let namedAddress = try? web.get()
            publicIP = address ?? namedAddress ?? ""
            publicIPError = publicIP.isEmpty ? "Public IP unavailable" : ""
            guard checkVPN else { return }
            recoveryCheckedAt = Date()
            if address != nil || namedAddress != nil {
                let message = namedAddress == nil ? "IPv4 reachable · web check failed" : "Internet reachable"
                if recoveryLastCheck != message { log(message) }
                recoveryLastSuccess = Date()
                recoveryStatus = message
                recoveryLastCheck = message
                recoveryExitUnavailable = false
                healthFailures = 0
                scheduleHealth(after: 60)
            } else {
                let message = exitNodeID.isEmpty ? "Internet unavailable · checking again" : "Exit internet unverified · checking again"
                if recoveryLastCheck != message { log(message) }
                recoveryStatus = message
                recoveryLastCheck = message
                let delay = healthIntervals[min(healthFailures, healthIntervals.count - 1)]
                healthFailures += 1
                scheduleHealth(after: delay * (ProcessInfo.processInfo.isLowPowerModeEnabled ? 2 : 1))
                if healthFailures >= 2, !exitNodeID.isEmpty, !repairAwaitingCheck,
                   Date().timeIntervalSince(lastRepair) >= 120, let interface = physicalInterface,
                   let server = prefs?.ControlURL, var target = URLComponents(string: server),
                   target.scheme == "https", target.host != nil, target.user == nil, target.password == nil {
                    target.path = "/health"
                    target.query = nil
                    target.fragment = nil
                    let available = if let url = target.url {
                        await Task.detached {
                            (try? Engine.command(URL(fileURLWithPath: "/usr/bin/curl"),
                                ["-q", "--noproxy", "*", "--interface", "if!" + interface,
                                 "--max-time", "6", "--fail", "--silent", "--output", "/dev/null", url.absoluteString])) != nil
                        }.value
                    } else { false }
                    guard !Task.isCancelled, epoch == healthEpoch else { return }
                    if available, !busy {
                        recoveryExitUnavailable = true
                        log("Exit checks failed while Headscale was reachable on the network")
                        refreshTunnelConnections()
                        return
                    }
                }
            }
            if repairAwaitingCheck {
                log(publicIP.isEmpty ? "Internet still unavailable after refresh" : "Internet reachable after refresh")
                repairAwaitingCheck = false
            }
        }
    }

    func runConnectivityChecks() {
        guard !diagnosticsRunning else { return }
        diagnosticsRunning = true
        diagnosticResults = [H2TDiagnosticResult(id: "VPN connection", passed: running, detail: state)]
        let context = (connectedIP, exitNodeID)
        let peer = devices.first { $0.exitNode && $0.online && !$0.dnsName.isEmpty }
            ?? devices.first { !$0.selfDevice && $0.online && !$0.dnsName.isEmpty }
        Task {
            defer { diagnosticsRunning = false; diagnosticsCheckedAt = Date() }
            for (label, endpoint) in [("Internet · IPv4", H2TConnectivityProbe.ipv4URL), ("Public DNS", H2TConnectivityProbe.namedURL)] {
                await check(label) { try await H2TConnectivityProbe.publicIP(at: endpoint) }
            }
            if let peer, let ip = peer.ips.first {
                await check("Headscale DNS") {
                    let addresses = try await H2TConnectivityProbe.resolve(peer.dnsName)
                    guard !Set(addresses).isDisjoint(with: peer.ips) else { throw Engine.Failure("Unexpected private address.") }
                    return "\(peer.dnsName) → \(addresses.joined(separator: ", "))"
                }
                await check("Peer ping") { try await Task.detached { try Engine().ping(ip) }.value }
            } else {
                for label in ["Headscale DNS", "Peer ping"] {
                    diagnosticResults.append(H2TDiagnosticResult(id: label, passed: false, detail: "No online peer to test."))
                }
            }
            if context != (connectedIP, exitNodeID) {
                diagnosticResults.append(H2TDiagnosticResult(id: "Network changed", passed: false, detail: "Run the checks again."))
            }
        }
    }

    private func check(_ label: String, _ operation: () async throws -> String) async {
        do {
            let detail = try await operation()
            diagnosticResults.append(H2TDiagnosticResult(id: label, passed: true, detail: detail))
        } catch {
            diagnosticResults.append(H2TDiagnosticResult(id: label, passed: false, detail: error.localizedDescription))
        }
    }

    func repairConnection() {
        guard running, pathAvailable, !busy, Date().timeIntervalSince(lastRepair) >= 60 else { return }
        refreshTunnelConnections()
    }

    private func refreshTunnelConnections() {
        lastRepair = Date()
        resetHealth(delay: 2)
        recoveryStatus = "Refreshing connections…"
        log("Refreshing tunnel connections")
        change(["debug", "rebind"]) { ok in
            self.recoveryStatus = ok ? "Verifying connection…" : "Repair failed"
            self.log(ok ? "Tunnel connections refreshed" : "Tunnel refresh failed")
            self.repairAwaitingCheck = ok
            self.scheduleHealth(after: 1)
        }
    }

    private func log(_ message: String) {
        recoveryEvents = Array((recoveryEvents + ["\(Date().formatted(date: .omitted, time: .standard)) · \(message)"]).suffix(40))
        UserDefaults.standard.set(recoveryEvents, forKey: "macRecoveryEvents")
    }
}

private extension Result where Failure == Error {
    init(_ operation: () async throws -> Success) async {
        do { self = .success(try await operation()) }
        catch { self = .failure(error) }
    }
}

@MainActor
struct HeadToTailMac: App {
    @StateObject private var vpn = H2TVPNController()
    @StateObject private var admin = H2TAdminStore()
    @State private var tab = "home"
    @AppStorage("headscaleControlURL") private var server = H2TConfig.defaultControlURL
    @AppStorage("headscaleNodeName") private var name = "head-to-tail-mac"
    @Environment(\.openWindow) private var openWindow

    private static let logo = Bundle.main.url(forResource: "H2TLogo", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
        ?? NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Head to Tail")
        ?? NSImage()

    private var menuLogo: NSImage {
        let status = vpn.menuConnectionState
        let dimmed = status == .connecting && !vpn.menuPulseBright &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let color = status.color.withAlphaComponent(dimmed ? 0.25 : 1)
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            Self.logo.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            let rim = NSBezierPath(ovalIn: NSRect(x: 11.5, y: 0, width: 8, height: 8))
            NSColor.black.withAlphaComponent(0.85).setFill()
            rim.fill()
            let dot = NSBezierPath(ovalIn: NSRect(x: 12.5, y: 1, width: 6, height: 6))
            color.setFill()
            dot.fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    private func connect() { vpn.connect(controlURL: server, hostname: name) }

    var body: some Scene {
        Window("Head to Tail", id: "dashboard") {
            TabView(selection: $tab) {
                NavigationStack {
                    H2THomeView(vpn: vpn, connect: {
                        if server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tab = "settings" }
                        else { connect() }
                    }, needsSetup: server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                    .tabItem { Label("Home", systemImage: "house.fill") }.tag("home")
                NavigationStack { H2TDevicesView(vpn: vpn) }
                    .tabItem { Label("Devices", systemImage: "desktopcomputer") }.tag("devices")
                NavigationStack { H2TAdminDestination() }
                    .tabItem { Label("Admin", systemImage: "person.badge.key.fill") }.tag("admin")
                NavigationStack { H2TSettingsView(vpn: vpn, controlURL: $server, nodeName: $name) }
                    .tabItem { Label("Settings", systemImage: "gearshape.fill") }.tag("settings")
            }
            .environmentObject(admin)
            .tint(H2TStyle.mint)
            .frame(minWidth: 480, minHeight: 420)
            .onAppear { vpn.startPolling(admin: admin) }
        }
        .defaultSize(width: 600, height: 770)
        .commands {
            CommandMenu("Dashboard") {
                Button("Home") { show("home") }.keyboardShortcut("1")
                Button("Devices") { show("devices") }.keyboardShortcut("2")
                Button("Admin") { show("admin") }.keyboardShortcut("3")
                Button("Settings") { show("settings") }.keyboardShortcut(",", modifiers: .command)
            }
        }

        MenuBarExtra {
            Text(vpn.connectedIP.isEmpty ? vpn.state : "\(vpn.state) · \(vpn.connectedIP)")
            if !vpn.managementError.isEmpty { Text(vpn.managementError) }
            Button(vpn.running ? "Disconnect VPN" : "Connect to Headscale") {
                if vpn.running { vpn.disconnect() } else { connect() }
            }.disabled(vpn.busy)
            if vpn.running {
                if !vpn.appliedProfile.isEmpty { Text("Profile · \(vpn.appliedProfile)") }
                if !vpn.profileStatus.isEmpty { Text(vpn.profileStatus) }
                if vpn.profileDocument?.override != nil {
                    Button("Resume automatic profiles") { vpn.resumeNetworkProfiles() }.disabled(vpn.busy)
                }
                Menu("Exit node") {
                    Picker("Active exit node", selection: Binding(
                        get: { vpn.exitNodeID }, set: { vpn.setExitNode($0) }
                    )) {
                        Text("None · Split tunnel").tag("")
                        ForEach(vpn.devices.filter { $0.exitNodeOption && !$0.selfDevice }) { device in
                            Text(admin.node(for: device.ips)?.title ?? device.title).tag(device.id)
                        }
                    }
                    .pickerStyle(.inline)

                    Divider()
                    Toggle("Allow local network access", isOn: Binding(
                        get: { vpn.allowLocalNetwork }, set: { vpn.setAllowLocalNetwork($0) }
                    ))
                }.disabled(vpn.busy)
            }
            Divider()
            Button("Open Head to Tail") { show("home") }
            Button("Devices") { show("devices") }
            Button("Admin") { show("admin") }
            Button("Settings") { show("settings") }
            Divider()
            Button("Quit Head to Tail") { NSApplication.shared.terminate(nil) }
        } label: {
            Image(nsImage: menuLogo)
                .accessibilityLabel("Head to Tail · \(vpn.menuConnectionState.label)")
                .onAppear { vpn.startPolling(admin: admin) }
        }
    }

    private func show(_ destination: String) {
        tab = destination
        openWindow(id: "dashboard")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

@main
enum EntryPoint {
    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--check-engine" {
            do {
                let status = try Engine().status(socket: CommandLine.arguments[2])
                print("Engine: \(status.BackendState), peers: \(status.Peer?.count ?? 0)")
                if CommandLine.arguments[2] == Engine.socket, status.BackendState == "Running" {
                    let (_, prefs, dns, traffic) = try Engine().snapshot()
                    guard prefs != nil, dns != nil, let traffic else {
                        throw Engine.Failure("The Mac dashboard could not load its full snapshot.")
                    }
                    print("Dashboard: settings and DNS loaded, traffic counter interface \(traffic.name).")
                }
            } catch {
                fputs("Could not query the Head to Tail engine.\n", stderr)
                exit(1)
            }
        } else {
            HeadToTailMac.main()
        }
    }
}
