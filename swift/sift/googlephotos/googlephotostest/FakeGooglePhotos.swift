import CryptoKit
import Foundation
import SiftGooglePhotos
import os

public final class MemoryTokenStore: TokenStore {
    private let tokens = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    public init() {}

    public func token(for clientID: String) throws -> String? {
        tokens.withLock { $0[clientID] }
    }

    public func setToken(_ token: String?, for clientID: String) throws {
        tokens.withLock { $0[clientID] = token }
    }
}

/// The servers of the authorization and Google Photos in the memory.
public final class FakeGooglePhotos: HTTPTransport {
    public enum Authentication: Sendable {
        case allow
        case deny
        case wrongState
        case partialScope
    }

    public static let accessToken = "access"
    public static let refreshToken = "refresh"

    private struct Item {
        let name: String
        let albumID: String?
        let data: Data
    }

    private struct State {
        var authentication = Authentication.allow
        var failures: [Int] = []
        var rejectedNames: Set<String> = []
        var isSuspended = false
        var authenticationCount = 0
        var refreshCount = 0
        var requestCount = 0
        var challenge: String?
        var albums: [String] = []
        var uploads: [String: Data] = [:]
        var items: [Item] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var authentication: Authentication {
        get { state.withLock { $0.authentication } }
        set { state.withLock { $0.authentication = newValue } }
    }

    /// The status codes which are returned for the next requests.
    public var failures: [Int] {
        get { state.withLock { $0.failures } }
        set { state.withLock { $0.failures = newValue } }
    }

    public var rejectedNames: Set<String> {
        get { state.withLock { $0.rejectedNames } }
        set { state.withLock { $0.rejectedNames = newValue } }
    }

    /// The uploads don't finish while it is true.
    public var isSuspended: Bool {
        get { state.withLock { $0.isSuspended } }
        set { state.withLock { $0.isSuspended = newValue } }
    }

    public var authenticationCount: Int { state.withLock { $0.authenticationCount } }
    public var refreshCount: Int { state.withLock { $0.refreshCount } }
    public var requestCount: Int { state.withLock { $0.requestCount } }
    public var albumTitles: [String] { state.withLock { $0.albums } }

    public func addAlbum(title: String) {
        state.withLock { $0.albums.append(title) }
    }

    /// The names of the photos in the album. The photos which aren't in any album are returned when it is nil.
    public func names(in album: String?) -> [String] {
        state.withLock { state in state.items.filter { $0.albumID.map { state.albums[Int($0)!] } == album }.map(\.name) }
    }

    public func data(of name: String) -> Data? {
        state.withLock { $0.items.first { $0.name == name }?.data }
    }

    /// Behaves as the page of the authorization which redirects to the application.
    public func authenticate(_ url: URL, scheme: String) throws -> URL {
        let query = Self.parameters(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? "")
        guard query["redirect_uri"] == "\(scheme):/oauth2redirect", query["code_challenge_method"] == "S256", let state = query["state"] else {
            throw URLError(.badURL)
        }
        let authentication = self.state.withLock {
            $0.authenticationCount += 1
            $0.challenge = query["code_challenge"]
            return $0.authentication
        }
        switch authentication {
        case .allow, .partialScope: return URL(string: "\(scheme):/oauth2redirect?code=code&state=\(state)")!
        case .deny: return URL(string: "\(scheme):/oauth2redirect?error=access_denied&state=\(state)")!
        case .wrongState: return URL(string: "\(scheme):/oauth2redirect?code=code&state=wrong")!
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        while isSuspended, request.url!.lastPathComponent == "uploads" {
            try await Task.sleep(for: .milliseconds(5))
        }
        let (status, body) = try state.withLock { state -> (Int, Data) in
            if request.url!.host() == "oauth2.googleapis.com" {
                return try Self.token(request, &state)
            }
            state.requestCount += 1
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.accessToken)" else { return try Self.failure(401) }
            if !state.failures.isEmpty {
                return try Self.failure(state.failures.removeFirst())
            }
            return try Self.photos(request, &state)
        }
        return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private static func token(_ request: URLRequest, _ state: inout State) throws -> (Int, Data) {
        let parameters = parameters(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        var response: [String: Any] = ["access_token": accessToken, "expires_in": 3599, "token_type": "Bearer"]
        switch parameters["grant_type"] {
        case "authorization_code":
            let challenge = Data(SHA256.hash(data: Data((parameters["code_verifier"] ?? "").utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            guard parameters["code"] == "code", challenge == state.challenge else { return (400, try json(["error": "invalid_grant"])) }
            let scopes = ["appendonly", "readonly.appcreateddata"].map { "https://www.googleapis.com/auth/photoslibrary.\($0)" }
            response["scope"] = scopes.prefix(state.authentication == .partialScope ? 1 : 2).joined(separator: " ")
            response["refresh_token"] = refreshToken
        case "refresh_token" where parameters["refresh_token"] == refreshToken:
            state.refreshCount += 1
        default:
            return (400, try json(["error": "invalid_grant"]))
        }
        return (200, try json(response))
    }

    private static func photos(_ request: URLRequest, _ state: inout State) throws -> (Int, Data) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        switch (request.httpMethod, request.url!.lastPathComponent) {
        case ("GET", "albums"):
            let query = parameters(request.url!.query() ?? "")
            let start = Int(query["pageToken"] ?? "0")!
            let end = min(start + Int(query["pageSize"]!)!, state.albums.count)
            // The server omits the empty fields.
            guard start < end else { return (200, try json([:])) }
            var response: [String: Any] = ["albums": (start..<end).map { ["id": "\($0)", "title": state.albums[$0]] }]
            response["nextPageToken"] = end < state.albums.count ? "\(end)" : nil
            return (200, try json(response))
        case ("POST", "albums"):
            let title = (body?["album"] as? [String: Any])?["title"] as! String
            state.albums.append(title)
            return (200, try json(["id": "\(state.albums.count - 1)", "title": title]))
        case ("POST", "uploads"):
            let token = "token-\(state.uploads.count)"
            state.uploads[token] = request.httpBody
            return (200, Data(token.utf8))
        case ("POST", "mediaItems:batchCreate"):
            let items = (body?["newMediaItems"] as! [[String: Any]]).map { $0["simpleMediaItem"] as! [String: String] }
            let results = items.map { item -> [String: Any] in
                let (name, token) = (item["fileName"]!, item["uploadToken"]!)
                guard let data = state.uploads[token], !state.rejectedNames.contains(name) else {
                    return ["uploadToken": token, "status": ["code": 3, "message": "rejected"]]
                }
                state.items.append(Item(name: name, albumID: body?["albumId"] as? String, data: data))
                return ["uploadToken": token, "status": ["message": "Success"], "mediaItem": ["id": "item-\(state.items.count)"]]
            }
            return (state.rejectedNames.isEmpty ? 200 : 207, try json(["newMediaItemResults": results]))
        default:
            return try failure(404)
        }
    }

    private static func failure(_ status: Int) throws -> (Int, Data) {
        (status, try json(["error": ["code": status, "message": "failure \(status)"]]))
    }

    private static func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value)
    }

    private static func parameters(_ text: String) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = text
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }
}
