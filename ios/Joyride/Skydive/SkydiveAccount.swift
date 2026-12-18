import CryptoKit
import Foundation
import Security

struct LoginFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A standalone keychain: this client never shares a key, service or access
/// group with Joyride Hands or any other app on the phone.
enum Keychain {
    static let service = "com.ronnyli.joyride"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    /// True when the item is gone afterwards, including when it was never there.
    static func remove(_ account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

private extension Data {
    var urlEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// The grant this client asks for, and the one-time values that bind a callback
/// to it. Same public OAuth client and registered loopback redirect as the
/// reference implementation, so the browser page is the familiar one.
struct LoginAttempt {
    static let client = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = "https://auth.openai.com"
    static let port: UInt16 = 1455
    static let redirect = "http://127.0.0.1:1455/auth/callback"
    static let scope = "openid profile email offline_access"

    let state = LoginAttempt.random()
    let verifier = LoginAttempt.random()

    private static func random() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).urlEncoded
    }

    var challenge: String { Data(SHA256.hash(data: Data(verifier.utf8))).urlEncoded }

    var browserURL: URL {
        let fields = [
            "response_type": "code",
            "client_id": Self.client,
            "redirect_uri": Self.redirect,
            "scope": Self.scope,
            "state": state,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "id_token_add_organizations": "true",
            "codex_cli_simplified_flow": "true",
        ]
        var url = URLComponents(string: Self.issuer + "/oauth/authorize")!
        url.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }

    /// Only this attempt's state, on this listener's exact host and path, can
    /// finish the sign-in. Anything else is ignored without a reply.
    func callback(_ request: String) throws -> String? {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1",
              hosts.count == 1,
              hosts.first?.dropFirst(5).trimmingCharacters(in: .whitespaces) == "127.0.0.1:\(Self.port)",
              parts[1].hasPrefix("/auth/callback?"),
              let url = URLComponents(string: String(parts[1])), url.fragment == nil,
              let items = url.queryItems else { return nil }

        let values = Dictionary(grouping: items, by: \.name)
        guard values.values.allSatisfy({ $0.count == 1 }),
              values["state"]?.first?.value == state else { return nil }

        if let code = values["error"]?.first?.value {
            throw LoginFailure("Sign-in was declined in the browser (\(code)). Nothing was saved.")
        }
        guard let value = values["code"]?.first?.value, !value.isEmpty else {
            throw LoginFailure("The sign-in callback carried no code.")
        }
        return value
    }

    func exchange(_ code: String) async throws -> LoginGrant {
        try await request(tokenRequest(["grant_type": "authorization_code", "code": code,
                                        "client_id": Self.client, "code_verifier": verifier,
                                        "redirect_uri": Self.redirect]))
    }

    func renew(_ refresh: String) async throws -> LoginGrant {
        try await request(tokenRequest(["grant_type": "refresh_token", "refresh_token": refresh,
                                        "client_id": Self.client]))
    }

    private func tokenRequest(_ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.issuer + "/oauth/token")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        request.httpBody = Data(fields.sorted { $0.key < $1.key }
            .map { $0.key + "=" + $0.value.addingPercentEncoding(withAllowedCharacters: safe)! }
            .joined(separator: "&").utf8)
        return request
    }

    private func request(_ request: URLRequest) async throws -> LoginGrant {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LoginFailure("The token exchange returned no response.")
        }
        guard http.statusCode == 200 else {
            throw LoginFailure("OpenAI refused the token exchange (HTTP \(http.statusCode)).")
        }
        return try LoginGrant(data)
    }
}

struct LoginGrant: Codable {
    let access: String
    var refresh: String?
    let expires: Date

    init(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoginFailure("The token response was not JSON.")
        }
        guard (object["token_type"] as? String)?.lowercased() == "bearer",
              let access = object["access_token"] as? String, !access.isEmpty else {
            throw LoginFailure("The token response carried no access token.")
        }
        guard let lifetime = object["expires_in"] as? TimeInterval, lifetime > 0 else {
            throw LoginFailure("The token response carried no lifetime.")
        }
        self.access = access
        refresh = (object["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        expires = Date().addingTimeInterval(lifetime)
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The part of the keychain this account needs.
protocol LoginStorage {
    func get(_ account: String) -> String?
    @discardableResult func set(_ value: String, account: String) -> Bool
    /// True when the item is gone afterwards.
    func remove(_ account: String) -> Bool
}

/// The keychain this app owns, behind the storage protocol.
struct SystemLoginStorage: LoginStorage {
    func get(_ account: String) -> String? { Keychain.get(account) }
    @discardableResult func set(_ value: String, account: String) -> Bool {
        Keychain.set(value, account: account)
    }
    func remove(_ account: String) -> Bool { Keychain.remove(account) }
}

/// The saved ChatGPT sign-in. One account string per device, renewed in place.
@MainActor
final class SkydiveAccount: ObservableObject {
    private let key = "skydive.login.v1"
    private let storage: LoginStorage
    private let renew: (String) async throws -> LoginGrant
    private var pending: Task<String, Error>?
    private var revision = UUID()

    @Published private(set) var connected: Bool

    init(storage: LoginStorage = SystemLoginStorage(),
         renew: @escaping (String) async throws -> LoginGrant = { try await LoginAttempt().renew($0) }) {
        self.storage = storage
        self.renew = renew
        connected = storage.get(key) != nil
    }

    func save(_ grant: LoginGrant) throws {
        guard let data = try? JSONEncoder().encode(grant),
              let text = String(data: data, encoding: .utf8),
              storage.set(text, account: key) else {
            throw LoginFailure("Could not save the sign-in on this iPhone.")
        }
        revision = UUID()
        pending?.cancel()
        pending = nil
        connected = true
    }

    /// Ends the saved sign-in. A refresh in flight is abandoned first, so it cannot
    /// store a grant after this returns. The removal is verified rather than
    /// assumed, and a refusal is reported instead of pretending to be signed out.
    func signOut() throws {
        // The new revision makes any completing refresh fail its identity check.
        revision = UUID()
        pending?.cancel()
        pending = nil
        let removed = storage.remove(key)
        connected = storage.get(key) != nil
        guard removed, !connected else {
            throw LoginFailure("Could not remove the saved sign-in on this iPhone. Try again.")
        }
    }

    /// A token good for at least the rest of the call, renewed if it is close.
    func access() async throws -> String {
        if let pending { return try await pending.value }
        guard let raw = storage.get(key),
              let grant = try? JSONDecoder().decode(LoginGrant.self, from: Data(raw.utf8)) else {
            throw LoginFailure("Sign in with ChatGPT to start.")
        }
        if grant.expires.timeIntervalSinceNow > 660 { return grant.access }
        guard let refresh = grant.refresh else {
            if grant.expires.timeIntervalSinceNow > 0 { return grant.access }
            throw LoginFailure("Sign in with ChatGPT again.")
        }
        let id = revision
        let work = Task { @MainActor in
            defer { if revision == id { pending = nil } }
            var updated = try await renew(refresh)
            guard id == revision else { throw CancellationError() }
            if updated.refresh == nil { updated.refresh = refresh }
            try save(updated)
            return updated.access
        }
        pending = work
        return try await work.value
    }
}
