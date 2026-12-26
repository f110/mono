import Foundation

public struct GooglePhotosError: Error, Equatable, CustomStringConvertible, LocalizedError {
    public let description: String
    /// The status code of HTTP. It is nil when the error isn't the response of the server.
    public var status: Int?

    public var errorDescription: String? { description }

    public init(_ description: String, status: Int? = nil) {
        self.description = description
        self.status = status
    }
}

/// Sends the request of HTTP. It is replaced by the tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        return (data, response as! HTTPURLResponse)
    }
}

public struct Album: Decodable, Equatable, Sendable {
    public let id: String
    public let title: String?
}

/// The client of Google Photos Library API. It can only access the albums and the photos which were created by this application.
public struct Client: Sendable {
    private static let baseURL = URL(string: "https://photoslibrary.googleapis.com/v1/")!
    private static let maximumRetries = 4

    private let transport: any HTTPTransport
    private let accessToken: @Sendable () async throws -> String
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        transport: any HTTPTransport, accessToken: @escaping @Sendable () async throws -> String,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.accessToken = accessToken
        self.sleep = sleep
    }

    /// Returns all albums which were created by this application.
    public func albums() async throws -> [Album] {
        struct Response: Decodable {
            var albums: [Album]?
            var nextPageToken: String?
        }
        var albums: [Album] = []
        var pageToken: String?
        repeat {
            var query = [URLQueryItem(name: "pageSize", value: "50")]
            if let pageToken {
                query.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let response: Response = try await call(URLRequest(url: Self.baseURL.appending(path: "albums").appending(queryItems: query)))
            albums += response.albums ?? []
            pageToken = response.nextPageToken
        } while pageToken?.isEmpty == false
        return albums
    }

    public func createAlbum(title: String) async throws -> Album {
        struct Request: Encodable {
            struct Album: Encodable {
                let title: String
            }
            let album: Album
        }
        return try await call(try request("albums", Request(album: .init(title: title))))
    }

    /// Uploads the bytes of JPEG and returns the token to create the item.
    public func upload(_ data: Data) async throws -> String {
        var request = URLRequest(url: Self.baseURL.appending(path: "uploads"))
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("image/jpeg", forHTTPHeaderField: "X-Goog-Upload-Content-Type")
        request.setValue("raw", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        request.httpBody = data
        return String(decoding: try await send(request), as: UTF8.self)
    }

    /// Creates the items from the uploaded bytes and returns the IDs of them in the same order.
    /// The calls must not be concurrent because the server fails in that case.
    public func createItems(_ uploads: [(token: String, fileName: String)], albumID: String?) async throws -> [Result<String, GooglePhotosError>] {
        struct Request: Encodable {
            struct Item: Encodable {
                struct SimpleItem: Encodable {
                    let fileName: String
                    let uploadToken: String
                }
                let simpleMediaItem: SimpleItem
            }
            let albumId: String?
            let newMediaItems: [Item]
        }
        struct Response: Decodable {
            struct Result: Decodable {
                struct Status: Decodable {
                    var message: String?
                }
                struct Item: Decodable {
                    let id: String
                }
                var status: Status?
                var mediaItem: Item?
            }
            var newMediaItemResults: [Result]?
        }
        let items = uploads.map { Request.Item(simpleMediaItem: .init(fileName: $0.fileName, uploadToken: $0.token)) }
        let response: Response = try await call(try request("mediaItems:batchCreate", Request(albumId: albumID, newMediaItems: items)))
        let results = response.newMediaItemResults ?? []
        guard results.count == uploads.count else { throw GooglePhotosError("Google Photosの応答が不正です") }
        return results.map { result in
            result.mediaItem.map { .success($0.id) } ?? .failure(GooglePhotosError(result.status?.message ?? "登録できませんでした"))
        }
    }

    private func request(_ path: String, _ body: some Encodable) throws -> URLRequest {
        var request = URLRequest(url: Self.baseURL.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func call<T: Decodable>(_ request: URLRequest) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await send(request))
    }

    /// Sends the request again when the server is busy. It is safe to repeat the uploads because the same bytes are the same item.
    private func send(_ request: URLRequest) async throws -> Data {
        struct Response: Decodable {
            struct Failure: Decodable {
                let message: String
            }
            let error: Failure
        }
        var request = request
        for retry in 0... {
            request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
            let (data, response) = try await transport.send(request)
            switch response.statusCode {
            case 200..<300:
                return data
            // The quota is counted per minute. The document requires to wait for 30 seconds at least.
            case 429 where retry < Self.maximumRetries:
                try await sleep(.seconds(30 << retry))
            case 500... where retry < Self.maximumRetries:
                try await sleep(.seconds(1 << retry))
            default:
                let message = (try? JSONDecoder().decode(Response.self, from: data))?.error.message
                throw GooglePhotosError("Google Photosのエラー (\(response.statusCode)): \(message ?? "不明なエラー")", status: response.statusCode)
            }
        }
        fatalError("unreachable")
    }
}
