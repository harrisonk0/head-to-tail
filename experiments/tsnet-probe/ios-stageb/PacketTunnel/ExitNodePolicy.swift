// Pure policy selection shared by the tunnel and its executable tests.
enum H2TExitNodePolicy {
    // nil means an exit node is wanted but none is available; retain current routes.
    static func selectedID(mode: String, ssid: String?, allowedSSIDs: [String],
                           preferredID: String, currentID: String, availableIDs: [String]) -> String? {
        let enabled = mode == "on" || (mode == "automatic" && ssid.map { allowedSSIDs.contains($0) } == true)
        guard enabled else { return "" }
        if availableIDs.contains(preferredID) { return preferredID }
        if availableIDs.contains(currentID) { return currentID }
        return availableIDs.first
    }
}

import Foundation
import Darwin

enum H2TProfileMatch: String, CaseIterable, Codable { case wifi, otherWiFi, cellular, fallback }

struct H2TProfileRoute: Codable, Equatable {
    // nil = split, empty = any exit, nonempty = stable exit-node ID.
    var exitID: String? = nil
    var allowLAN = false
    var networkDNS = false
    var legacyFallback = false

    func selectedExit(current: String, available: [String], online: [String]) -> String? {
        guard let exitID else { return "" }
        if legacyFallback {
            return H2TExitNodePolicy.selectedID(mode: "on", ssid: nil, allowedSSIDs: [],
                preferredID: exitID, currentID: current, availableIDs: available)
        }
        if !exitID.isEmpty { return online.contains(exitID) ? exitID : nil }
        if online.contains(current) { return current }
        return online.first
    }
}

struct H2TNetworkProfile: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var name: String
    var match: H2TProfileMatch = .wifi
    var ssids: [String] = []
    var route = H2TProfileRoute()
}

struct H2TRouteOverride: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var route: H2TProfileRoute
    var networkKey: String?
    var profileName: String? = nil
}

enum H2TProfileNetwork: Equatable {
    case wifi(String?), cellular, other

    var key: String {
        switch self {
        case .wifi(let ssid): return ssid.map { "wifi:" + $0 } ?? "unknown-wifi"
        case .cellular: return "cellular"
        case .other: return "other"
        }
    }
}

struct H2TProfileSelection: Equatable {
    var name: String
    var reason: String
    var route: H2TProfileRoute
}

struct H2TProfileDocument: Codable, Equatable {
    var version = 1
    var revision = UUID()
    var profiles: [H2TNetworkProfile]
    var override: H2TRouteOverride?
    static let key = "networkProfiles.v1"
    static let expiredOverrideKey = "expiredProfileOverrideID"

