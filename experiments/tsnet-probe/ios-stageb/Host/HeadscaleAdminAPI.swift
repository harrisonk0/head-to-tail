import Foundation

struct H2TAdminUser: Decodable, Identifiable {
    let id: String
    let name: String?
    let displayName: String?
    var title: String { displayName.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? id }
}

struct H2TAdminNode: Decodable, Identifiable {
    let id: String
    let name: String?
    let givenName: String?
    let ipAddresses: [String]?
    let user: H2TAdminUser?
    let online: Bool?
    let lastSeen: String?
    let expiry: String?
    let createdAt: String?
    let approvedRoutes: [String]?
    let availableRoutes: [String]?
    let tags: [String]?
    var title: String { givenName.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? id }
}

private struct H2TAdminNodes: Decodable { let nodes: [H2TAdminNode]? }
private struct H2TAdminUsers: Decodable { let users: [H2TAdminUser]? }
private struct H2TAdminNodeResponse: Decodable { let node: H2TAdminNode? }
private struct H2TAdminMessage: Decodable { let message: String? }

struct H2TAdminAPIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Admin credentials must never follow a redirect, even to another HTTPS URL.
private final class H2TAdminNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class H2THeadscaleAdminAPI {
    let baseURL: URL
    private let apiKey: String
    private let session: URLSession

    static func validatedURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw H2TAdminAPIError(message: "Enter the HTTPS management address without a username, password, query, or fragment.")
        }
        return url
    }

    static func registrationID(_ raw: String, allowedServers: [String]) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.contains("://") {
            let allowed = allowedServers.compactMap { URL(string: $0)?.host?.lowercased() }
            guard let url = URL(string: value), url.scheme == "https", let host = url.host,
                  allowed.contains(host.lowercased()), url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil,
                  url.pathComponents.count == 3, url.pathComponents[1] == "register" else {
                throw H2TAdminAPIError(message: "Use a registration link from your configured Headscale server.")
            }
            return url.lastPathComponent
        }
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }), !value.contains("/") else {
            throw H2TAdminAPIError(message: "Paste the device's registration link or request identifier.")
        }
        return value
    }

    init(server: String, apiKey: String, session: URLSession? = nil) throws {
        baseURL = try Self.validatedURL(server)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains("\n"), !key.contains("\r") else {
            throw H2TAdminAPIError(message: "Enter a valid administrator API key.")
        }
        self.apiKey = key
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: configuration, delegate: H2TAdminNoRedirect(), delegateQueue: nil)
        }
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ method: String, _ path: [String], body: [String: Any]? = nil) async throws -> Data {
        var url = baseURL
        for component in ["api", "v1"] + path { url.appendPathComponent(component) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw H2TAdminAPIError(message: "Invalid server response.") }
        guard (200..<300).contains(response.statusCode) else {
            let message: String
            switch response.statusCode {
            case 401: message = "The administrator API key was rejected or has expired."
            case 403: message = "This API key is not allowed to perform that action."
            case 404: message = "The management endpoint or device was not found. Check the management address."
            case 300..<400: message = "The server redirected this request. Use its final HTTPS management address."
            default:
                let detail = (try? JSONDecoder().decode(H2TAdminMessage.self, from: data).message) ?? "The management request failed."
                message = "HTTP \(response.statusCode): " + String(detail.replacingOccurrences(of: apiKey, with: "[redacted]").prefix(300))
            }
            throw H2TAdminAPIError(message: message)
        }
        return data
    }

    func nodes() async throws -> [H2TAdminNode] {
        let data = try await request("GET", ["node"])
        return try JSONDecoder().decode(H2TAdminNodes.self, from: data).nodes ?? []
    }
    func users() async throws -> [H2TAdminUser] {
        let data = try await request("GET", ["user"])
        return try JSONDecoder().decode(H2TAdminUsers.self, from: data).users ?? []
    }
    private func nodeID(_ id: String) throws -> String {
        guard UInt64(id) != nil else { throw H2TAdminAPIError(message: "Invalid device identifier.") }
        return id
    }
    func rename(_ id: String, to name: String) async throws {
        guard name.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", options: .regularExpression) != nil else {
            throw H2TAdminAPIError(message: "Use a hostname of 1–63 letters, numbers, or hyphens, without a leading or trailing hyphen.")
        }
        _ = try await request("POST", ["node", try nodeID(id), "rename", name])
    }
    func setTags(_ id: String, tags: [String]) async throws {
        guard !tags.isEmpty, tags.allSatisfy({ $0.range(of: "^tag:[a-zA-Z][a-zA-Z0-9-]*$", options: .regularExpression) != nil }) else {
            throw H2TAdminAPIError(message: "Enter at least one permitted tag in the form tag:name. This server cannot remove all tags from a tagged device.")
        }
        _ = try await request("POST", ["node", try nodeID(id), "tags"], body: ["tags": tags])
    }
    func approveRoutes(_ id: String, routes: [String]) async throws {
        _ = try await request("POST", ["node", try nodeID(id), "approve_routes"], body: ["routes": routes])
    }
    func expire(_ id: String) async throws {
        _ = try await request("POST", ["node", try nodeID(id), "expire"])
    }
    func delete(_ id: String) async throws {
        _ = try await request("DELETE", ["node", try nodeID(id)])
    }
    func approveRegistration(authID: String, user: String) async throws {
        guard !authID.isEmpty, !user.isEmpty else { throw H2TAdminAPIError(message: "Select a user and enter a registration request.") }
        _ = try await request("POST", ["auth", "register"], body: ["authId": authID, "user": user])
    }
}
