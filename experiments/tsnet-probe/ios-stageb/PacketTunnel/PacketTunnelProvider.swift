import Foundation
import NetworkExtension
import Network

// Head to Tail: native iOS Packet Tunnel using the embedded Go Tailscale engine.
// The host configures an HTTPS Headscale controlURL in its VPN profile.
// Keep the existing persistent identity and signing configuration intact.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var packetPump: H2TPacketFlowPump?
    private var localJITEnabled = false
    private var allowLocalNetwork = false
    private var useNetworkDNSInSplitTunnel = false
    private var startupCompletion: ((Error?) -> Void)?
    private var policyTimer: DispatchSourceTimer?
    private var networkMonitor: NWPathMonitor?
    private var recoveryPolicy = H2TRecoveryPolicy()
    private var recoveryWork: DispatchWorkItem?
    private let recoveryQueue = DispatchQueue(label: "dev.headtotail.recovery", qos: .utility)
    private var recoveryEpoch = 0 {
        didSet {
            recoveryPolicy.changedContext()
            observationEpoch = UUID().uuidString
            shared?.set(observationEpoch, forKey: "recoveryEpoch")
            shared?.set(false, forKey: "recoveryExitUnavailable")
            hostObservation = nil
            lightProbe = false
        }
    }
    private var observationEpoch = UUID().uuidString
    private var hostObservation: (time: TimeInterval, ok: Bool)?
    private var lightProbe = false
    private var manualRepairPending = false
    private var pathClass = "Network"
    private var lowData = false
    private var degradationStarted: TimeInterval?
    private var lastGoodStatus = ""
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var recoveryInFlight = false
    private var recoveryOperation = 0
    private var recoveryStopped = true
    private var pathAvailable = false
    private var pathSignature: String?
    private let profileQueue = DispatchQueue(label: "dev.headtotail.profile", qos: .userInitiated)
    private var startupPathMonitor: NWPathMonitor?
    private var startupIP: String?
    private var profileInterface: H2TProfileNetwork?
    private var unknownSSIDSince: TimeInterval?
    private var profileRetry: DispatchWorkItem?
    private var profileNeedsReconcile = false
    private var policyLookup = 0
    private var policyChanging = false
    private var generation = 0
    private var startupDeadline = Date.distantPast
    private let shared = UserDefaults(suiteName: (Bundle.main.object(forInfoDictionaryKey: "H2TAppGroup") as? String ?? "group.dev.headtotail.ios"))

    private func publish(_ state: String, error: String = "", ip: String = "", registrationURL: String = "") {
        shared?.set(state, forKey: "tunnelState")
        shared?.set(error, forKey: "tunnelError")
        shared?.set(ip, forKey: "tunnelIP")
        shared?.set(registrationURL, forKey: "registrationURL")
    }

    // The host talks only to the running VPN extension, never to a second tsnet instance.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let data = try? JSONSerialization.jsonObject(with: messageData) as? [String: String],
              let action = data["action"], ["status", "rename", "policyRefresh", "ping", "repair", "checkHealth", "healthObservation"].contains(action),
              let raw = String(data: messageData, encoding: .utf8) else {
            completionHandler?(replyData(ok: false, error: "Invalid management request"))
            return
        }
        if action == "repair" || action == "checkHealth" || action == "healthObservation" {
            DispatchQueue.main.async {
                guard self.recoveryAllowed else {
                    completionHandler?(self.replyData(ok: false, error: "Connect the VPN before requesting recovery"))
                    return
                }
                if action == "healthObservation" {
                    if data["epoch"] == self.observationEpoch,
                       data["route"] == (self.shared?.string(forKey: "activeExitNodeID") ?? ""),
                       data["ip"] == self.shared?.string(forKey: "tunnelIP"),
                       let value = data["value"], ["ok", "failed"].contains(value) {
                        let isOK = value == "ok"
                        let previous = self.hostObservation?.ok
                        self.hostObservation = (self.uptime, isOK)
                        if self.pathAvailable && ((previous != false && !isOK) ||
                            (isOK && self.degradationStarted != nil)) {
                            self.scheduleRecovery(after: 1, refresh: false)
                        }
                    }
                } else {
                    self.setRecoveryStatus("Checking connection", event: action == "repair" ? "Repair requested" : "Check requested")
                    self.scheduleRecovery(after: 0, refresh: action == "repair")
                }
                completionHandler?(self.replyData(ok: true, error: ""))
            }
            return
        }
        if action == "policyRefresh" {
            DispatchQueue.main.async {
                self.shared?.synchronize()
                self.policyLookup += 1
                self.checkNetworkPolicy()
                completionHandler?(self.replyData(ok: true, error: ""))
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let response = raw.withCString { pointer -> Data? in
                guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: pointer)) else { return nil }
                defer { H2TFreeCString(result) }
                return String(cString: result).data(using: .utf8)
            }
            completionHandler?(response)
        }
    }

    // Capture DNS during startup, before route changes. Applying either route
    // mode must not block on an additional LocalAPI request.
    private let dnsLock = NSLock()
    private var cachedDNS: (servers: [String], domains: [String], magic: Bool) = ([], [], false)

    private func captureDNS(_ snapshot: [String: Any]) {
        dnsLock.lock()
        cachedDNS = (snapshot["dnsServers"] as? [String] ?? [],
                     snapshot["dnsDomains"] as? [String] ?? [],
                     snapshot["magicDNS"] as? Bool ?? false)
        dnsLock.unlock()
    }

    private func managedSettings(ipv4: String, fullTunnel: Bool, lan: Bool? = nil, networkDNS: Bool? = nil) -> NEPacketTunnelNetworkSettings {
        dnsLock.lock()
        let dns = cachedDNS
        dnsLock.unlock()
        return h2tTunnelSettings(ipv4: ipv4, fullTunnel: fullTunnel,
                                 dnsServers: dns.servers, dnsDomains: dns.domains, magicDNS: dns.magic,
                                 localJIT: localJITEnabled, allowLocalNetwork: lan ?? allowLocalNetwork,
                                 useNetworkDNSInSplitTunnel: networkDNS ?? useNetworkDNSInSplitTunnel)
    }

    private func startPolicyMonitoring() {
        stopPolicyMonitoring()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(15))
        timer.setEventHandler { [weak self] in self?.checkNetworkPolicy() }
        policyTimer = timer
        timer.resume()
        let monitor = NWPathMonitor()
        recoveryStopped = false
        recoveryPolicy = H2TRecoveryPolicy(reconnects: shared?.array(forKey: "recoveryReconnects") as? [Double] ?? [])
        setRecoveryStatus("Checking connection")
        let token = generation
        monitor.pathUpdateHandler = { [weak self] path in
            let kind: String
            if path.usesInterfaceType(.wifi) { kind = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { kind = "Mobile data" }
            else if path.usesInterfaceType(.wiredEthernet) { kind = "Ethernet" }
            else { kind = "Network" }
            let signature = "\(path.status == .satisfied)|\(kind)|\(path.supportsIPv4)|\(path.supportsIPv6)"
            DispatchQueue.main.async {
                guard let self, self.generation == token, !self.recoveryStopped else { return }
                self.pathClass = kind
                self.lowData = path.isConstrained
                self.observeProfilePath(path)
                self.networkPathChanged(available: path.status == .satisfied, signature: signature)
            }
        }
        networkMonitor = monitor
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func stopPolicyMonitoring() {
        profileRetry?.cancel()
        profileRetry = nil
        startupPathMonitor?.cancel()
        startupPathMonitor = nil
        startupIP = nil
        policyTimer?.cancel()
        policyTimer = nil
        networkMonitor?.cancel()
        networkMonitor = nil
        policyChanging = false
        recoveryStopped = true
        recoveryOperation += 1
        recoveryInFlight = false
        degradationStarted = nil
        lastGoodStatus = ""
        manualRepairPending = false
        recoveryEpoch += 1
        recoveryWork?.cancel()
        recoveryWork = nil
        shared?.removeObject(forKey: "recoveryNextCheck")
        shared?.removeObject(forKey: "recoveryLastSuccess")
        reasserting = false
        pathSignature = nil
        pathAvailable = false
    }

    // A path which cannot currently carry traffic has no profile match. In
    // particular, lack of an SSID does not identify a cellular interface.
    private func observeProfilePath(_ path: Network.NWPath) {
        let kind: H2TProfileNetwork?
        if path.status != .satisfied { kind = nil }
        else if path.usesInterfaceType(.wifi) { kind = .wifi(nil) }
        else if path.usesInterfaceType(.cellular) { kind = .cellular }
        else { kind = .other }
        if kind != profileInterface {
            profileInterface = kind
            policyLookup += 1
            unknownSSIDSince = nil
        }
    }

    private func retryProfile(after delay: Double = 0.4) {
        guard profileRetry == nil else { return }
        let token = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.profileRetry = nil
            self.checkNetworkPolicy()
        }
        profileRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func profileMayApply(_ token: Int) -> Bool {
        token == generation && !(shared?.bool(forKey: "connectionPaused") ?? true)
            && (startupIP != nil || !recoveryStopped)
    }

    private func checkNetworkPolicy() {
        let token = generation
        guard profileMayApply(token) else { return }
        if startupIP != nil && Date() >= startupDeadline {
            failStartup(h2tError("Timed out waiting for the network profile."))
            return
        }
        guard let interface = profileInterface else {
            if startupIP != nil { retryProfile() }
            return
        }
        guard !policyChanging, !recoveryInFlight else { retryProfile(after: 1); return }
        policyLookup += 1
        let lookup = policyLookup
        if interface != .wifi(nil) {
            applyNetworkProfile(interface)
            return
        }
        NEHotspotNetwork.fetchCurrent { [weak self] wifi in
            DispatchQueue.main.async {
                guard let self, self.profileMayApply(token), lookup == self.policyLookup,
                      self.profileInterface == interface else { return }
                if let ssid = wifi?.ssid, !ssid.isEmpty {
                    self.unknownSSIDSince = nil
                    self.applyNetworkProfile(.wifi(ssid))
                } else {
                    let now = ProcessInfo.processInfo.systemUptime
                    if self.unknownSSIDSince == nil { self.unknownSSIDSince = now }
                    if now - (self.unknownSSIDSince ?? now) >= 4 {
                        self.applyNetworkProfile(.wifi(nil))
                    } else { self.retryProfile(after: 1) }
                }
            }
        }
    }

    private func profileError(_ reason: String) {
        shared?.set(reason, forKey: "profileStatus")
        if startupIP != nil { failStartup(h2tError(reason)) }
    }

    private func applyNetworkProfile(_ network: H2TProfileNetwork) {
        let token = generation
        guard profileMayApply(token), let shared else { return }
        guard !policyChanging, !recoveryInFlight else { retryProfile(); return }
        let ip = startupIP ?? shared.string(forKey: "tunnelIP") ?? ""
        guard !ip.isEmpty else { return }
        var doc: H2TProfileDocument
        do { doc = try H2TProfileDocument.load(from: shared) }
        catch { profileError("Cannot load network profiles: " + error.localizedDescription); return }
        let ssid: String?
        if case .wifi(let name) = network { ssid = name } else { ssid = nil }
        shared.set(ssid ?? "", forKey: "networkSSID")
        shared.set(network.key, forKey: "profileNetworkKey")
        if let item = doc.override, let key = item.networkKey, key != network.key {
            // An unreadable SSID alone cannot prove that a Wi-Fi override ended.
            // Keep it effective while the Wi-Fi interface remains ambiguous.
            if network == .wifi(nil) && key.hasPrefix("wifi:") {
                doc.override?.networkKey = network.key
            } else {
                shared.set(item.id, forKey: H2TProfileDocument.expiredOverrideKey)
                doc.override = nil
            }
        }
        let selected = doc.selection(for: network)
        let revision = doc.revision
        let lookup = policyLookup
        shared.set(selected.name, forKey: "profileRequestedName")
        shared.set(revision.uuidString, forKey: "profileRequestedRevision")
        let starting = startupIP != nil
        let currentID = shared.string(forKey: "activeExitNodeID") ?? ""

        // A split profile with unchanged DNS needs no engine poll or OS rewrite.
        if !starting, selected.route.exitID == nil, currentID.isEmpty, !profileNeedsReconcile,
           selected.route.networkDNS == useNetworkDNSInSplitTunnel {
            acknowledge(selected, revision: revision, exitID: "", lan: false, dns: selected.route.networkDNS)
            return
        }
        policyChanging = true
        profileQueue.async {
            let data = self.bridgeRecovery("profileStatus")
            DispatchQueue.main.async {
                guard self.profileMayApply(token) else { return }
                guard self.profileCurrent(lookup, revision) else { self.policyChanging = false; self.retryProfile(); return }
                guard let snapshot = data["snapshot"] as? [String: Any], data["ok"] as? Bool == true,
                      let engineID = snapshot["exitNodeID"] as? String else {
                    self.policyChanging = false
                    self.profileError("Could not read the active VPN route.")
                    return
                }
                let exits = (snapshot["devices"] as? [[String: Any]] ?? []).filter {
                    $0["exitNodeOption"] as? Bool == true && $0["self"] as? Bool != true
                }
                let available = exits.compactMap { $0["id"] as? String }
                let online = exits.filter { $0["online"] as? Bool == true }.compactMap { $0["id"] as? String }
                guard let target = selected.route.selectedExit(current: engineID, available: available, online: online) else {
                    self.policyChanging = false
                    shared.set(true, forKey: "profileExitUnavailable")
                    self.profileError("\(selected.name) wants an exit node that is unavailable.")
                    return
                }
                if starting { self.captureDNS(snapshot) }
                let lan = !target.isEmpty && selected.route.allowLAN
                let dns = target.isEmpty && selected.route.networkDNS
                if !starting, !self.profileNeedsReconcile, currentID == target, engineID == target,
                   lan == self.allowLocalNetwork, dns == self.useNetworkDNSInSplitTunnel {
                    self.policyChanging = false
                    self.acknowledge(selected, revision: revision, exitID: target, lan: lan, dns: dns)
                    return
                }

                self.profileQueue.async {
                    // This operation may have waited on another bridge call.
                    let valid = DispatchQueue.main.sync {
                        self.profileMayApply(token) && self.profileCurrent(lookup, revision)
                    }
                    let changedEngine = target != engineID
                    let accepted = valid && (!changedEngine || self.setEngineExit(target))
                    DispatchQueue.main.async {
                        guard self.profileMayApply(token) else { return }
                        guard accepted else {
                            self.policyChanging = false
                            if !valid { self.retryProfile(); return }
                            self.profileError("The engine could not apply the selected exit node.")
                            return
                        }
                        guard self.profileCurrent(lookup, revision) else {
                            self.undoProfile(engineID, needed: changedEngine, token: token, failure: nil)
                            return
                        }
                        let settings = self.managedSettings(ipv4: ip, fullTunnel: !target.isEmpty,
                                                            lan: lan, networkDNS: dns)
                        self.setTunnelNetworkSettings(settings) { error in
                            DispatchQueue.main.async {
                                guard self.profileMayApply(token) else { return }
                                if let error {
                                    self.undoProfile(engineID, needed: changedEngine, token: token,
                                                     failure: "iOS rejected the profile: " + error.localizedDescription)
                                    return
                                }
                                self.policyChanging = false
                                self.profileNeedsReconcile = false
                                self.acknowledge(selected, revision: revision, exitID: target, lan: lan, dns: dns)
                                if !self.profileCurrent(lookup, revision) {
                                    self.retryProfile()
                                } else if starting {
                                    self.finishProfileStartup(ip: ip)
                                } else {
                                    self.recoveryRouteChanged()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func profileCurrent(_ lookup: Int, _ revision: UUID) -> Bool {
        guard policyLookup == lookup, profileInterface != nil, let shared,
              let doc = try? H2TProfileDocument.load(from: shared) else { return false }
        return revision == doc.revision
    }

    private func setEngineExit(_ id: String) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: ["action": "profileExit", "value": id]),
              let command = String(data: data, encoding: .utf8) else { return false }
        return command.withCString { c in
            guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: c)) else { return false }
            defer { H2TFreeCString(result) }
            guard let data = String(cString: result).data(using: .utf8),
                  let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return reply["ok"] as? Bool == true
        }
    }

    private func undoProfile(_ oldID: String, needed: Bool, token: Int, failure: String?) {
        profileQueue.async {
            let valid = DispatchQueue.main.sync { self.profileMayApply(token) }
            let restored = valid && (!needed || self.setEngineExit(oldID))
            DispatchQueue.main.async {
                guard self.generation == token else { return }
                self.policyChanging = false
                guard self.profileMayApply(token) else { return }
                if !restored {
                    self.profileNeedsReconcile = true
                    self.profileError("Profile rollback failed; the route needs verification.")
                } else if let failure {
                    self.profileNeedsReconcile = true
                    self.profileError(failure)
                } else { self.retryProfile() }
            }
        }
    }

    private func acknowledge(_ selection: H2TProfileSelection, revision: UUID, exitID: String, lan: Bool, dns: Bool) {
        allowLocalNetwork = lan
        useNetworkDNSInSplitTunnel = dns
        shared?.set(exitID, forKey: "activeExitNodeID")
        shared?.set(!exitID.isEmpty, forKey: "fullTunnel")
        shared?.set(lan, forKey: "allowLocalNetworkActive")
        shared?.set(dns, forKey: "useNetworkDNSInSplitTunnelActive")
        shared?.set(selection.name, forKey: "profileAppliedName")
        shared?.set(selection.reason, forKey: "profileAppliedReason")
        shared?.set(revision.uuidString, forKey: "profileAppliedRevision")
        shared?.set(false, forKey: "profileExitUnavailable")
        shared?.set("", forKey: "profileStatus")
    }

    private func finishProfileStartup(ip: String) {
        startupIP = nil
        startupPathMonitor?.cancel()
        startupPathMonitor = nil
        packetPump = H2TPacketFlowPump(flow: packetFlow,
            localJIT: localJITEnabled ? H2TLocalJIT(tailnetIPv4: ip) : nil)
        shared?.set(localJITEnabled, forKey: "localJITActive")
        packetPump?.start()
        publish("connected", ip: ip)
        startPolicyMonitoring()
        let callback = startupCompletion
        startupCompletion = nil
        callback?(nil)
    }

    // All recovery state belongs to the main queue. Blocking bridge work runs
    // on one serial queue; epochs discard results from an older network/route.
    private func setRecoveryStatus(_ status: String, event: String? = nil) {
        shared?.set(status, forKey: "recoveryStatus")
        if let event {
            let formatter = ISO8601DateFormatter()
            var events = shared?.stringArray(forKey: "recoveryEvents") ?? []
            events.append("\(formatter.string(from: Date())) · \(event)")
            shared?.set(Array(events.suffix(40)), forKey: "recoveryEvents")
            NSLog("Head to Tail recovery: %@", event)
        }
    }

    private var recoveryAllowed: Bool {
        !recoveryStopped && !(shared?.bool(forKey: "connectionPaused") ?? false)
            && shared?.string(forKey: "tunnelState") == "connected"
    }

    private func networkPathChanged(available: Bool, signature: String) {
        guard recoveryAllowed, signature != pathSignature else { return }
        pathSignature = signature
        pathAvailable = available
        recoveryEpoch += 1
        policyLookup += 1
        recoveryWork?.cancel()
        if available {
            setRecoveryStatus("Checking connection", event: "\(pathClass) available; verifying connection")
            scheduleRecovery(after: 4, refresh: false)
            checkNetworkPolicy()
        } else {
            manualRepairPending = false
            shared?.removeObject(forKey: "recoveryNextCheck")
            if degradationStarted == nil { degradationStarted = uptime }
            setRecoveryStatus("Waiting for network", event: "Network unavailable")
        }
    }

    private func recoveryRouteChanged() {
        recoveryEpoch += 1
        guard recoveryAllowed, pathAvailable else { return }
        setRecoveryStatus("Checking connection", event: fullExit ? "Exit route applied" : "Split route applied")
        scheduleRecovery(after: 2, refresh: false)
    }

    private var fullExit: Bool { shared?.bool(forKey: "fullTunnel") == true }

    private func scheduleRecovery(after delay: TimeInterval, refresh: Bool) {
        guard recoveryAllowed, pathAvailable else { return }
        manualRepairPending = manualRepairPending || refresh
        recoveryWork?.cancel()
        let token = generation
        let epoch = recoveryEpoch
        let wait = manualRepairPending ? min(2, delay) : delay
        shared?.set(Date().addingTimeInterval(wait), forKey: "recoveryNextCheck")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.recoveryEpoch == epoch,
                  self.recoveryAllowed, self.pathAvailable else { return }
            if self.policyChanging || self.recoveryInFlight {
                self.scheduleRecovery(after: 2, refresh: false)
                return
            }
            self.shared?.removeObject(forKey: "recoveryNextCheck")
            let manual = self.manualRepairPending
            self.manualRepairPending = false
            if manual && self.recoveryPolicy.manualRefresh(now: self.uptime) {
                self.performRecovery(reconnect: false)
            } else {
                self.runHealthCheck()
            }
        }
        recoveryWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    private func bridgeRecovery(_ action: String, value: String = "", exitID: String = "") -> [String: Any] {
        let payload = ["action": action, "value": value, "exitID": exitID]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = String(data: data, encoding: .utf8) else { return [:] }
        return request.withCString { raw in
            guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: raw)) else { return [:] }
            defer { H2TFreeCString(result) }
            guard let bytes = String(cString: result).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
            return object
        }
    }

    private func runHealthCheck() {
        guard recoveryAllowed, pathAvailable, !recoveryInFlight, !policyChanging else { return }
        recoveryInFlight = true
        recoveryOperation += 1
        let operation = recoveryOperation
        let epoch = recoveryEpoch
        let token = generation
        let cellular = pathClass == "Mobile data"
        let light = lightProbe
        let mode = (cellular ? "cellular" : "wifi") + (light ? "-light" : recoveryPolicy.failures > 0 ? "-confirm" : "")
        let exitID = shared?.string(forKey: "activeExitNodeID") ?? ""
        recoveryQueue.async {
            let reply = self.bridgeRecovery("health", value: mode, exitID: exitID)
            DispatchQueue.main.async {
                guard operation == self.recoveryOperation else { return }
                self.recoveryInFlight = false
                guard token == self.generation, self.recoveryAllowed, self.pathAvailable else { return }
                guard epoch == self.recoveryEpoch else {
                    if self.shared?.object(forKey: "recoveryNextCheck") == nil {
                        self.scheduleRecovery(after: 2, refresh: false)
                    }
                    return
                }
                let health = H2THealthEvidence(reply, light: light)
                let recentInbound = self.packetPump?.hasRecentInbound(now: self.uptime) == true
                let hostOK = self.hostObservation.map { $0.ok && self.uptime - $0.time < 12 } ?? false
                let hostFailed = self.hostObservation.map { !$0.ok && self.uptime - $0.time < 45 } ?? false
                let outcome = self.recoveryPolicy.observe(health, exit: self.fullExit, recentInbound: recentInbound,
                    hostOK: hostOK, hostFailed: hostFailed, cellular: cellular, lowPower: self.lowData || ProcessInfo.processInfo.isLowPowerModeEnabled,
                    uptime: self.uptime, wall: Date().timeIntervalSince1970)
                self.shared?.set(Date(), forKey: "recoveryCheckedAt")
                self.shared?.set(health?.summary ?? "VPN status unavailable", forKey: "recoveryLastCheck")
                self.shared?.set(outcome.exitUnavailable, forKey: "recoveryExitUnavailable")
                self.lightProbe = outcome.lightNext
                var event: String?
                if outcome.healthy {
                    self.shared?.set(Date(), forKey: "recoveryLastSuccess")
                    if let started = self.degradationStarted {
                        event = "Connection verified after \(Int(self.uptime - started)) s"
                        self.degradationStarted = nil
                    }
                } else {
                    if self.degradationStarted == nil { self.degradationStarted = self.uptime }
                    if self.lastGoodStatus != outcome.status {
                        event = "\(self.pathClass) · \(self.fullExit ? "exit" : "split") · \(outcome.status)"
                    }
                }
                self.lastGoodStatus = outcome.status
                self.setRecoveryStatus(outcome.status, event: event)
                switch outcome.action {
                case .none: self.scheduleRecovery(after: outcome.delay, refresh: false)
                case .refresh: self.performRecovery(reconnect: false)
                case .reconnect:
                    self.shared?.set(self.recoveryPolicy.reconnects, forKey: "recoveryReconnects")
                    self.performRecovery(reconnect: true)
                }
            }
        }
    }

    private func performRecovery(reconnect: Bool) {
        guard recoveryAllowed, pathAvailable, !recoveryInFlight, !policyChanging else { return }
        recoveryInFlight = true
        recoveryOperation += 1
        let token = generation
        let epoch = recoveryEpoch
        let operation = recoveryOperation
        reasserting = reconnect
        setRecoveryStatus(reconnect ? "Reconnecting VPN" : "Refreshing tunnel connections",
                          event: reconnect ? "Reconnecting engine after confirmed tunnel failure" : "Refreshing engine sockets")
        recoveryQueue.async {
            // A queued repair must not touch an engine that has paused, stopped
            // or moved to a different path/profile since the decision.
            let valid = DispatchQueue.main.sync {
                token == self.generation && operation == self.recoveryOperation && epoch == self.recoveryEpoch
                    && self.recoveryAllowed && self.pathAvailable && !self.policyChanging
            }
            let ok = valid && self.bridgeRecovery(reconnect ? "reconnect" : "rebind")["ok"] as? Bool == true
            DispatchQueue.main.async {
                guard operation == self.recoveryOperation else { return }
                self.recoveryInFlight = false
                self.reasserting = false
                guard token == self.generation, self.recoveryAllowed, self.pathAvailable else { return }
                self.lightProbe = false
                self.setRecoveryStatus("Verifying connection", event: valid && !ok ? "Engine repair incomplete" : nil)
                self.scheduleRecovery(after: 4, refresh: false)
                self.checkNetworkPolicy()
            }
        }
    }

    override func wake() {
        DispatchQueue.main.async {
            guard self.recoveryAllowed, self.pathAvailable else { return }
            self.setRecoveryStatus("Checking connection", event: "Device woke; verifying connection")
            self.scheduleRecovery(after: 3, refresh: false)
        }
    }

    private func replyData(ok: Bool, error: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["ok": ok, "error": error])
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // Serialize state and completion handlers on the main queue.
        DispatchQueue.main.async {
            self.beginStartup(completionHandler: completionHandler)
        }
    }

    private func beginStartup(completionHandler: @escaping (Error?) -> Void) {
        if shared?.bool(forKey: "connectionPaused") == true {
            completionHandler(h2tError("Automatic connection is paused."))
            return
        }
        guard startupCompletion == nil else {
            completionHandler(h2tError("Tunnel startup already in progress"))
            return
        }
        guard let protocolConfig = protocolConfiguration as? NETunnelProviderProtocol,
              let providerConfig = protocolConfig.providerConfiguration,
              let controlURL = providerConfig["controlURL"] as? String,
              let url = URL(string: controlURL),
              url.scheme == "https", url.host != nil else {
            completionHandler(h2tError("Missing valid HTTPS Headscale controlURL in providerConfiguration"))
            return
        }
        let hostname = (providerConfig["hostname"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "head-to-tail-ios"

        // Extension-private persistent identity. Do not reuse the Mac probe's .state.
        // A future App Group + Keychain integration will allow UI-driven reset/login.
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                             in: .userDomainMask)[0]
        let stateDir = base.appendingPathComponent("HeadToTailNode", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stateDir,
                                                    withIntermediateDirectories: true)
        } catch {
            completionHandler(error)
            return
        }

        localJITEnabled = shared?.bool(forKey: "localJITEnabled") ?? false
        allowLocalNetwork = shared?.bool(forKey: "allowLocalNetwork") ?? false
        useNetworkDNSInSplitTunnel = shared?.bool(forKey: "useNetworkDNSInSplitTunnel") ?? false
        shared?.set(false, forKey: "fullTunnel")
        shared?.set("", forKey: "activeExitNodeID")
        shared?.set(0, forKey: "packetRxBytes")
        shared?.set(0, forKey: "packetTxBytes")
        publish("starting")
        generation += 1
        let token = generation
        startupCompletion = completionHandler
        startupIP = nil
        profileInterface = nil
        unknownSSIDSince = nil
        profileNeedsReconcile = true
        for key in ["profileStatus", "profileRequestedName", "profileRequestedRevision", "profileAppliedName",
                    "profileAppliedReason", "profileAppliedRevision", "profileNetworkKey", "profileExitUnavailable"] {
            shared?.removeObject(forKey: key)
        }
        let initialMonitor = NWPathMonitor()
        initialMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.startupCompletion != nil else { return }
                self.observeProfilePath(path)
                if self.startupIP != nil { self.checkNetworkPolicy() }
            }
        }
        startupPathMonitor = initialMonitor
        initialMonitor.start(queue: DispatchQueue.global(qos: .utility))
        startupDeadline = Date().addingTimeInterval(90)
        let path = stateDir.path
        DispatchQueue.global(qos: .userInitiated).async {
            let result = controlURL.withCString { control in
                hostname.withCString { host in
                    path.withCString { state in
                        H2TStartAsync(UnsafeMutablePointer(mutating: control),
                                      UnsafeMutablePointer(mutating: host),
                                      UnsafeMutablePointer(mutating: state), nil)
                    }
                }
            }
            DispatchQueue.main.async {
                guard token == self.generation, self.startupCompletion != nil else { return }
                if result != 0 {
                    self.failStartup(h2tError("Go engine refused to start (code \(result))"))
                } else {
                    self.pollConnection(token: token)
                }
            }
        }
    }

    private func pollConnection(token: Int) {
        guard token == generation, startupCompletion != nil else { return }
        guard Date() < startupDeadline else {
            failStartup(h2tError("Timed out joining Headscale; registration may be required"))
            return
        }
        guard let ptr = H2TStatusJSON() else {
            failStartup(h2tError("Could not read Go engine status"))
            return
        }
        let rawStatus = String(cString: ptr)
        H2TFreeCString(ptr)
        guard let bytes = rawStatus.data(using: .utf8),
              let status = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let state = status["state"] as? String else {
            failStartup(h2tError("Invalid Go engine status JSON"))
            return
        }

        if state == "starting", let authURL = status["authURL"] as? String,
           !authURL.isEmpty {
            publish("awaiting-registration", registrationURL: authURL)
        }
        if state == "error" {
            failStartup(h2tError((status["error"] as? String) ?? "Headscale connection failed"))
            return
        }
        if state == "connected" {
            guard let ips = status["ips"] as? [String],
                  let ipv4 = ips.first(where: { $0.contains(".") }) else {
                failStartup(h2tError("Connected without an IPv4 tailnet address"))
                return
            }
            startupIP = ipv4
            checkNetworkPolicy()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pollConnection(token: token)
        }
    }

    private func failStartup(_ error: Error) {
        publish("error", error: error.localizedDescription)
        generation += 1
        stopPolicyMonitoring()
        packetPump?.stop()
        packetPump = nil
        let callback = startupCompletion
        startupCompletion = nil
        DispatchQueue.global(qos: .userInitiated).async {
            H2TStop()
            DispatchQueue.main.async { callback?(error) }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.generation += 1
            self.publish("stopped")
            self.stopPolicyMonitoring()
            self.packetPump?.stop()
            self.packetPump = nil
            let startup = self.startupCompletion
            self.startupCompletion = nil
            startup?(h2tError("Tunnel stopped during startup"))
            DispatchQueue.global(qos: .userInitiated).async {
                H2TStop()
                completionHandler()
            }
        }
    }
}

