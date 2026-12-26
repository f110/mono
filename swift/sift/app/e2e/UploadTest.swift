import AppKit
import SiftApp
import XCTest

/// Uploads the photos to the fake server of Google Photos.
@MainActor
final class UploadTest: ScenarioTestCase {
    private static let clientID = "123-abc.apps.googleusercontent.com"

    private func openDialog() throws {
        try driver.menu("編集", "すべてを選択")
        try driver.wait("all photos are not selected") { driver.model.selectedPhotos.count == 4 }
        try driver.menu("写真", "Google Photosにアップロード…")
        _ = try driver.find("upload-count")
    }

    private var dialog: NSWindow? { driver.window.attachedSheet }

    func testUpload() throws {
        try launch(defaults: ["googleClientID": Self.clientID])
        try openDialog()
        // tele.NEF doesn't have JPEG.
        for album in ["202406", "202506", "202603"] {
            _ = try driver.find("upload-album-\(album)")
        }
        driver.attachScreenshot("dialog", window: dialog)
        try driver.input("{YYYY} 旅行", to: "upload-album", submits: false)
        _ = try driver.find("upload-album-2024 旅行")

        driver.googlePhotos.isSuspended = true
        try driver.press("upload-start")
        try driver.wait("the dialog is not closed") { dialog == nil }
        XCTAssertEqual(try driver.find("upload-progress").value, "Google Photosにアップロード中 0/3枚完了")
        driver.attachScreenshot("progress")
        driver.googlePhotos.isSuspended = false
        try driver.wait("the upload doesn't finish") { driver.element("upload-progress") == nil }
        XCTAssertEqual(driver.googlePhotos.albumTitles, ["2024 旅行", "2025 旅行", "2026 旅行"])
        XCTAssertEqual(driver.googlePhotos.names(in: "2026 旅行"), ["wide.JPG"])
        XCTAssertEqual(driver.errors, [])

        // The rule is restored, but there is nothing to upload.
        try openDialog()
        XCTAssertEqual(try driver.find("upload-album").value, "{YYYY} 旅行")
        try driver.press("upload-cancel")
        try driver.wait("the dialog is not closed") { dialog == nil }
        XCTAssertEqual(driver.googlePhotos.authenticationCount, 1)
    }

    func testAlbumNameIsNotSavedByCancel() throws {
        try launch(defaults: ["googleClientID": Self.clientID, "albumTemplate": "{YYYY}"])
        try openDialog()
        try driver.input("{YY", to: "upload-album", submits: false)
        _ = try driver.find("upload-album-{YY")
        try driver.press("upload-cancel")
        try driver.wait("the dialog is not closed") { dialog == nil }
        XCTAssertEqual(driver.defaults.string(forKey: "albumTemplate"), "{YYYY}")
        try openDialog()
        XCTAssertEqual(try driver.find("upload-album").value, "{YYYY}")
    }

    func testDeniedPermission() throws {
        try launch(defaults: ["googleClientID": Self.clientID])
        driver.googlePhotos.authentication = .deny
        try openDialog()
        try driver.press("upload-start")
        XCTAssertEqual(try driver.find("upload-failure").value, "Googleの認証に失敗しました: access_denied")
        driver.googlePhotos.authentication = .allow
        try driver.press("upload-start")
        try driver.wait("the photos are not uploaded") { driver.googlePhotos.names(in: "202603") == ["wide.JPG"] }
    }

    func testFailureOfUpload() throws {
        try launch(defaults: ["googleClientID": Self.clientID])
        driver.googlePhotos.rejectedNames = ["night.JPG"]
        try openDialog()
        try driver.press("upload-start")
        try driver.wait("the error is not shown") {
            driver.errors == [BrowserModel.ErrorMessage(title: "1枚の写真をアップロードできません", details: "night.JPG: rejected")]
        }
        XCTAssertEqual(driver.googlePhotos.names(in: "202406"), ["old.JPG"])
    }

    func testClientIDIsRequired() throws {
        try launch()
        try openDialog()
        _ = try driver.find("upload-unavailable")
        try driver.press("upload-cancel")
        try driver.wait("the dialog is not closed") { dialog == nil }
        try driver.menu("Sift", "設定…")
        try driver.input(Self.clientID, to: "google-client-id")
        driver.attachScreenshot("settings", window: driver.delegate.settingsWindow)
        try openDialog()
        try driver.press("upload-start")
        try driver.wait("the photos are not uploaded") { driver.googlePhotos.names(in: "202603") == ["wide.JPG"] }
    }

    func testIconOfUploadedPhotos() throws {
        try launch(defaults: ["googleClientID": Self.clientID])
        driver.googlePhotos.rejectedNames = ["night.JPG"]
        try openDialog()
        try driver.press("upload-start")
        try driver.wait("the icons are not shown") { namesWithIcon == ["wide.NEF", "old.JPG"] }
        driver.click(NSPoint(x: 800, y: 200))
        try select("old.JPG")
        try driver.choose("レッド", from: "label")
        try driver.wait("the label is not written") { (try? sidecar("home/old.JPG").label) == "Red" }
        driver.attachScreenshot("icon")

        try driver.menu("Sift", "設定…")
        try driver.press("upload-icon")
        try driver.wait("the icons are not hidden") { namesWithIcon == [] }
        XCTAssertFalse(driver.defaults.bool(forKey: "uploadIcon"))
        try driver.press("upload-icon")
        try driver.wait("the icons are not shown again") { namesWithIcon == ["wide.NEF", "old.JPG"] }
    }

    private var namesWithIcon: [String] {
        let labels = (try? driver.grid)?.visibleItems().map { ($0.view.accessibilityIdentifier(), $0.view.accessibilityLabel() ?? "") } ?? []
        let names = Set(labels.filter { $0.1.hasSuffix(" アップロード済み") }.map { String($0.0.dropFirst("photo-".count)) })
        return driver.visibleNames.filter(names.contains)
    }
}
