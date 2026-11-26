import Foundation

struct H2THealthEvidence {
    let internet: Bool
    let named: String
    let peerOK: [String]
    let peerFailed: [String]
    let exit: String
    let control: String
    let confirmed: Bool
    let complete: Bool
    let light: Bool

    init?(_ reply: [String: Any], light: Bool) {
        guard reply["ok"] as? Bool == true, let data = reply["health"] as? [String: Any],
              let internet = data["internet"] as? Bool, let named = data["named"] as? String,
              let exit = data["exit"] as? String, let control = data["control"] as? String,
              let confirmed = data["confirmed"] as? Bool, let complete = data["complete"] as? Bool else { return nil }
        self.internet = internet
        self.named = named
        peerOK = data["peerOK"] as? [String] ?? []
        peerFailed = data["peerFailed"] as? [String] ?? []
        self.exit = exit
        self.control = control
        self.confirmed = confirmed
        self.complete = complete
        self.light = light
    }

    var summary: String {
        let peer = !peerOK.isEmpty ? "reachable" : (peerFailed.isEmpty ? "unchecked" : "no reply")
        let hostname = ["ok": "reachable", "failed": "HTTPS failed", "dnsFailed": "lookup failed"][named] ?? "unchecked"
        return "IPv4: \(internet ? "reachable" : "no reply") · Hostname: \(hostname) · Peer: \(peer) · Exit: \(exit) · Control: \(control)"
    }
}

// Use uptime for elapsed decisions. Persist wall times only for the budget
// shared across extension lifetimes. Never infer signal strength from NWPath.
struct H2TRecoveryPolicy {
    enum Action { case none, refresh, reconnect }
    struct Outcome {
        let status: String
        let action: Action
        let delay: TimeInterval
        let lightNext: Bool
        let healthy: Bool
        let exitUnavailable: Bool
    }

    private(set) var failures = 0
    private var corroboratedSince: TimeInterval?
    private var refreshedAt: TimeInterval?
    private var lastRefresh = -Double.infinity
    private var lastRestart = -Double.infinity
    private var knownPeers: Set<String> = []
    private(set) var reconnects: [TimeInterval]

    init(reconnects: [TimeInterval] = []) { self.reconnects = reconnects }

    mutating func changedContext() {
        failures = 0
        corroboratedSince = nil
        refreshedAt = nil
    }

    mutating func manualRefresh(now: TimeInterval) -> Bool {
        guard now - lastRefresh >= 10 else { return false }
        lastRefresh = now
        return true
    }

    mutating func observe(_ health: H2THealthEvidence?, exit: Bool, recentInbound: Bool, hostOK: Bool, hostFailed: Bool = false,
                          cellular: Bool, lowPower: Bool, uptime: TimeInterval, wall: TimeInterval) -> Outcome {
        guard let health else {
            failures = min(failures + 1, 100)
            corroboratedSince = nil
            refreshedAt = nil
            let delay: TimeInterval = failures < 3 ? 8 : (lowPower ? 60 : 30)
            return Outcome(status: "Waiting for VPN status", action: .none, delay: delay, lightNext: false, healthy: false, exitUnavailable: false)
        }
        let publicOK = health.internet || health.named == "ok" || hostOK
        let peerOK = !health.peerOK.isEmpty
        let previouslyAnswered = !knownPeers.isDisjoint(with: health.peerFailed)
        knownPeers.formUnion(health.peerOK)
        let isolatedExit = exit && !publicOK && health.complete && health.exit != "ok" && (peerOK || health.control == "ok")
        let peerDisagreement = !peerOK && !health.peerFailed.isEmpty
        let clean = health.complete && health.named == "ok" && peerOK
            && (!exit || health.exit == "ok") && !hostFailed
        if clean {
            changedContext()
            return Outcome(status: "Connection healthy", action: .none, delay: lowPower ? 180 : 65, lightNext: false, healthy: true, exitUnavailable: false)
        }

        let status: String
        if health.light && publicOK { status = "Internet reachable · checking tunnel" }
        else if !health.complete && !health.light { status = "Checking VPN route" }
        else if health.named == "dnsFailed" && publicOK { status = "Internet reachable · DNS lookup failed" }
        else if health.named == "failed" && publicOK { status = "Internet reachable · hostname check failed" }
        else if hostFailed && publicOK { status = "Engine reachable · iPhone internet check failed" }
        else if publicOK && exit && health.exit != "ok" { status = "Internet reachable · exit ping unverified" }
        else if publicOK && peerDisagreement { status = "Internet reachable · peer unverified" }
        else if publicOK && !peerOK { status = "Internet reachable · tailnet unverified" }
        else if publicOK { status = "Internet reachable · verifying" }
        else if isolatedExit { status = "Exit node unavailable" }
        else if peerOK { status = "Tailnet reachable · internet check failed" }
        else { status = cellular ? "Checking mobile data" : "Checking network connectivity" }

        failures = min(failures + 1, 100)
        // A healthy alternate peer with an unreachable exit points to the exit.
        // Do not reset the whole tunnel just because the exit is offline.
        let remoteStall = exit
            ? isolatedExit && !peerOK && health.exit == "failed" && previouslyAnswered
            : publicOK && !peerOK && health.peerFailed.count >= 2 && previouslyAnswered
        let confirmedStall = remoteStall && !recentInbound && health.confirmed && health.complete
        var action: Action = .none
        if confirmedStall {
            let since = corroboratedSince ?? uptime
            corroboratedSince = since
            reconnects = reconnects.filter { wall - $0 < 900 }
            if let refreshedAt, uptime - refreshedAt >= 25, uptime - since >= 45,
               uptime - lastRestart >= 120, reconnects.count < 3,
               wall - (reconnects.last ?? -Double.infinity) >= 120 {
                action = .reconnect
                reconnects.append(wall)
                lastRestart = uptime
                self.refreshedAt = nil
                corroboratedSince = nil
            } else if refreshedAt == nil && uptime - since >= 12 && uptime - lastRefresh >= 45 {
                action = .refresh
                lastRefresh = uptime
                refreshedAt = uptime
            }
        } else if !health.light {
            corroboratedSince = nil
            refreshedAt = nil
        }
        let delay: TimeInterval
        if health.light && publicOK { delay = 1 }
        else if action != .none { delay = 5 }
        else if failures == 1 { delay = 5 }
        else if failures == 2 { delay = 10 }
        else if failures == 3 { delay = 20 }
        else if failures >= 10 { delay = lowPower ? 90 : 60 }
        else { delay = 30 }
        // Only the ambiguous no-traffic case gets a lightweight intervening
        // round. Peer-specific evidence needs full verification.
        let light = !health.light && health.confirmed && !confirmedStall && !peerOK && !publicOK && !isolatedExit
        return Outcome(status: status, action: action, delay: delay, lightNext: light, healthy: false, exitUnavailable: isolatedExit)
    }
}
