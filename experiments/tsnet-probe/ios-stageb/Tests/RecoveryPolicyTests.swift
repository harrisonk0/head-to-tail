import Foundation

@main
struct RecoveryPolicyTests {
    static func main() {
        func health(numeric: Bool = true, named: String = "ok", ok: [String] = ["a"],
                    failed: [String] = [], exit: String = "unavailable", control: String = "unchecked",
                    confirmed: Bool = false, complete: Bool = true, light: Bool = false) -> H2THealthEvidence {
            let data: [String: Any] = ["internet": numeric, "named": named, "peerOK": ok, "peerFailed": failed,
                                        "exit": exit, "control": control, "confirmed": confirmed, "complete": complete]
            return H2THealthEvidence(["ok": true,"health":data], light: light)!
        }
        let empty = H2THealthEvidence(["ok":false], light: false)
        precondition(empty == nil)
        var policy = H2TRecoveryPolicy()
        func observe(_ evidence: H2THealthEvidence?, _ t: Double, exit: Bool = false,
                     inbound: Bool = false) -> H2TRecoveryPolicy.Outcome {
            policy.observe(evidence, exit: exit, recentInbound: inbound, hostOK: false, cellular: true,
                           lowPower: false, uptime: t, wall: 2000 + t)
        }
        precondition(observe(health(), 0).healthy)
        let single = health(ok: [], failed: ["a"], confirmed: true)
        let namedFailure = health(named:"dnsFailed", confirmed: true)
        let providerFailure = health(numeric:false, confirmed:true)
        for t in stride(from: 10.0, through: 90.0, by: 10) {
            precondition(observe(single, t).action == .none)
            precondition(observe(namedFailure, t).action == .none)
            precondition(observe(providerFailure, t).action == .none)
            precondition(observe(empty, t).action == .none)
        }
        let dnsWithHostOK = policy.observe(namedFailure, exit: false, recentInbound: false, hostOK: true,
            cellular: true, lowPower: false, uptime: 95, wall: 2095)
        precondition(!dnsWithHostOK.healthy && dnsWithHostOK.status.contains("DNS"))
        let alternateOnly = health(ok: ["b"], failed: ["a"], exit: "failed", confirmed: true)
        let exitUnverified = observe(alternateOnly,96,exit:true)
        precondition(!exitUnverified.healthy && !exitUnverified.exitUnavailable && exitUnverified.action == .none)
        let noData = health(numeric:false, named:"failed",ok:[],failed:["a","b"],confirmed:true)
        policy.changedContext()
        for t in stride(from: 100.0, through: 145.0, by: 5) {
            let result = observe(noData,t)
            precondition(result.action == .none, "no evidence that the mobile network works")
        }
        precondition(observe(health(),146).healthy, "signal recovery can succeed on identical path")
        let unreachableExit = health(numeric:false,named:"failed",ok:["b"],failed:["a"],exit:"failed",confirmed:true)
        for t in [150.0, 165, 180, 200] {
            let result = observe(unreachableExit,t,exit:true)
            precondition(result.exitUnavailable && result.action == .none)
        }
        let allStalled = health(numeric:false,named:"failed",ok:[],failed:["a","b"],exit:"failed",control:"ok",confirmed:true)
        precondition(observe(allStalled,210,exit:true).action == .none)
        precondition(observe(allStalled,225,exit:true).action == .refresh)
        precondition(observe(allStalled,235,exit:true,inbound:true).action == .none, "recent inbound suppresses restarts")
        policy.changedContext()
        precondition(observe(allStalled,255,exit:true).action == .none, "new route cannot inherit failures")
        precondition(observe(allStalled,280,exit:true).action == .refresh)
        precondition(observe(allStalled,310,exit:true).action == .reconnect)
        precondition(observe(allStalled,330,exit:true).action != .reconnect)
        policy = H2TRecoveryPolicy(reconnects: [1_900, 1_950, 1_985])
        _ = observe(health(),0)
        _ = observe(allStalled,1,exit:true)
        _ = observe(allStalled,15,exit:true)
        precondition(observe(allStalled,60,exit:true).action != .reconnect)
        print("PASS: cellular handovers, single-peer/provider failure, independent recovery budget, route epochs, and exit failure handling")
    }
}