    private struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    func validate() throws {
        guard version == 1 else { throw Invalid("Unsupported profiles version.") }
        guard profiles.filter({ $0.match == .fallback }).count == 1 else {
            throw Invalid("Keep exactly one default profile.")
        }
        guard Set(profiles.map(\.id)).count == profiles.count else { throw Invalid("Duplicate profile ID.") }
        for match in [H2TProfileMatch.otherWiFi, .cellular] {
            guard profiles.filter({ $0.match == match }).count <= 1 else {
                throw Invalid("Only one profile can match this network type.")
            }
        }
        var seen = Set<String>()
        for profile in profiles {
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Invalid("Give the profile a name.")
            }
            if profile.match == .wifi {
                guard !profile.ssids.isEmpty else { throw Invalid("Add at least one Wi-Fi name.") }
                for ssid in profile.ssids {
                    guard !ssid.isEmpty, ssid.utf8.count <= 32 else { throw Invalid("Wi-Fi names must contain 1–32 bytes.") }
                    guard seen.insert(ssid).inserted else { throw Invalid("Each Wi-Fi name can match only one profile.") }
                }
            }
        }
    }

    func selection(for network: H2TProfileNetwork) -> H2TProfileSelection {
        if let override, override.networkKey == nil || override.networkKey == network.key {
            return .init(name: override.profileName ?? (override.networkKey == nil ? "Manual route" : "Temporary route"),
                         reason: override.networkKey == nil ? "Until you resume automatic profiles" : "Until the network changes",
                         route: override.route)
        }
        let selected: H2TNetworkProfile?
        let reason: String
        switch network {
        case .wifi(let ssid):
            selected = profiles.first { $0.match == .wifi && ssid.map($0.ssids.contains) == true }
                ?? profiles.first { $0.match == .otherWiFi }
            reason = ssid ?? "Wi-Fi name unavailable"
        case .cellular:
            selected = profiles.first { $0.match == .cellular }
            reason = "Mobile data"
        case .other:
            selected = nil
            reason = "Other network"
        }
        // validate() is required before a document can be stored or returned by load.
        let profile = selected ?? profiles.first { $0.match == .fallback }!
        return .init(name: profile.name, reason: reason, route: profile.route)
    }

    private static func migrate(_ defaults: UserDefaults) -> Self {
        let lan = defaults.bool(forKey: "allowLocalNetwork")
        let dns = defaults.bool(forKey: "useNetworkDNSInSplitTunnel")
        let split = H2TProfileRoute(allowLAN: lan, networkDNS: dns)
        let exit = H2TProfileRoute(exitID: defaults.string(forKey: "preferredExitNodeID") ?? "",
                                   allowLAN: lan, networkDNS: dns, legacyFallback: true)
        var rules = [H2TNetworkProfile(id: "default", name: "Default", match: .fallback, route: split),
                     H2TNetworkProfile(id: "mobile", name: "Mobile data", match: .cellular, route: split)]
        // Preserve literal SSIDs; remove only impossible/duplicate legacy entries.
        var seen = Set<String>()
        let names = (defaults.stringArray(forKey: "exitPolicySSIDs") ?? [])
            .filter { !$0.isEmpty && $0.utf8.count <= 32 && seen.insert($0).inserted }
        if !names.isEmpty {
            rules.insert(.init(id: "wifi", name: "Selected Wi-Fi",
                               match: .wifi, ssids: names, route: exit), at: 0)
        }
        var doc = Self(profiles: rules)
        switch defaults.string(forKey: "exitPolicyMode") {
        case "on": doc.override = .init(route: exit, networkKey: nil)
        case "off": doc.override = .init(route: split, networkKey: nil)
        default: break
        }
        return doc
    }

    private static func decode(_ data: Data, from defaults: UserDefaults) throws -> Self {
        var doc = try JSONDecoder().decode(Self.self, from: data)
        try doc.validate()
        if let item = doc.override, defaults.string(forKey: expiredOverrideKey) == item.id { doc.override = nil }
        return doc
    }

    // Serialize initial migration and writes across the host and tunnel. All regular
    // refreshes read a single encoded snapshot without locking or rewriting it.
    private static func withWriter<T>(_ operation: () throws -> T) throws -> T {
        let fm = FileManager.default
        #if os(iOS)
        guard let base = fm.containerURL(forSecurityApplicationGroupIdentifier: (Bundle.main.object(forInfoDictionaryKey: "H2TAppGroup") as? String ?? "group.dev.headtotail.ios")) else {
            throw Invalid("The shared profiles container is unavailable.")
        }
        #else
        let base = fm.temporaryDirectory
        #endif
        let fd = open(base.appendingPathComponent(".h2t-profiles.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw Invalid("Cannot open the profiles store.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Invalid("Cannot lock the profiles store.") }
        return try operation()
    }

    static func load(from defaults: UserDefaults, initial: (() -> Self)? = nil) throws -> Self {
        if let data = defaults.data(forKey: key) { return try decode(data, from: defaults) }
        return try withWriter {
            defaults.synchronize()
            if let data = defaults.data(forKey: key) { return try decode(data, from: defaults) }
            let doc = initial?() ?? migrate(defaults)
            try doc.validate()
            defaults.set(try JSONEncoder().encode(doc), forKey: key)
            defaults.synchronize()
            return doc
        }
    }

    mutating func save(to defaults: UserDefaults) throws {
        try validate()
        try Self.withWriter {
            defaults.synchronize()
            if let data = defaults.data(forKey: Self.key) {
                guard try Self.decode(data, from: defaults).revision == revision else {
                    throw Invalid("Profiles changed. Reopen this profile and try again.")
                }
            }
            var updated = self
            updated.revision = UUID()
            if let item = updated.override, defaults.string(forKey: Self.expiredOverrideKey) == item.id { updated.override = nil }
            defaults.set(try JSONEncoder().encode(updated), forKey: Self.key)
            defaults.synchronize()
            self = updated
        }
    }
}
