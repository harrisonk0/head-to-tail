import Foundation
import Combine

@MainActor
final class H2TAdminStore: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var nodes: [H2TAdminNode] = []
    @Published private(set) var users: [H2TAdminUser] = []
    @Published private(set) var server = ""
    @Published var errorMessage = ""
    @Published var refreshError = ""
    @Published var notice = ""
    private var api: H2THeadscaleAdminAPI?
    private let vault = H2TAdminCredentialVault()
    private var refreshedAt = Date.distantPast
    private var generation = 0

    init() {
        do {
            if let saved = try vault.load() {
                api = try H2THeadscaleAdminAPI(server: saved.server, apiKey: saved.apiKey)
                server = saved.server
                enabled = true
            }
        } catch { errorMessage = error.localizedDescription }
    }

    // No visible admin state or stored key is changed until both API reads and
    // secure storage succeed. A rejected replacement preserves the old setup.
    func connect(server address: String, key: String) async -> Bool {
        guard !busy else { return false }
        busy = true
        errorMessage = ""
        defer { busy = false }
        let token = generation
        do {
            let candidate = try H2THeadscaleAdminAPI(server: address, apiKey: key)
            async let loadedNodes = candidate.nodes()
            async let loadedUsers = candidate.users()
            let (newNodes, newUsers) = try await (loadedNodes, loadedUsers)
            guard token == generation else { return false }
            try vault.save(H2TAdminCredentials(server: candidate.baseURL.absoluteString,
                apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines)))
            api = candidate
            server = candidate.baseURL.absoluteString
            nodes = newNodes.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            users = newUsers
            enabled = true
            refreshedAt = Date()
            refreshError = ""
            notice = "Administrator access connected."
            return true
        } catch {
            errorMessage = (enabled ? "Replacement not saved. Your existing administrator connection is unchanged. " : "") + error.localizedDescription
            return false
        }
    }

    func disconnect() {
        do {
            try vault.remove()
            generation += 1
            api = nil
            enabled = false
            nodes = []
            users = []
            errorMessage = ""
            refreshError = ""
            notice = ""
        } catch { errorMessage = error.localizedDescription }
    }

    func refresh(force: Bool = false) {
        guard enabled, !busy, force || Date().timeIntervalSince(refreshedAt) >= 15,
              let api else { return }
        busy = true
        refreshedAt = Date()
        let token = generation
        Task {
            defer { busy = false }
            do {
                async let loadedNodes = api.nodes()
                async let loadedUsers = api.users()
                let (newNodes, newUsers) = try await (loadedNodes, loadedUsers)
                guard token == generation else { return }
                nodes = newNodes.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                users = newUsers
                refreshError = ""
            } catch { if token == generation { refreshError = error.localizedDescription } }
        }
    }

    func node(for addresses: [String]) -> H2TAdminNode? {
        guard enabled else { return nil }
        let ips = Set(addresses)
        return nodes.first { !ips.isDisjoint(with: Set($0.ipAddresses ?? [])) }
    }

    func perform(_ success: String, operation: @escaping (H2THeadscaleAdminAPI) async throws -> Void) {
        guard enabled, !busy, let api else { return }
        busy = true
        errorMessage = ""
        notice = ""
        let token = generation
        Task {
            defer { busy = false }
            do {
                try await operation(api)
                guard token == generation else { return }
                // Keep the successful mutation distinct from a refresh failure:
                // do not invite users to repeat an approval or deletion.
                notice = success
                do {
                    async let loadedNodes = api.nodes()
                    async let loadedUsers = api.users()
                    let (newNodes, newUsers) = try await (loadedNodes, loadedUsers)
                    guard token == generation else { return }
                    nodes = newNodes.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    users = newUsers
                    refreshedAt = Date()
                } catch { errorMessage = "The action completed, but refreshing devices failed. " + error.localizedDescription }
            } catch { if token == generation { errorMessage = error.localizedDescription } }
        }
    }
}