private func h2tError(_ message: String) -> NSError {
    NSError(domain: "dev.headtotail.tunnel", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
}

// Packet transport between iOS and the running Go userspace engine.
// has completed Headscale authentication and applied tunnel settings.
private final class H2TPacketFlowPump {
    private let flow: NEPacketTunnelFlow
    private let localJIT: H2TLocalJIT?
    private let readerQueue = DispatchQueue(label: "dev.headtotail.native-packet-reader", qos: .userInitiated)
    private let lock = NSLock()
    private var forwarding = false
    private let mtu = 1280
    private let shared = UserDefaults(suiteName: (Bundle.main.object(forInfoDictionaryKey: "H2TAppGroup") as? String ?? "group.dev.headtotail.ios"))
    private var lastInbound = -Double.infinity

    func hasRecentInbound(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now - lastInbound <= 10
    }

    private var rxBytes: Int64 = 0
    private var txBytes: Int64 = 0
    private var statsTimer: DispatchSourceTimer?

    init(flow: NEPacketTunnelFlow, localJIT: H2TLocalJIT?) {
        self.flow = flow
        self.localJIT = localJIT
    }

    // Record payload bytes crossing the iOS Packet Tunnel, rather than
    // relying on peer status fields which can remain zero for this custom TUN.
    private func recordTraffic(received: Int64 = 0, sent: Int64 = 0) {
        lock.lock()
        if received > 0 { lastInbound = ProcessInfo.processInfo.systemUptime }
        rxBytes += received
        txBytes += sent
        lock.unlock()
    }

    private func publishTraffic() {
        lock.lock()
        let received = rxBytes
        let sent = txBytes
        lock.unlock()
        shared?.set(received, forKey: "packetRxBytes")
        shared?.set(sent, forKey: "packetTxBytes")
    }

    private var isForwarding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forwarding
    }

    func start() {
        lock.lock()
        guard !forwarding else { lock.unlock(); return }
        forwarding = true
        lock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1))
        timer.setEventHandler { [weak self] in self?.publishTraffic() }
        statsTimer = timer
        timer.resume()
        receiveFromSystem()
        readerQueue.async { [weak self] in
            self?.sendToSystem()
        }
    }

    func stop() {
        lock.lock()
        forwarding = false
        lock.unlock()
        statsTimer?.cancel()
        statsTimer = nil
        publishTraffic()
    }

    // iOS -> WireGuard engine. Each readPackets call fires once; rearm it.
    private func receiveFromSystem() {
        guard isForwarding else { return }
        flow.readPackets { [weak self] packets, families in
            guard let self = self, self.isForwarding else { return }
            for (packet, family) in zip(packets, families) {
                guard packet.count <= self.mtu, let first = packet.first else { continue }
                let familyNumber = family.int32Value
                let version = first >> 4
                guard (familyNumber == AF_INET && version == 4) ||
                      (familyNumber == AF_INET6 && version == 6) else { continue }
                if let jit = self.localJIT, familyNumber == AF_INET,
                   H2TLocalJIT.isLocalPeer(packet, at: 16) {
                    if let reply = jit.reflectedPacket(packet), self.isForwarding {
                        self.flow.writePackets([reply], withProtocols: [family])
                    }
                    continue
                }
                packet.withUnsafeBytes { bytes in
                    guard let address = bytes.baseAddress else { return }
                    let result = H2TInjectPacket(
                        UnsafeMutableRawPointer(mutating: address), Int32(packet.count))
                    if result == 0 {
                        self.recordTraffic(sent: Int64(packet.count))
                    } else {
                        NSLog("Head to Tail: dropped outbound packet (result %d)", result)
                    }
                }
            }
            self.receiveFromSystem()
        }
    }

    // WireGuard engine -> iOS. Poll off the main thread; the Go call can block.
    private func sendToSystem() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: mtu, alignment: 8)
        defer { buffer.deallocate() }
        while isForwarding {
            let n = H2TReadPacket(buffer, Int32(mtu), 250)
            if n == 0 { continue } // normal polling timeout
            if n < 0 {
                if isForwarding { Thread.sleep(forTimeInterval: 0.05) }
                continue
            }
            let data = Data(bytes: buffer, count: Int(n))
            // The local developer-service address is reserved for on-device
            // traffic. Do not accept packets claiming it from a remote peer.
            if localJIT != nil, H2TLocalJIT.isLocalPeer(data, at: 12) { continue }
            guard let first = data.first else { continue }
            let family: Int32
            switch first >> 4 {
            case 4: family = AF_INET
            case 6: family = AF_INET6
            default: continue
            }
            if isForwarding {
                if flow.writePackets([data], withProtocols: [NSNumber(value: family)]) {
                    recordTraffic(received: Int64(n))
                } else {
                    NSLog("Head to Tail: iOS refused an inbound packet")
                }
            }
        }
    }
}
