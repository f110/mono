import Foundation
import SiftGooglePhotosTest
import SiftLibrary
import SiftLibraryTest
import XCTest
import os

@testable import SiftGooglePhotos

final class GooglePhotosTest: XCTestCase {
    private static let clientID = "123-abc.apps.googleusercontent.com"

    private var fixture: LibraryFixture!
    private let server = FakeGooglePhotos()
    private let store = MemoryTokenStore()

    override func setUpWithError() throws {
        fixture = try LibraryFixture()
    }

    override func tearDown() {
        fixture.close()
        fixture = nil
    }

    private func client(sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) -> Client {
        Client(transport: server, accessToken: { FakeGooglePhotos.accessToken }, sleep: sleep)
    }

    private func authorizer(now: @escaping @Sendable () -> Date = { Date() }) -> Authorizer {
        let server = server
        return Authorizer(clientID: Self.clientID, store: store, transport: server, now: now) { try server.authenticate($0, scheme: $1) }
    }

    // MARK: Album

    func testAlbumRule() {
        // 2026-03-04 23:59:59
        let capturedAt = 1_772_668_799.0
        for (template, capturedAt, title) in [
            ("{YYYY}{MM}", capturedAt, "202603"), ("{YYYY}-{MM}-{DD} 旅行", capturedAt, "2026-03-04 旅行"), (" 旅行 ", capturedAt, "旅行"), ("旅行", nil, "旅行"),
            ("{YYYY}{MM}", nil, nil), ("", capturedAt, nil), (" ", capturedAt, nil), ("{YYY}", capturedAt, "{YYY}"),
        ] as [(String, Double?, String?)] {
            XCTAssertEqual(AlbumRule(template: template).title(capturedAt: capturedAt), title, template)
        }
    }

    // MARK: Authorization

    func testAuthorize() async throws {
        let authorizer = authorizer()
        try await authorizer.authorize()
        let token = try await authorizer.accessToken()
        XCTAssertEqual(token, FakeGooglePhotos.accessToken)
        XCTAssertEqual(try store.token(for: Self.clientID), FakeGooglePhotos.refreshToken)
        XCTAssertEqual(server.authenticationCount, 1)

        // The user isn't asked again by the next launch.
        let next = self.authorizer()
        try await next.authorize()
        XCTAssertEqual(server.authenticationCount, 1)
    }

    func testAuthorizeAgainAfterRevocation() async throws {
        try store.setToken("revoked", for: Self.clientID)
        let authorizer = authorizer()
        do {
            _ = try await authorizer.accessToken()
            XCTFail("the revoked token is accepted")
        } catch let error as GooglePhotosError {
            XCTAssertEqual(error.description, "Googleの認証の期限が切れました。もう一度アップロードしてください")
        }
        XCTAssertEqual(server.authenticationCount, 0)
        try await authorizer.authorize()
        XCTAssertEqual(server.authenticationCount, 1)
    }

