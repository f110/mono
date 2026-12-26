import CryptoKit
import Foundation
import Security

/// Stores the refresh tokens. The key is the ID of the OAuth client because the token is only valid for it.
public protocol TokenStore: Sendable {
    func token(for clientID: String) throws -> String?
    /// Deletes the token when it is nil.
    func setToken(_ token: String?, for clientID: String) throws
}

public struct KeychainTokenStore: TokenStore {
    private static let service = "dev.f110.sift.googlephotos"

    public init() {}

    public func token(for clientID: String) throws -> String? {
        var query = query(clientID)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        try check(status)
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setToken(_ token: String?, for clientID: String) throws {
        let status = SecItemDelete(query(clientID) as CFDictionary)
        guard status == errSecItemNotFound || status == errSecSuccess else { return try check(status) }
        guard let token else { return }
        var attributes = query(clientID)
        attributes[kSecValueData] = Data(token.utf8)
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    private func query(_ clientID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: clientID]
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        throw GooglePhotosError("キーチェーンにアクセスできません: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")")
    }
}

/// Gets the access token of Google by OAuth 2.0 for the installed applications.
public actor Authorizer {
    /// Opens the page of the authorization and returns the URL of the scheme to which the page redirects.
    public typealias Authenticate = @Sendable (_ url: URL, _ callbackScheme: String) async throws -> URL

    private struct TokenResponse: Decodable {
        var access_token: String
        var expires_in: Double
        var refresh_token: String?
        var scope: String?
    }

    private static let scopes = [
        "https://www.googleapis.com/auth/photoslibrary.appendonly", "https://www.googleapis.com/auth/photoslibrary.readonly.appcreateddata",
    ]
    private static let clientIDSuffix = ".apps.googleusercontent.com"
    /// The token is refreshed before it expires because the upload takes time.
    private static let expirationMargin = 300.0

    private let clientID: String
    private let store: any TokenStore
    private let transport: any HTTPTransport
    private let authenticate: Authenticate
    private let now: @Sendable () -> Date
    private var current: (token: String, expiresAt: Date)?
    private var refreshing: Task<String?, any Error>?

    public init(
        clientID: String, store: any TokenStore, transport: any HTTPTransport, now: @escaping @Sendable () -> Date = { Date() },
        authenticate: @escaping Authenticate
    ) {
        self.clientID = clientID
        self.store = store
        self.transport = transport
        self.now = now
        self.authenticate = authenticate
    }

    /// Asks the user for the permission unless it is already given.
    public func authorize() async throws {
        guard clientID.hasSuffix(Self.clientIDSuffix) else { throw GooglePhotosError("OAuthのクライアントIDが不正です: \(clientID)") }
        guard try await validToken() == nil else { return }

        let scheme = clientID.split(separator: ".").reversed().joined(separator: ".")
        let redirectURI = "\(scheme):/oauth2redirect"
        let (verifier, state) = (Self.randomText(), Self.randomText())
        let url = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!.appending(queryItems: [
            URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "scope", value: Self.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state),
        ])
        let callback = try await authenticate(url, scheme)
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { name in items.first { $0.name == name }?.value }
        guard value("state") == state, let code = value("code") else {
            throw GooglePhotosError("Googleの認証に失敗しました: \(value("error") ?? "応答が不正です")")
        }
        let response = try await requestToken([
            "grant_type": "authorization_code", "code": code, "code_verifier": verifier, "redirect_uri": redirectURI,
        ])
        // The user can deny a part of the permissions.
        guard Set(Self.scopes).isSubset(of: (response.scope ?? "").split(separator: " ").map(String.init)), let refreshToken = response.refresh_token else {
            throw GooglePhotosError("Google Photosへのアクセスが許可されていません")
        }
        try store.setToken(refreshToken, for: clientID)
        update(response)
    }

    /// Returns the token without asking the user.
    public func accessToken() async throws -> String {
        guard let token = try await validToken() else { throw GooglePhotosError("Googleの認証の期限が切れました。もう一度アップロードしてください") }
        return token
    }

    /// Returns nil when the permission of the user is necessary.
    private func validToken() async throws -> String? {
        if let current, current.expiresAt > now() {
            return current.token
        }
        // The files are uploaded concurrently.
        if let refreshing {
            return try await refreshing.value
        }
        let task = Task { try await refresh() }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func refresh() async throws -> String? {
        guard let refreshToken = try store.token(for: clientID) else { return nil }
        do {
            let response = try await requestToken(["grant_type": "refresh_token", "refresh_token": refreshToken])
            update(response)
            return response.access_token
        } catch let error as GooglePhotosError where error.description == "invalid_grant" {
            // The token expired or was revoked by the user.
            current = nil
            try store.setToken(nil, for: clientID)
            return nil
        }
    }

    private func update(_ response: TokenResponse) {
        current = (response.access_token, now().addingTimeInterval(response.expires_in - Self.expirationMargin))
    }

    private func requestToken(_ parameters: [String: String]) async throws -> TokenResponse {
        struct Failure: Decodable {
            let error: String
        }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let body = parameters.merging(["client_id": clientID]) { $1 }.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: unreserved)!)" }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            let error = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            throw GooglePhotosError(error ?? "Googleの認証のエラー (\(response.statusCode))", status: response.statusCode)
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private static func randomText() -> String {
        base64URL(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
