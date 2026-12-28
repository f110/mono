import AppKit
import SiftApp
import SiftLibrary
import SiftLibraryTest
import SiftSQLite
import SiftXMP
import XCTest

/// Edits the metadata, which is written to the sidecars.
@MainActor
final class EditTest: ScenarioTestCase {
    private struct State: Equatable {
        var rating = 0
        var label: String?
        var keywords: Set<String> = []
        var tags: [String: TagValue] = [:]
    }

    // MARK: Edit

    func testRating() throws {
        try launch()
        try select("wide.NEF")
        try driver.press("rating-4")
        try driver.wait("the sidecar is not written") { (try? sidecar("trip/wide.NEF").rating) == 4 }
        driver.key("5", code: 23, modifiers: .command)
        try driver.wait("the shortcut doesn't work") { (try? sidecar("trip/wide.NEF").rating) == 5 }
        try driver.press("facet-rating-5")
        try driver.waitForNames(["wide.NEF"])
    }

    func testReject() throws {
        try launch()
        try select("wide.NEF")
        XCTAssertEqual(try driver.find("rating-reject").toolTip, "除外")
        try driver.press("rating-reject")
        try driver.wait("the sidecar is not written") { (try? sidecar("trip/wide.NEF").rating) == -1 }
        try driver.wait("the tooltip is not updated") { driver.element("rating-reject")?.toolTip == "除外を解除" }
        driver.attachScreenshot("reject")
        try driver.press("rating-reject")
        try driver.wait("the rejection is not cleared") { (try? sidecar("trip/wide.NEF").rating) == 0 }
        try driver.wait("the tooltip is not restored") { driver.element("rating-reject")?.toolTip == "除外" }
    }

    func testBatchEdit() throws {
        try launch()
        try driver.menu("編集", "すべてを選択")
        try driver.wait("all photos are not selected") { driver.model.selectedPhotos.count == 4 }
        try driver.choose("ブルー", from: "label")
        try driver.addKeyword("旅行|京都")
        for path in ["trip/wide.NEF", "trip/tele.NEF", "home/night.JPG", "home/old.JPG"] {
            try driver.wait("the sidecar of \(path) is not written") {
                let values = try? sidecar(path)
                return values?.label == "Blue" && values?.hierarchicalKeywords == ["旅行|京都"]
            }
        }
        try driver.wait("the keyword is not shown") { driver.keywords == ["旅行 › 京都"] }
        try driver.chooseFromContextMenu("削除", ofKeyword: "旅行 › 京都")
        try driver.wait("the keyword is not removed") { (try? sidecar("home/old.JPG").keywords) == [] }
    }

    func testDifferentValues() throws {
        try launch()
        try driver.menu("編集", "すべてを選択")
        try driver.wait("all photos are not selected") { driver.model.selectedPhotos.count == 4 }
        XCTAssertEqual(try driver.find("label").value, "なし")
        XCTAssertNil(driver.element("rating-different"))
        XCTAssertFalse(try driver.menuTitles(of: "label").contains("複数の値"))

        driver.model.selection = []
        try select("wide.NEF")
        try driver.press("rating-4")
        try driver.choose("ブルー", from: "label")
        try driver.wait("the label is not shown") { driver.element("label")?.value == "ブルー" }
        XCTAssertNil(driver.element("rating-different"))
        try driver.menu("編集", "すべてを選択")
        try driver.wait("the different labels are not shown") { driver.element("label")?.value == "複数の値" }
        XCTAssertEqual(try driver.find("rating-different").value, "複数の値")
        driver.pump(0.3)
        driver.attachScreenshot("different")

        try driver.choose("なし", from: "label")
        try driver.wait("the label is not cleared") { (try? sidecar("trip/wide.NEF").label) == .some(nil) }
        try driver.wait("the cleared label is not shown") { driver.element("label")?.value == "なし" }
        XCTAssertEqual(try driver.find("rating-different").value, "複数の値")
        try driver.press("rating-3")
        try driver.wait("the same rating is not shown") { driver.element("rating-different") == nil }
        try driver.wait("the sidecar is not written") { (try? sidecar("home/old.JPG").rating) == 3 }
    }