    func testAccessTokenIsRefreshedBeforeExpiration() async throws {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let authorizer = authorizer { time.withLock { $0 } }
        try await authorizer.authorize()
        _ = try await authorizer.accessToken()
        XCTAssertEqual(server.refreshCount, 0)
        time.withLock { $0 += 3400 }
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<3 {
                group.addTask { try await authorizer.accessToken() }
            }
            for try await token in group {
                XCTAssertEqual(token, FakeGooglePhotos.accessToken)
            }
        }
        XCTAssertEqual(server.refreshCount, 1)
    }

    func testAuthorizationFailure() async throws {
        for (behavior, message) in [
            (.deny, "Googleの認証に失敗しました: access_denied"), (.wrongState, "Googleの認証に失敗しました: 応答が不正です"),
            (.partialScope, "Google Photosへのアクセスが許可されていません"),
        ] as [(FakeGooglePhotos.Authentication, String)] {
            server.authentication = behavior
            do {
                try await authorizer().authorize()
                XCTFail("\(behavior) is accepted")
            } catch let error as GooglePhotosError {
                XCTAssertEqual(error.description, message)
            }
            XCTAssertNil(try store.token(for: Self.clientID))
        }
    }

    // MARK: Client

    func testRetry() async throws {
        let delays = OSAllocatedUnfairLock<[Duration]>(initialState: [])
        let client = client { delay in delays.withLock { $0.append(delay) } }
        server.failures = [429, 429, 503]
        let album = try await client.createAlbum(title: "202603")
        XCTAssertEqual(album.title, "202603")
        XCTAssertEqual(delays.withLock { $0 }, [.seconds(30), .seconds(60), .seconds(4)])

        server.failures = [403]
        do {
            _ = try await client.createAlbum(title: "202604")
            XCTFail("the error is ignored")
        } catch let error as GooglePhotosError {
            XCTAssertEqual(error, GooglePhotosError("Google Photosのエラー (403): failure 403", status: 403))
        }
        XCTAssertEqual(delays.withLock { $0.count }, 3)
    }

    func testAlbumsOfAllPages() async throws {
        for index in 0..<120 {
            server.addAlbum(title: "\(index)")
        }
        let albums = try await client().albums()
        XCTAssertEqual(albums.map(\.title), (0..<120).map { "\($0)" })
    }

    // MARK: Upload

    /// Uploads all photos and returns the names of the files which failed.
    @discardableResult
    private func upload(_ template: String = "{YYYY}{MM}") async throws -> [String] {
        let plan = try UploadPlan(library: fixture.library, ids: fixture.photos().map(\.id))
        return try await Uploader(library: fixture.library, client: client()).upload(plan, rule: AlbumRule(template: template)) {}.map(\.name)
    }

    private func addDisk() async throws {
        try fixture.library.addFolder(fixture.disk)
        await fixture.library.waitUntilIdle()
    }

    func testPlan() async throws {
        try fixture.write("pair.NEF") { $0.dateTime = "2026:02:01 00:00:00" }
        // The time of the developed photo may be missing.
        try fixture.write("pair.JPG") { $0.dateTime = nil }
        try fixture.write("single.jpg") { ($0.dateTime, $0.color) = ("2026:01:31 23:59:59", [1, 0, 0]) }
        try fixture.write("raw.NEF") { $0.seed = 2 }
        try fixture.write("phone.HEIC") { $0.color = [0, 1, 0] }
        try fixture.write("uploaded.JPG") { $0.color = [0, 0, 1] }
        let usb = fixture.root.appendingPathComponent("usb")
        try FileManager.default.createDirectory(at: usb, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.disk.appendingPathComponent("single.jpg"), to: usb.appendingPathComponent("offline.JPG"))
        fixture.volumes.mount("usb", at: usb)
        try fixture.library.addFolder(usb)
        try await addDisk()
        fixture.volumes.unmount("usb")
        let photos = try fixture.photos()
        let uploaded = try UploadPlan(library: fixture.library, ids: photos.filter { $0.name == "uploaded.JPG" }.map(\.id))
        _ = try await Uploader(library: fixture.library, client: client()).upload(uploaded, rule: AlbumRule(template: "")) {}

        let plan = try UploadPlan(library: fixture.library, ids: photos.map(\.id))
        XCTAssertEqual(plan.files.map(\.url.lastPathComponent), ["single.jpg", "pair.JPG"])
        XCTAssertEqual([plan.uploadedCount, plan.offlineCount, plan.unsupportedCount], [1, 1, 2])
        XCTAssertEqual(plan.albums(AlbumRule()).map(\.title), ["202601", "202602"])
    }

    func testUpload() async throws {
        // It is larger than the batch.
        for index in 0..<12 {
            try fixture.write(String(format: "%02d.JPG", index)) {
                ($0.width, $0.height, $0.color) = (60, 40, [Double(index) / 12, 0, 0])
                $0.dateTime = String(format: "2026:01:01 00:00:%02d", index)
            }
        }
        try fixture.write("other.JPG") { ($0.dateTime, $0.color) = ("2026:02:01 00:00:00", [0, 1, 0]) }
        try fixture.write("unknown.JPG") { ($0.dateTime, $0.color) = (nil, [0, 0, 1]) }
        try await addDisk()
        server.addAlbum(title: "202601")

        let failures = try await upload()
        XCTAssertEqual(failures, [])
        XCTAssertEqual(server.albumTitles, ["202601", "202602"], "the existing album is used")
        XCTAssertEqual(server.names(in: "202601"), (0..<12).map { String(format: "%02d.JPG", $0) })
        XCTAssertEqual(server.names(in: "202602"), ["other.JPG"])
        XCTAssertEqual(server.names(in: nil), ["unknown.JPG"])
        XCTAssertEqual(server.data(of: "other.JPG"), try Data(contentsOf: fixture.disk.appendingPathComponent("other.JPG")))
        XCTAssertEqual(try fixture.photos().filter { !$0.isUploaded }.map(\.name), [])

        let requestCount = server.requestCount
        try await upload()
        XCTAssertEqual(server.requestCount, requestCount, "the uploaded photos are not uploaded again")
    }

    func testUploadWithoutAlbum() async throws {
        try fixture.write("a.JPG")
        try await addDisk()
        try await upload("")
        XCTAssertEqual(server.albumTitles, [])
        XCTAssertEqual(server.names(in: nil), ["a.JPG"])
    }

    func testFailureOfFileDoesNotStopOthers() async throws {
        for (index, name) in ["deleted.JPG", "rejected.JPG", "valid.JPG"].enumerated() {
            try fixture.write(name) { $0.color = [Double(index) / 3, 0, 0] }
        }
        try await addDisk()
        server.rejectedNames = ["rejected.JPG"]
        let plan = try UploadPlan(library: fixture.library, ids: fixture.photos().map(\.id))
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("deleted.JPG"))
        let failures = try await Uploader(library: fixture.library, client: client()).upload(plan, rule: AlbumRule()) {}
        XCTAssertEqual(failures.map(\.name), ["deleted.JPG", "rejected.JPG"])
        XCTAssertEqual(server.names(in: "202603"), ["valid.JPG"])
        XCTAssertEqual(try fixture.photos().filter(\.isUploaded).map(\.name), ["valid.JPG"])
    }
}