    func testKeywordIsChosenFromLibrary() throws {
        try launch()
        try select("wide.NEF")
        try driver.addKeyword("旅行|京都")
        try driver.wait("the keyword is not written") { (try? sidecar("trip/wide.NEF").hierarchicalKeywords) == ["旅行|京都"] }
        try driver.addKeyword("夜景")
        try driver.wait("the keyword is not added") { driver.model.commonValues.keywords == ["旅行|京都", "夜景"] }
        // The keywords of the photos which don't match the query can be chosen too.
        try driver.input("old", to: "search")
        try driver.waitForNames(["old.JPG"])
        try select("old.JPG")
        XCTAssertEqual(try driver.menuTitles(of: "choose-keyword"), ["旅行 › 京都", "夜景"].sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        driver.attachScreenshot("keyword")
        try driver.choose("旅行 › 京都", from: "choose-keyword")
        try driver.wait("the chosen keyword is not written") { (try? sidecar("home/old.JPG").hierarchicalKeywords) == ["旅行|京都"] }
        try driver.wait("the keyword is not shown") { driver.keywords == ["旅行 › 京都"] }
        XCTAssertEqual(try driver.menuTitles(of: "choose-keyword"), ["夜景"])
    }

    func testKeywordsAreEditedAsTokens() throws {
        try launch()
        try select("wide.NEF")
        try driver.addKeyword("旅行|京都")
        try driver.typeKeyword("夜景,")
        try driver.wait("the keywords are not written") { Set((try? sidecar("trip/wide.NEF").allKeywords) ?? []) == ["旅行|京都", "夜景"] }
        try driver.wait("the tokens are not shown") { driver.keywords == ["旅行 › 京都", "夜景"] }
        driver.attachScreenshot("tokens")

        let token = driver.window.convertFromScreen(try XCTUnwrap(driver.element("keywords")?.children.first { $0.value == "夜景" }).frame)
        driver.click(NSPoint(x: token.midX, y: token.midY))
        driver.key("\u{7f}", code: 51)
        try driver.wait("the keyword is not removed") { (try? sidecar("trip/wide.NEF").allKeywords) == ["旅行|京都"] }
        try driver.wait("the token is not removed") { driver.keywords == ["旅行 › 京都"] }
        driver.key("z", modifiers: .command)
        try driver.wait("the keyword is not restored") { Set((try? sidecar("trip/wide.NEF").allKeywords) ?? []) == ["旅行|京都", "夜景"] }
        try driver.wait("the token is not restored") { driver.keywords == ["旅行 › 京都", "夜景"] }
    }

    func testKeywordIsCompleted() throws {
        try launch()
        try select("wide.NEF")
        try driver.addKeyword("旅行|京都")
        try driver.wait("the keyword is not written") { driver.model.keywords == ["旅行|京都"] }
        for (name, path, text) in [("old.JPG", "home/old.JPG", "旅行"), ("tele.NEF", "trip/tele.NEF", "京都")] {
            try select(name)
            try driver.wait("the tokens of the previous photo remain") { driver.keywords == [] }
            try driver.completeKeyword(text)
            try driver.wait("the completion of \(text) is not written") { (try? sidecar(path).hierarchicalKeywords) == ["旅行|京都"] }
            try driver.wait("the token is not shown") { driver.keywords == ["旅行 › 京都"] }
        }
    }

    func testKeywordsOfSomePhotosAreKept() throws {
        try launch()
        for (name, keywords) in [("wide.NEF", ["共通", "海"]), ("old.JPG", ["共通", "山"])] {
            try select(name)
            driver.model.edit(SidecarEdit(addedKeywords: keywords))
        }
        driver.click(try driver.position(of: "wide.NEF"), modifiers: .command)
        try driver.wait("the common keyword is not shown") { driver.model.selection.count == 2 && driver.keywords == ["共通"] }
        try driver.addKeyword("夜景")
        try driver.wait("the keyword is not shown") { driver.keywords == ["共通", "夜景"] }
        try driver.chooseFromContextMenu("削除", ofKeyword: "共通")
        for (path, keyword) in [("trip/wide.NEF", "海"), ("home/old.JPG", "山")] {
            try driver.wait("the keywords of \(path) are not correct") { Set((try? sidecar(path).allKeywords) ?? []) == [keyword, "夜景"] }
        }
    }

    func testKeywordsAreWrapped() throws {
        try launch()
        try select("wide.NEF")
        let height = try driver.find("keywords").frame.height
        let keywords = (1...6).map { "長いキーワードその\($0)" }
        driver.model.edit(SidecarEdit(addedKeywords: keywords))
        try driver.wait("the tokens are not shown") { driver.keywords == keywords }
        driver.pump(0.3)
        driver.attachScreenshot("wrapped tokens")
        let field = try driver.find("keywords")
        XCTAssertGreaterThan(field.frame.height, height * 2)
        // The frame of the token is larger than the drawn one by a point.
        let frame = field.frame.insetBy(dx: -1, dy: -1)
        for token in field.children {
            XCTAssertTrue(frame.contains(token.frame), "\(token.value ?? "") is not in the field")
        }
    }

    /// The photo already has the keyword as a part of the hierarchical one.
    func testKeywordWithoutChangeIsNotShown() throws {
        try launch()
        try select("wide.NEF")
        try driver.addKeyword("旅行|京都")
        try driver.wait("the keyword is not shown") { driver.keywords == ["旅行 › 京都"] }
        for text in ["京都", "旅行|京都"] {
            try driver.addKeyword(text)
            driver.pump(0.5)
            try driver.wait("\(text) remains") { driver.keywords == ["旅行 › 京都"] }
        }
    }

    /// The rare keywords have to be able to be chosen even if there are a lot of keywords.
    func testAllKeywordsCanBeChosen() throws {
        driver = try Driver { fixture in
            try LargeLibrary.fill(fixture.library.catalog, fixture.library.userStore, count: 2)
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
            // The photos are kept because the volume is offline.
            fixture.volumes.unmount("disk")
            try fixture.library.edit([1, 2], SidecarEdit(addedKeywords: (0..<500).map { "common \($0)" }))
            try fixture.library.edit([1], SidecarEdit(addedKeywords: ["rare"]))
        }
        try driver.wait("the keywords are not loaded") { !driver.model.keywords.isEmpty }
        XCTAssertEqual(Set((0..<500).map { "common \($0)" } + ["rare"]).subtracting(driver.model.keywords), [])
    }

    /// The inspector only has the details of some of the photos.
    func testBatchEditOfManyPhotos() throws {
        driver = try Driver { fixture in
            try LargeLibrary.fill(fixture.library.catalog, fixture.library.userStore, count: 230)
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
            // The photos are kept because the volume is offline.
            fixture.volumes.unmount("disk")
            try fixture.library.edit(Array(1...230), SidecarEdit(rating: 3, label: .set("Blue"), addedKeywords: ["共通"]))
            try fixture.library.edit(Array(1...200), SidecarEdit(addedKeywords: ["一部"]))
            try fixture.library.edit(Array(201...230), SidecarEdit(rating: 5, label: .set("Red")))
        }
        try driver.wait("the photos are not shown") { !driver.visibleNames.isEmpty }
        try driver.menu("編集", "すべてを選択")
        try driver.wait("the common keyword is not shown") { driver.keywords == ["共通"] }
        XCTAssertEqual(driver.element("label")?.value, "複数の値")
        try driver.press("rating-3")
        var query = SearchQuery()
        query.facets[.rating] = ["3"]
        try driver.wait("the ratings are not the same") { (try? driver.model.library.catalog.count(query)) == 230 }
    }

    func testUndo() throws {
        try launch()
        for (name, rating) in [("wide.NEF", 2), ("tele.NEF", 5)] {
            try select(name)
            try driver.press("rating-\(rating)")
            try driver.wait("the sidecar is not written") { (try? sidecar("trip/\(name)").rating) == rating }
        }
        try driver.menu("編集", "すべてを選択")
        try driver.press("rating-3")
        try driver.choose("ブルー", from: "label")
        try driver.addKeyword("海")
        try driver.addKeyword("旅行|京都")
        try driver.input("点数", to: "tag-name")
        try driver.input("80", to: "tag-value")
        let library = driver.model.library
        func states() throws -> [String: State] {
            Dictionary(uniqueKeysWithValues: try library.catalog.photos(driver.model.ids).map {
                ($0.name, State(rating: $0.values.rating, label: $0.values.label, keywords: Set($0.values.allKeywords), tags: try library.userStore.tags(of: $0.id)))
            })
        }
        let names = ["wide.NEF", "tele.NEF", "night.JPG", "old.JPG"]
        func all(_ state: State) -> [String: State] {
            Dictionary(uniqueKeysWithValues: names.map { ($0, state) })
        }
        let steps = [
            ["wide.NEF": State(rating: 2), "tele.NEF": State(rating: 5), "night.JPG": State(), "old.JPG": State()],
            all(State(rating: 3)),
            all(State(rating: 3, label: "Blue")),
            all(State(rating: 3, label: "Blue", keywords: ["海"])),
            all(State(rating: 3, label: "Blue", keywords: ["海", "旅行|京都"])),
            all(State(rating: 3, label: "Blue", keywords: ["海", "旅行|京都"], tags: ["点数": .text("80")])),
        ]
        try driver.wait("the photos are not edited") { (try? states()) == steps.last }
        for (index, step) in steps.enumerated().dropLast().reversed() {
            driver.key("z", modifiers: .command)
            try driver.wait("the edit \(index) is not undone") { (try? states()) == step }
        }
        try driver.wait("the sidecars are not restored") { (try? sidecar("trip/wide.NEF").rating) == 2 && (try? sidecar("trip/tele.NEF").rating) == 5 }
        for (index, step) in steps.enumerated().dropFirst() {
            driver.key("Z", modifiers: .command)
            try driver.wait("the edit \(index) is not redone") { (try? states()) == step }
        }
    }

    func testEditWithoutChangeIsNotUndone() throws {
        try launch()
        try select("wide.NEF")
        for _ in 0..<2 {
            driver.key("5", code: 23, modifiers: .command)
        }
        try driver.wait("the sidecar is not written") { (try? sidecar("trip/wide.NEF").rating) == 5 }
        driver.pump(0.2)
        driver.key("z", modifiers: .command)
        try driver.wait("the rating is not undone") { (try? sidecar("trip/wide.NEF").rating) == 0 }
        XCTAssertFalse(driver.window.undoManager!.canUndo)
    }

    /// The rated photos disappear from the list one after another.
    func testRatingOfUnratedPhotosInViewer() throws {
        try launch()
        try driver.press("facet-rating-0")
        driver.click(try driver.position(of: "wide.NEF"), count: 2)
        _ = try driver.find("viewer")
        driver.key("3", code: 20, modifiers: .command)
        try driver.wait("the photo doesn't disappear from the list") { driver.model.ids.count == 3 }
        XCTAssertEqual(driver.element("viewer")?.label, "wide.NEF")
        driver.key("5", code: 23, modifiers: .command)
        try driver.wait("the opened photo can't be edited again") { (try? sidecar("trip/wide.NEF").rating) == 5 }
        try driver.wait("the inspector doesn't show the opened photo") { driver.model.selectedPhotos.map(\.values.rating) == [5] }

        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "night.JPG" }
        driver.key("2", code: 19, modifiers: .command)
        try driver.wait("the photo doesn't disappear from the list") { driver.model.ids.count == 2 }
        driver.arrow(NSLeftArrowFunctionKey, code: 123)
        try driver.wait("the previous photo is not shown") { driver.element("viewer")?.label == "tele.NEF" }
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "old.JPG" }
        driver.key("1", code: 18, modifiers: .command)
        try driver.wait("the photo doesn't disappear from the list") { driver.model.ids.count == 1 }
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        XCTAssertEqual(driver.element("viewer")?.label, "old.JPG")

        driver.key("\u{1b}", code: 53)
        try driver.waitForNames(["tele.NEF"])
        XCTAssertEqual(driver.model.selection, [], "the photo which is not in the list is selected")
    }

    func testOpenedPhotoIsRemoved() throws {
        try launch()
        driver.click(try driver.position(of: "wide.NEF"), count: 2)
        _ = try driver.find("viewer")
        for name in ["wide.NEF", "wide.JPG"] {
            try FileManager.default.removeItem(at: driver.fixture.disk.appendingPathComponent("trip/\(name)"))
        }
        try driver.wait("the photo doesn't disappear from the list") { driver.model.ids.count == 3 }
        XCTAssertEqual(driver.model.selection, [])
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "night.JPG" }
    }

    func testEditsBeforeQuitAreApplied() throws {
        try launch()
        try driver.menu("編集", "すべてを選択")
        for index in 0..<50 {
            driver.model.edit(SidecarEdit(rating: index % 6))
            driver.model.setTag(name: "n", value: .number(Double(index)))
        }
        let library = driver.model.library
        driver.delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        for photo in try library.catalog.photos(Array(driver.model.ids)) {
            XCTAssertEqual(photo.values.rating, 1, photo.name)
            XCTAssertEqual(try library.userStore.tags(of: photo.id), ["n": .number(49)], photo.name)
        }
    }

    func testQuitWhileDiskDoesNotRespond() throws {
        try launch()
        try select("wide.NEF")
        let volumes = driver.fixture.volumes
        volumes.suspend()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { volumes.resume() }
        try driver.press("rating-4")
        try driver.wait("the background work doesn't access the disk") { volumes.isAccessWaiting }

        let time = ContinuousClock().measure {
            driver.delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertLessThan(time, .seconds(1))
        // The change is written by the next launch.
        XCTAssertEqual(try driver.model.library.userStore.pendingWriteCount(), 1)
        volumes.resume()
    }

    func testTag() throws {
        try launch()
        try select("wide.NEF")
        try driver.input("点数", to: "tag-name")
        try driver.choose("数値", from: "tag-kind")
        try driver.input("80", to: "tag-value")
        _ = try driver.find("remove-tag-点数")
        XCTAssertFalse(FileManager.default.fileExists(atPath: driver.fixture.disk.appendingPathComponent("trip/wide.NEF.xmp").path))
        try driver.press("facet-tag-点数")
        try driver.waitForNames(["wide.NEF"])
    }

    func testExternalChange() throws {
        try launch()
        try Sidecar.write([SidecarEdit(rating: 3)], to: driver.fixture.disk.appendingPathComponent("trip/tele.NEF.xmp"))
        _ = try driver.find("facet-rating-3")
        try driver.press("facet-rating-3")
        try driver.waitForNames(["tele.NEF"])
    }

    // MARK: Errors

    func testFailureOfAddingFolder() throws {
        try launch()
        driver.fixture.volumes.unmount("disk")
        try driver.menu("ファイル", "フォルダを追加…")
        try driver.wait("the error is not shown") { !driver.errors.isEmpty }
        XCTAssertEqual(
            driver.errors, [BrowserModel.ErrorMessage(title: "フォルダを追加できません", details: "ボリュームを識別できません: \(driver.fixture.disk.path)")])
    }

    func testFailureOfWritingSidecar() throws {
        try launch()
        try select("wide.NEF")
        let folder = driver.fixture.disk.appendingPathComponent("trip").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        try driver.press("rating-4")
        try driver.wait("the error is not shown") { !driver.errors.isEmpty }
        let message = try XCTUnwrap(driver.errors.first)
        XCTAssertEqual(message.title, "サイドカーを書き込めません")
        XCTAssertTrue(message.details.hasPrefix("wide.NEF.xmp: "), message.details)
        XCTAssertFalse(message.details.contains("Error Domain"), message.details)
    }

    func testFailureOfDatabase() throws {
        try launch()
        try select("wide.NEF")
        let model = driver.model
        model.saveAlbum(name: "旅行")
        _ = try driver.find("album-旅行")
        let album = try XCTUnwrap(model.albums.first)
        let folder = try XCTUnwrap(model.folders.first)
        let directory = driver.fixture.libraryDirectory
        let users = try Database(path: directory.appendingPathComponent("user.sqlite").path)
        for table in ["smart_albums", "tags", "pending_writes", "folders"] {
            try users.execute("ALTER TABLE \(table) RENAME TO broken_\(table)")
        }
        try Database(path: directory.appendingPathComponent("catalog.sqlite").path).execute("ALTER TABLE photos RENAME TO broken_photos")

        let operations: [(String, () throws -> Void)] = [
            ("写真を検索できません", { model.search() }),
            ("選択した写真の情報を読み込めません", { model.selection = Set(model.ids) }),
            ("レーティングを変更できません", { model.edit(SidecarEdit(rating: 1)) }),
            ("タグを変更できません", { model.setTag(name: "n", value: .number(1)) }),
            ("サイドバーの項目を読み込めません", { model.addFolders([]) }),
            ("フォルダを削除できません", { model.removeFolder(folder) }),
            ("スマートアルバムを保存できません", { model.saveAlbum(name: "新規") }),
            ("スマートアルバムの名前を変更できません", { model.renameAlbum(album, name: "新名") }),
            ("スマートアルバムを削除できません", { model.removeAlbum(album) }),
            ("選択した写真のファイルを取得できません", { self.driver.delegate.windowController?.revealInFinder(nil) }),
        ]
        for (title, operation) in operations {
            try operation()
            try driver.wait("\(title) is not shown") { driver.errors.contains { $0.title == title && $0.details.contains("no such table") } }
        }
    }

    func testSuccessiveFailures() throws {
        try launch()
        let model = driver.model
        model.saveAlbum(name: "旅行")
        _ = try driver.find("album-旅行")
        let album = try XCTUnwrap(model.albums.first)
        let users = try Database(path: driver.fixture.libraryDirectory.appendingPathComponent("user.sqlite").path)
        try users.execute("ALTER TABLE smart_albums RENAME TO broken_smart_albums")

        model.renameAlbum(album, name: "新名")
        model.removeAlbum(album)
        try driver.wait("the errors are not shown") { driver.errors.count >= 3 }
        XCTAssertEqual(driver.errors.map(\.title), ["スマートアルバムの名前を変更できません", "スマートアルバムを削除できません", "サイドバーの項目を読み込めません"])
    }

    func testAlertOfError() throws {
        try launch()
        AppConfiguration().showError(BrowserModel.ErrorMessage(title: "写真を検索できません", details: "disk I/O error"), driver.window)
        let sheet = try XCTUnwrap(driver.window.attachedSheet)
        driver.pump(0.5)
        for text in ["写真を検索できません", "disk I/O error"] {
            XCTAssertNotNil(Element.application.first { $0.value == text && $0.isIn(sheet) }, text)
        }
        driver.window.endSheet(sheet)
    }

    // MARK: Offline

    func testOfflineVolume() throws {
        try launch()
        driver.fixture.volumes.unmount("disk")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil)
        try driver.input("400", to: "focalLength-min")
        try driver.waitForNames(["tele.NEF"])
        try select("tele.NEF")
        driver.key("\r", code: 36)
        try driver.wait("the thumbnail is not shown") { driver.element("viewer")?.value == "600x400" }
        driver.key("\u{1b}", code: 53)
        try driver.press("rating-2")
        XCTAssertEqual(try driver.find("pending-writes").value, "書き込み待ち 1枚")
        XCTAssertFalse(FileManager.default.fileExists(atPath: driver.fixture.disk.appendingPathComponent("trip/tele.NEF.xmp").path))

        driver.fixture.volumes.mount("disk", at: driver.fixture.disk)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
        try driver.wait("the sidecar is not written after the volume is mounted") { (try? sidecar("trip/tele.NEF").rating) == 2 }
        try driver.wait("the message remains") { driver.element("pending-writes") == nil }
    }
}
