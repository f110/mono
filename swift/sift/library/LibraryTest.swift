import Foundation
import SiftImage
import SiftImageTest
@testable import SiftLibrary
import SiftLibraryTest
import SiftXMP
import XCTest

final class LibraryTest: XCTestCase {
    private var fixture: LibraryFixture!
    private var library: Library { fixture.library }

    override func setUpWithError() throws {
        fixture = try LibraryFixture()
    }

    override func tearDown() {
        fixture.close()
        fixture = nil
    }

    private func addDisk() async throws {
        try library.addFolder(fixture.disk)
        await library.waitUntilIdle()
    }

    private func photo(_ name: String) throws -> Photo {
        try XCTUnwrap(try fixture.photos().first { $0.name == name }, "\(name) is not found")
    }

    private func move(_ from: String, _ to: String) throws {
        let destination = fixture.disk.appendingPathComponent(to)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.disk.appendingPathComponent(from), to: destination)
    }

    private func sidecar(_ path: String) throws -> SidecarValues {
        try Sidecar(data: Data(contentsOf: fixture.disk.appendingPathComponent(path + ".xmp"))).values
    }

    // MARK: Index

    func testIndex() async throws {
        try fixture.write("2026/DSC_0001.NEF") {
            $0.zLensID = 9
            $0.coordinate = Coordinate(latitude: 35.681236, longitude: 139.767125)
            $0.direction = 90
            $0.gpsDate = "2026:03:03"
            $0.gpsTime = "20:06:05"
        }
        try fixture.write("2026/DSC_0001.JPG")
        try fixture.write("2026/sub/DSC_0002.HIF") { $0.color = [1, 0, 0] }
        try Data("memo".utf8).write(to: fixture.disk.appendingPathComponent("2026/memo.txt"))
        try await addDisk()

        let photos = try fixture.photos()
        XCTAssertEqual(photos.map(\.name), ["DSC_0001.NEF", "DSC_0002.HIF"])
        let raw = photos[0]
        XCTAssertEqual(raw.location, FileLocation(volume: "disk", path: "2026/DSC_0001.NEF"))
        XCTAssertEqual(raw.companions.map(\.name), ["DSC_0001.JPG"])
        XCTAssertEqual(raw.lensID, "Z:9")
        XCTAssertEqual(raw.lens, "Nikkor Z 50mm f/1.8 S")
        XCTAssertEqual(raw.place, "日本 東京都 千代田区 丸の内一丁目")
        XCTAssertFalse(raw.isPositionInaccurate)
        // It was 5:06 in the morning.
        XCTAssertEqual(try XCTUnwrap(raw.sunAzimuth), 88, accuracy: 3)
        XCTAssertEqual(try XCTUnwrap(raw.sunAltitude), -13, accuracy: 2)
        let hash = try XCTUnwrap(raw.contentHash)
        XCTAssertEqual(library.thumbnails.image(for: hash, size: .small)?.width, 256)
        XCTAssertEqual(library.thumbnails.image(for: hash, size: .large)?.width, 600, "the small photo is not enlarged")
        XCTAssertNil(photos[1].place)
    }

    func testLensOfGR() async throws {
        try fixture.write("R0000001.JPG") {
            $0.model = "RICOH GR IIIx"
            $0.grLensID = [31, 4]
        }
        try await addDisk()
        let photo = try photo("R0000001.JPG")
        XCTAssertEqual(photo.lensID, "31 4")
        XCTAssertEqual(photo.lens, "26.1mm F2.8")
    }

    func testSettingsOfCamera() async throws {
        try fixture.write("DSC_0001.NEF") {
            ($0.exposureProgram, $0.meteringMode, $0.exposureBias) = (1, 5, -0.7)
            $0.makerNoteValues = [0x0007: .ascii("AF-C  "), 0x0089: .short(33)]
        }
        try fixture.write("DSC_0002.JPG")
        try await addDisk()
        let raw = try photo("DSC_0001.NEF")
        XCTAssertEqual(raw.metadata.exposureProgram, .manual)
        XCTAssertEqual(raw.metadata.meteringMode, .pattern)
        XCTAssertEqual(raw.metadata.exposureBias ?? 0, -0.7, accuracy: 0.0001)
        var settings = CameraSettings()
        (settings.focusMode, settings.isContinuous, settings.isAutoISO, settings.bracketing) = ("AF-C", true, true, .off)
        XCTAssertEqual(raw.settings, settings)
        let jpeg = try photo("DSC_0002.JPG")
        XCTAssertNil(jpeg.metadata.exposureProgram)
        XCTAssertEqual(jpeg.settings, CameraSettings())
    }

    func testProgress() async throws {
        // It is larger than the batch of the background work.
        let count = 70
        for index in 0..<count {
            try fixture.write("\(index).NEF") { ($0.width, $0.height, $0.seed) = (60, 40, UInt8(index)) }
        }
        let events = library.events()
        try library.addFolder(fixture.disk)
        var completed: [Library.Work: [Int]] = [:]
        for await event in events {
            guard case .progress(let progress) = event else { continue }
            if progress == .idle { break }
            guard case .working(let work, let value, let total) = progress else { continue }
            XCTAssertEqual(total, count, "\(work)")
            completed[work, default: []].append(value)
        }
        XCTAssertEqual(Set(completed.keys), [.importing, .thumbnail, .makerNote, .derived])
        for (work, values) in completed {
            XCTAssertEqual(values.first, 0, "\(work)")
            XCTAssertEqual(values.last, count, "\(work)")
            XCTAssertEqual(values, values.sorted(), "\(work)")
        }

        let ids = try fixture.photos().prefix(2).map(\.id)
        let written = try await writingProgress { try library.edit(ids, SidecarEdit(rating: 3)) }
        XCTAssertEqual(written.first, .working(.writing, completed: 0, total: 2))
        XCTAssertEqual(written.last, .working(.writing, completed: 2, total: 2))
    }

    /// Returns the progress of writing the sidecars until the background work finishes.
    private func writingProgress(_ edit: () throws -> Void) async throws -> [Library.Progress] {
        let events = library.events()
        try edit()
        var result: [Library.Progress] = []
        for await event in events {
            guard case .progress(let progress) = event else { continue }
            if progress == .idle { break }
            if case .working(.writing, _, _) = progress {
                result.append(progress)
            }
        }
        return result
    }

    func testProgressOfWritingWithPendingPhotos() async throws {
        try fixture.write("a.NEF")
        try fixture.write("broken.NEF") { $0.seed = 9 }
        try Data("broken".utf8).write(to: fixture.disk.appendingPathComponent("broken.NEF.xmp"))
        let usb = fixture.root.appendingPathComponent("usb")
        try FileManager.default.createDirectory(at: usb, withIntermediateDirectories: true)
        for index in 0..<3 {
            var photo = PhotoFixture()
            photo.seed = UInt8(index + 2)
            try photo.write(to: usb.appendingPathComponent("usb\(index).NEF"))
        }
        fixture.volumes.mount("usb", at: usb)
        try library.addFolder(usb)
        try await addDisk()
        let photos = try fixture.photos()
        fixture.volumes.unmount("usb")

        let offline = try await writingProgress { try library.edit(photos.filter { $0.location.volume == "usb" }.map(\.id), SidecarEdit(rating: 3)) }
        XCTAssertEqual(offline, [])
        let online = try await writingProgress { try library.edit(photos.filter { $0.location.volume == "disk" }.map(\.id), SidecarEdit(rating: 3)) }
        XCTAssertEqual(online.first, .working(.writing, completed: 0, total: 2))
        XCTAssertEqual(online.last, .working(.writing, completed: 2, total: 2), "the photo which can't be written is not counted")
        XCTAssertEqual(try sidecar("a.NEF").rating, 3)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 4)
    }

    func testUnreadableFileIsListed() async throws {
        try Data("broken".utf8).write(to: fixture.disk.appendingPathComponent("broken.NEF"))
        try fixture.write("a.NEF")
        try await addDisk()
        XCTAssertEqual(try fixture.names(), ["a.NEF", "broken.NEF"])
    }

    func testRemovedFileDisappears() async throws {
        try fixture.write("a.NEF")
        try fixture.write("b.NEF") { $0.seed = 2 }
        try await addDisk()
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF"))
        try await fixture.index()
        XCTAssertEqual(try fixture.names(), ["b.NEF"])
    }

    func testCompanionBecomesPrimaryWithoutRaw() async throws {
        try fixture.write("a.NEF")
        try fixture.write("a.JPG")
        try await addDisk()
        XCTAssertEqual(try fixture.names(), ["a.NEF"])
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF"))
        try await fixture.index()
        XCTAssertEqual(try fixture.names(), ["a.JPG"])
    }

    func testFolders() async throws {
        try fixture.write("one/a.NEF")
        try fixture.write("one/two/b.NEF") { $0.seed = 2 }
        try library.addFolder(fixture.disk.appendingPathComponent("one"))
        try library.addFolder(fixture.disk.appendingPathComponent("one/two"))
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), ["a.NEF", "b.NEF"])
        let folders = try library.userStore.folders()
        XCTAssertEqual(folders.map(\.name), ["one", "two"])
        XCTAssertEqual(try fixture.names { $0.folder = folders[1].location }, ["b.NEF"])

        try library.removeFolder(folders[0])
        XCTAssertEqual(try fixture.names(), ["b.NEF"])
    }

    func testFolderRemovedBeforeScan() async throws {
        for index in 0..<30 {
            try fixture.write("\(index).NEF")
        }
        try library.addFolder(fixture.disk)
        try library.removeFolder(try XCTUnwrap(try library.userStore.folders().first))
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), [])
    }

    func testFolderRemovedWhileImporting() async throws {
        for index in 0..<600 {
            try fixture.write("disk/\(index).NEF")
        }
        try fixture.write("disk/sub/a.NEF")
        try library.addFolder(fixture.disk.appendingPathComponent("disk/sub"))
        await library.waitUntilIdle()
        try library.addFolder(fixture.disk.appendingPathComponent("disk"))
        while try fixture.names().count < 2 {
            try await Task.sleep(for: .milliseconds(1))
        }
        try library.removeFolder(try XCTUnwrap(try library.userStore.folders().first { $0.name == "disk" }))
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), ["a.NEF"])
    }

    func testWatchedChanges() async throws {
        try await addDisk()
        try fixture.write("new/a.NEF")
        try await wait { try self.fixture.names() == ["a.NEF"] }
        try move("new/a.NEF", "moved/b.NEF")
        try await wait { try self.fixture.names() == ["b.NEF"] }
        try Sidecar.write([SidecarEdit(rating: 5)], to: fixture.disk.appendingPathComponent("moved/b.NEF.xmp"))
        try await wait { try self.fixture.photos().map(\.values.rating) == [5] }
        try move("moved", "renamed")
        try await wait { try self.fixture.photos().map(\.location.path) == ["renamed/b.NEF"] }
    }

    func testChangesInHiddenDirectoryAndPackageAreIgnored() async throws {
        try await addDisk()
        try fixture.write(".hidden/a.NEF")
        try fixture.write(".hidden/sub/b.NEF")
        try fixture.write("Photos Library.photoslibrary/originals/c.NEF")
        try fixture.write("visible/d.NEF")
        try await wait { try self.fixture.names().contains("d.NEF") }
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), ["d.NEF"])
        // The hidden directory can be registered explicitly.
        try library.addFolder(fixture.disk.appendingPathComponent(".hidden"))
        await library.waitUntilIdle()
        try fixture.write(".hidden/e.NEF")
        try await wait { try self.fixture.names() == ["a.NEF", "b.NEF", "d.NEF", "e.NEF"] }
    }

    private func wait(until condition: @escaping () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if (try? condition()) == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timeout")
    }

    // MARK: Identity

    func testMovedFileKeepsIdentity() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let original = try photo("a.NEF")
        try library.setTag([original.id], name: "作品", value: .text("朝"))

        try move("a.NEF", "2026/renamed.NEF")
        try await fixture.index()
        let moved = try photo("renamed.NEF")
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(try library.userStore.tags(of: moved.id), ["作品": .text("朝")])
        XCTAssertEqual(try fixture.names { $0.text = "renamed" }, ["renamed.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "a.nef" }, [])
    }

    func testFileMovedWithMetadataChangeKeepsIdentity() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let original = try photo("a.NEF")
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF"))
        try fixture.write("b.NEF") { $0.dateTime = "2020:01:01 00:00:00" }
        try await fixture.index()
        XCTAssertEqual(try photo("b.NEF").id, original.id)
    }

    /// The names which only differ in the normalization are equal as String.
    func testFileRenamedToAnotherNormalization() async throws {
        let (composed, decomposed) = ("\u{304C}.NEF", "\u{304B}\u{3099}.NEF")
        // FileManager always creates the file of the decomposed name.
        try fixture.write(decomposed)
        XCTAssertEqual(rename(fixture.disk.path + "/" + decomposed, fixture.disk.path + "/" + composed), 0)
        try await addDisk()
        let original = try XCTUnwrap(try fixture.photos().first)
        XCTAssertEqual(Array(original.location.path.unicodeScalars), Array(composed.unicodeScalars))
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent(composed))
        try fixture.write(decomposed) { $0.dateTime = "2020:01:01 00:00:00" }
        try await fixture.index()
        try await fixture.index()
        let photos = try fixture.photos()
        XCTAssertEqual(photos.map(\.id), [original.id])
        XCTAssertEqual(photos.map { Array($0.location.path.unicodeScalars) }, [Array(decomposed.unicodeScalars)])
    }

    func testFileCopiedBeforeRemovalKeepsIdentity() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let original = try photo("a.NEF")
        try library.setTag([original.id], name: "n", value: .number(1))
        try FileManager.default.copyItem(at: fixture.disk.appendingPathComponent("a.NEF"), to: fixture.disk.appendingPathComponent("b.NEF"))
        try await fixture.index()
        XCTAssertNotEqual(try photo("b.NEF").id, original.id)
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF"))
        try await fixture.index()
        XCTAssertEqual(try photo("b.NEF").id, original.id)
        XCTAssertEqual(try fixture.names(), ["b.NEF"])
    }

    func testChangedFileKeepsIdentity() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let original = try photo("a.NEF")
        try fixture.write("a.NEF") {
            $0.seed = 9
            $0.iso = 6400
        }
        try await fixture.index()
        let changed = try photo("a.NEF")
        XCTAssertEqual(changed.id, original.id)
        XCTAssertEqual(changed.metadata.iso, 6400)
        XCTAssertNotEqual(changed.contentHash, original.contentHash)
    }

    func testMovedAndEditedImageIsAnotherFile() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let original = try photo("a.NEF")
        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF"))
        try fixture.write("b.NEF") { $0.seed = 9 }
        try await fixture.index()
        XCTAssertNotEqual(try photo("b.NEF").id, original.id)
    }

    func testRebuildOfCatalog() async throws {
        try fixture.write("a.NEF") { $0.iso = 3200 }
        try await addDisk()
        let original = try photo("a.NEF")
        try library.setTag([original.id], name: "n", value: .number(1))
        try library.edit([original.id], SidecarEdit(rating: 4, addedKeywords: ["海"]))
        await library.waitUntilIdle()

        try fixture.reopen(deletingCatalog: true)
        XCTAssertEqual(try fixture.names(), [])
        try library.start()
        await library.waitUntilIdle()
        let rebuilt = try photo("a.NEF")
        XCTAssertEqual(rebuilt.id, original.id)
        XCTAssertEqual(rebuilt.metadata.iso, 3200)
        XCTAssertEqual(rebuilt.values.rating, 4)
        XCTAssertEqual(rebuilt.values.keywords, ["海"])
        XCTAssertEqual(try library.userStore.tags(of: rebuilt.id), ["n": .number(1)])
    }

    func testBrokenCatalogIsRebuilt() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        library.stop()
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: fixture.libraryDirectory.appendingPathComponent("catalog.sqlite" + suffix))
        }
        try Data(repeating: 1, count: 8192).write(to: fixture.libraryDirectory.appendingPathComponent("catalog.sqlite"))
        try fixture.reopen()
        try library.start()
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), ["a.NEF"])
    }

    func testLostUserStore() async throws {
        for index in 0..<3 {
            try fixture.write("\(index).NEF") { $0.seed = UInt8(index) }
        }
        try await addDisk()
        library.stop()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: fixture.libraryDirectory.appendingPathComponent("user.sqlite" + suffix))
        }
        try fixture.reopen()
        XCTAssertEqual(try fixture.names(), [])

        try fixture.write("0.NEF") { $0.iso = 6400 }
        try fixture.write("new.NEF") { $0.seed = 9 }
        try await addDisk()
        XCTAssertEqual(try fixture.names(), ["0.NEF", "1.NEF", "2.NEF", "new.NEF"])
        try library.edit(try fixture.photos().map(\.id), SidecarEdit(rating: 3))
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("new.NEF").rating, 3)
    }

    /// The databases are not updated in the same transaction.
    func testExitBeforeCatalogIsUpdated() async throws {
        try fixture.write("a.NEF")
        try fixture.write("a.JPG")
        try fixture.write("kept.NEF") { $0.seed = 2 }
        try await addDisk()
        let original = try photo("a.NEF")
        let kept = try photo("kept.NEF")
        try library.setTag([original.id], name: "n", value: .number(1))
        library.stop()

        let hashes = try XCTUnwrap(ImageFile(url: fixture.disk.appendingPathComponent("a.NEF"))).hashes()
        try move("a.NEF", "sub/b.NEF")
        try library.userStore.markMissing(id: original.id)
        try library.userStore.markMissing(id: kept.id)
        let id = try library.userStore.fileID(at: FileLocation(volume: "disk", path: "sub/b.NEF"))
        XCTAssertEqual(try library.userStore.identify(id: id, imageHash: hashes.image), original.id)

        try fixture.reopen()
        try library.start()
        await library.waitUntilIdle()
        XCTAssertEqual(try fixture.names(), ["a.JPG", "b.NEF", "kept.NEF"])
        XCTAssertEqual(try photo("b.NEF").id, original.id)
        XCTAssertEqual(try library.userStore.tags(of: original.id), ["n": .number(1)])
        try library.edit([original.id, kept.id], SidecarEdit(rating: 3))
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("sub/b.NEF").rating, 3)
        XCTAssertEqual(try sidecar("kept.NEF").rating, 3)
    }

    // MARK: Temporary errors

    /// Moves the file to the disk after it becomes unreadable, so that the watcher can't read the content.
    private func putUnreadable(_ name: String, _ write: (URL) throws -> Void) throws {
        let url = fixture.root.appendingPathComponent(name)
        try write(url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertEqual(rename(url.path, fixture.disk.appendingPathComponent(name).path), 0)
    }

    private func makeReadable(_ name: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.disk.appendingPathComponent(name).path)
    }

    func testUnreadableSidecarIsReadAgain() async throws {
        try fixture.write("a.NEF")
        try Sidecar.write([SidecarEdit(rating: 5)], to: fixture.disk.appendingPathComponent("a.NEF.xmp"))
        try await addDisk()
        try putUnreadable("a.NEF.xmp") { try Sidecar.write([SidecarEdit(rating: 4)], to: $0) }
        try putUnreadable("b.NEF.xmp") { try Sidecar.write([SidecarEdit(rating: 3)], to: $0) }
        try fixture.write("b.NEF") { $0.seed = 2 }
        try await fixture.index()
        XCTAssertEqual(try fixture.photos().map(\.values.rating), [5, 0])
        try makeReadable("a.NEF.xmp")
        try makeReadable("b.NEF.xmp")
        try await fixture.index()
        XCTAssertEqual(try fixture.photos().map(\.values.rating), [4, 3])
    }

    func testUnreadableImageIsReadAgain() async throws {
        let names = ["a.NEF", "b.JPG", "c.HIF"]
        for name in names {
            try fixture.write(name)
        }
        try await addDisk()
        let originals = try fixture.photos()
        var changed = PhotoFixture()
        changed.seed = 9
        changed.color = [0, 0, 1]
        changed.iso = 6400
        for name in names {
            try putUnreadable(name) { try changed.write(to: $0) }
            try putUnreadable("new-" + name) { try PhotoFixture().write(to: $0) }
        }
        try await fixture.index()
        XCTAssertEqual(try fixture.photos().prefix(3), originals[...])
        XCTAssertEqual(try fixture.photos().map(\.name), names + names.map { "new-" + $0 })
        for name in names {
            try makeReadable(name)
            try makeReadable("new-" + name)
        }
        try await fixture.index()
        XCTAssertEqual(try fixture.photos().map(\.metadata.iso), [6400, 6400, 6400] + originals.map(\.metadata.iso))
        for photo in try fixture.photos() {
            XCTAssertGreaterThan(photo.metadata.width, 0, photo.name)
            XCTAssertNotNil(library.thumbnails.image(for: try XCTUnwrap(photo.contentHash, photo.name), size: .small), photo.name)
        }
        XCTAssertNotEqual(try photo("a.NEF").contentHash, originals[0].contentHash)
    }

    func testThumbnailIsStoredAgain() async throws {
        let directory = fixture.libraryDirectory.appendingPathComponent("thumbnails")
        try Data().write(to: directory)
        try fixture.write("a.NEF") { $0.coordinate = Coordinate(latitude: 35.0, longitude: 135.77) }
        try await addDisk()
        XCTAssertNil(try photo("a.NEF").contentHash)
        XCTAssertNotNil(try photo("a.NEF").place)
        try FileManager.default.removeItem(at: directory)
        try await fixture.index()
        XCTAssertNotNil(library.thumbnails.image(for: try XCTUnwrap(try photo("a.NEF").contentHash), size: .small))
    }

    // MARK: Editing

    func testEditIsWrittenToSidecar() async throws {
        try fixture.write("a.NEF")
        try fixture.write("a.JPG")
        try fixture.write("b.JPG") { $0.color = [1, 0, 0] }
        try await addDisk()
        let raw = try Data(contentsOf: fixture.disk.appendingPathComponent("a.NEF"))
        let ids = try fixture.photos().map(\.id)
        try library.edit(ids, SidecarEdit(rating: 3, label: .set("Red"), addedKeywords: ["旅行|京都"]))
        // The change is visible before it is written.
        XCTAssertEqual(try fixture.photos().map(\.values.rating), [3, 3])
        await library.waitUntilIdle()

        for path in ["a.NEF", "b.JPG"] {
            let values = try sidecar(path)
            XCTAssertEqual(values.rating, 3)
            XCTAssertEqual(values.label, "Red")
            XCTAssertEqual(values.hierarchicalKeywords, ["旅行|京都"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.disk.appendingPathComponent("a.JPG.xmp").path))
        XCTAssertEqual(try Data(contentsOf: fixture.disk.appendingPathComponent("a.NEF")), raw)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 0)
        XCTAssertEqual(try fixture.names { $0.facets[.keyword] = ["旅行|京都"] }, ["a.NEF", "b.JPG"])
    }

    func testApplyReturnsRestoringChange() async throws {
        for (index, name) in ["a.NEF", "b.NEF", "c.NEF"].enumerated() {
            try fixture.write(name) { $0.seed = UInt8(index) }
        }
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        try library.edit([ids[0]], SidecarEdit(rating: 2, label: .set("Red"), addedKeywords: ["海"]))
        try library.edit([ids[1]], SidecarEdit(rating: 3))
        let before = try fixture.photos().map(\.values)

        let undo = try library.apply(.values([SidecarEdit(rating: 3, addedKeywords: ["海"]): ids]))
        let after = try fixture.photos().map(\.values)
        XCTAssertEqual(after.map(\.rating), [3, 3, 3])
        let redo = try library.apply(undo)
        XCTAssertEqual(try fixture.photos().map(\.values), before)
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("a.NEF"), before[0])
        try library.apply(redo)
        XCTAssertEqual(try fixture.photos().map(\.values), after)
        XCTAssertTrue(try library.apply(.values([SidecarEdit(rating: 3): ids])).isEmpty)
    }

    func testApplyReturnsRestoringChangeOfTags() async throws {
        for (index, name) in ["a.NEF", "b.NEF", "c.NEF"].enumerated() {
            try fixture.write(name) { $0.seed = UInt8(index) }
        }
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        func tags() throws -> [TagValue?] {
            try ids.map { try library.userStore.tags(of: $0)["n"] }
        }
        try library.setTag([ids[0]], name: "n", value: .number(1))
        try library.setTag([ids[1]], name: "n", value: .text("x"))

        let undo = try library.apply(.tag(name: "n", values: [.number(5): ids]))
        XCTAssertEqual(try tags(), [.number(5), .number(5), .number(5)])
        let redo = try library.apply(undo)
        XCTAssertEqual(try tags(), [.number(1), .text("x"), nil])
        try library.apply(redo)
        XCTAssertEqual(try tags(), [.number(5), .number(5), .number(5)])
        XCTAssertTrue(try library.apply(.tag(name: "n", values: [.number(5): ids])).isEmpty)
    }

    /// The ID disappears when the file turns out to be the moved file.
    func testApplySkipsUnknownPhotos() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let id = try photo("a.NEF").id
        try library.edit([id, 999], SidecarEdit(rating: 3))
        try library.setTag([id, 999], name: "n", value: .number(1))
        XCTAssertEqual(try photo("a.NEF").values.rating, 3)
        XCTAssertEqual(try library.userStore.tags(of: id), ["n": .number(1)])
    }

    func testApplySkipsPhotosOfRemovedFolder() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let undo = try library.apply(.values([SidecarEdit(rating: 4): [try photo("a.NEF").id]]))
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("a.NEF").rating, 4)

        try library.removeFolder(try XCTUnwrap(try library.userStore.folders().first))
        XCTAssertTrue(try library.apply(undo).isEmpty)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 0)
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("a.NEF").rating, 4)
    }

    func testStopWhileWritingSidecars() async throws {
        for index in 0..<100 {
            try fixture.write("\(index).NEF") { $0.iso = 100 + index }
        }
        try await addDisk()
        try library.edit(try fixture.photos().map(\.id), SidecarEdit(rating: 3))
        let sidecars = { [disk = fixture.disk] in
            try FileManager.default.contentsOfDirectory(atPath: disk.path).filter { !$0.hasSuffix(".NEF") }.sorted()
        }
        while try sidecars().isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        library.stop(waitsForBatch: false)
        let written = try sidecars()
        XCTAssertLessThan(written.count, 100)
        XCTAssertEqual(written.filter { !$0.hasSuffix(".xmp") }, [])

        try fixture.reopen()
        XCTAssertEqual(try sidecars(), written)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 100 - written.count)
        try library.start()
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecars().count, 100)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 0)
    }

    func testEditWhileCatalogIsUpdatedAfterWriting() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let id = try photo("a.NEF").id
        try library.catalog.transaction {
            try library.edit([id], SidecarEdit(rating: 4))
            let deadline = Date().addingTimeInterval(20)
            while try library.userStore.pendingWriteCount() > 0, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            Thread.sleep(forTimeInterval: 0.1)
            try library.edit([id], SidecarEdit(rating: 1))
            library.stop(waitsForBatch: false)
        }
        await library.waitUntilIdle()
        XCTAssertEqual(try sidecar("a.NEF").rating, 4)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 1)
        XCTAssertEqual(try photo("a.NEF").values.rating, 1)
    }

    func testExternalChangeOfSidecarWins() async throws {
        try fixture.write("a.NEF")
        try await addDisk()
        let id = try photo("a.NEF").id
        try library.edit([id], SidecarEdit(rating: 3))
        await library.waitUntilIdle()

        try Sidecar.write([SidecarEdit(rating: 1, addedKeywords: ["外部"])], to: fixture.disk.appendingPathComponent("a.NEF.xmp"))
        try await fixture.index()
        XCTAssertEqual(try photo("a.NEF").values.rating, 1)
        XCTAssertEqual(try fixture.names { $0.text = "外部" }, ["a.NEF"])

        try FileManager.default.removeItem(at: fixture.disk.appendingPathComponent("a.NEF.xmp"))
        try await fixture.index()
        XCTAssertEqual(try photo("a.NEF").values, SidecarValues())
    }

    func testEditWhileExternalChangeOfSidecarIsStored() async throws {
        // Reading them takes enough time to begin the transaction before they are stored.
        for index in 0..<200 {
            try fixture.write("\(index).NEF") { $0.iso = 100 + index }
        }
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        try fixture.reopen()
        for index in 0..<200 {
            try Sidecar.write([SidecarEdit(rating: 4)], to: fixture.disk.appendingPathComponent("\(index).NEF.xmp"))
        }

        let events = library.events()
        try library.start()
        for await event in events {
            if case .progress(.working(.importing, _, _)) = event { break }
        }
        try library.catalog.transaction {
            Thread.sleep(forTimeInterval: 0.5)
            try library.edit(ids, SidecarEdit(rating: 1))
            library.stop(waitsForBatch: false)
        }
        await library.waitUntilIdle()
        XCTAssertEqual(Set(try fixture.photos().map(\.values.rating)), [1])
    }

    func testBrokenSidecarIsNotOverwritten() async throws {
        try fixture.write("a.NEF")
        let url = fixture.disk.appendingPathComponent("a.NEF.xmp")
        try Data("broken".utf8).write(to: url)
        try await addDisk()
        try library.edit([try photo("a.NEF").id], SidecarEdit(rating: 3))
        await library.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: url), Data("broken".utf8))
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 1)
    }

    // MARK: Uploads

    private func recordUpload(_ path: String) throws {
        let file = try XCTUnwrap(ImageFile(url: fixture.disk.appendingPathComponent(path)))
        try library.recordUpload(imageHash: try file.hashes().image, mediaItemID: path)
    }

    func testUploadedPhotos() async throws {
        try fixture.write("pair.NEF")
        try fixture.write("pair.JPG") { ($0.dateTime, $0.color) = (nil, [1, 0, 0]) }
        try fixture.write("single.JPG") { $0.dateTime = "2026:01:01 00:00:00" }
        try fixture.write("raw.NEF") { $0.seed = 2 }
        try fixture.write("phone.HEIC")
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        let jpegs = try library.catalog.jpegs(of: ids)
        XCTAssertEqual(jpegs.map(\.location.path), ["single.JPG", "pair.JPG"], "they are in the order of the time")
        XCTAssertEqual(jpegs.map(\.photoID), [try photo("single.JPG").id, try photo("pair.NEF").id])
        XCTAssertEqual(jpegs[1].capturedAt, try photo("pair.NEF").metadata.capturedAt, "the time of the RAW file is used")
        XCTAssertEqual(try library.catalog.jpegs(of: [try photo("raw.NEF").id]), [])
        XCTAssertEqual(try fixture.photos().filter(\.isUploaded), [])

        try recordUpload("pair.JPG")
        try recordUpload("single.JPG")
        XCTAssertEqual(try fixture.photos().filter(\.isUploaded).map(\.name), ["pair.NEF", "single.JPG"])
        XCTAssertEqual(try library.catalog.jpegs(of: ids).map(\.isUploaded), [true, true])

        try move("single.JPG", "moved/single.JPG")
        try fixture.write("pair.JPG") { $0.color = [0, 1, 0] }
        try await fixture.index()
        try fixture.reopen(deletingCatalog: true)
        try await fixture.index()
        XCTAssertEqual(try fixture.photos().filter(\.isUploaded).map(\.name), ["single.JPG"], "the photo which was developed again isn't uploaded")
    }

    // MARK: Offline

    func testOfflineVolume() async throws {
        try fixture.write("a.NEF") { $0.iso = 800 }
        try await addDisk()
        fixture.volumes.unmount("disk")
        try await fixture.index()

        let photo = try photo("a.NEF")
        XCTAssertNil(library.url(of: photo))
        XCTAssertEqual(try fixture.names { $0.ranges[.iso] = Bounds(min: 800, max: 800) }, ["a.NEF"])
        XCTAssertNotNil(library.thumbnails.image(for: try XCTUnwrap(photo.contentHash), size: .large))

        try library.edit([photo.id], SidecarEdit(rating: 5))
        try library.edit([photo.id], SidecarEdit(addedKeywords: ["海"]))
        await library.waitUntilIdle()
        XCTAssertEqual(try self.photo("a.NEF").values.rating, 5)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.disk.appendingPathComponent("a.NEF.xmp").path))

        // The other tool changes the sidecar while the volume is not connected to this machine.
        try Sidecar.write([SidecarEdit(rating: 1, label: .set("Blue"))], to: fixture.disk.appendingPathComponent("a.NEF.xmp"))
        try fixture.reopen()
        fixture.volumes.mount("disk", at: fixture.disk)
        try library.start()
        await library.waitUntilIdle()
        let values = try sidecar("a.NEF")
        XCTAssertEqual(values.rating, 5)
        XCTAssertEqual(values.label, "Blue")
        XCTAssertEqual(values.keywords, ["海"])
        XCTAssertEqual(try self.photo("a.NEF").values, values)
        XCTAssertEqual(try library.userStore.pendingWriteCount(), 0)
    }

    func testURLsOfPhotos() async throws {
        try fixture.write("a/1.NEF")
        try fixture.write("b/2.NEF") { $0.seed = 2 }
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        XCTAssertEqual(try library.urls(of: ids.reversed()), try fixture.photos().sorted { $0.id < $1.id }.map { try XCTUnwrap(library.url(of: $0)) })
        XCTAssertEqual(try library.urls(of: [ids[1], 999]).map(\.lastPathComponent), ["2.NEF"])
        XCTAssertEqual(try library.urls(of: []), [])
        XCTAssertTrue(try library.hasOnlinePhoto(ids))
        XCTAssertFalse(try library.hasOnlinePhoto([]))
        fixture.volumes.unmount("disk")
        XCTAssertEqual(try library.urls(of: ids), [])
        XCTAssertFalse(try library.hasOnlinePhoto(ids))
    }

    // MARK: Search

    private func indexForSearch() async throws {
        try fixture.write("wide.NEF") {
            $0.focalLength = 24
            $0.dateTime = "2026:01:01 06:30:00"
            $0.lensModel = "NIKKOR Z 24-70mm f/2.8 S"
            $0.coordinate = Coordinate(latitude: 35.0, longitude: 135.77)
            $0.gpsDate = "2025:12:31"
            $0.gpsTime = "21:30:10"
        }
        try fixture.write("tele.NEF") {
            $0.seed = 2
            $0.focalLength = 600
            $0.shutterSpeed = 1.0 / 30
            $0.dateTime = "2026:06:01 18:30:00"
            $0.lensModel = "NIKKOR Z 600mm f/4 TC VR S"
            $0.coordinate = Coordinate(latitude: 43.06, longitude: 141.35)
            $0.gpsDate = "2026:06:01"
            $0.gpsTime = "09:20:00"
        }
        try fixture.write("night.JPG") {
            $0.color = [0, 0, 0]
            $0.iso = 12800
            $0.model = "NIKON Z 8"
            $0.dateTime = "2025:06:01 23:30:00"
            $0.coordinate = Coordinate(latitude: -17.8, longitude: 179.5)
        }
        try fixture.write("nowhere.JPG") {
            $0.color = [1, 1, 0]
            $0.dateTime = "2024:06:01 01:00:00"
        }
        try await addDisk()
    }

    func testRangeSearch() async throws {
        try await indexForSearch()
        XCTAssertEqual(try fixture.names { $0.ranges[.focalLength] = Bounds(min: 400) }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.ranges[.shutterSpeed] = Bounds(min: 1.0 / 30, max: 1.0 / 30) }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.ranges[.iso] = Bounds(min: 6400) }, ["night.JPG"])
        XCTAssertEqual(try fixture.names { $0.ranges[.timeOfDay] = Bounds(min: 22 * 60, max: 7 * 60) }, ["night.JPG", "nowhere.JPG", "wide.NEF"])
        // From 2026-01-01
        XCTAssertEqual(try fixture.names { $0.ranges[.capturedAt] = Bounds(min: 1_767_225_600) }, ["tele.NEF", "wide.NEF"])
        XCTAssertEqual(
            try fixture.names {
                $0.ranges[.capturedAt] = Bounds(min: 1_767_225_600)
                $0.ranges[.focalLength] = Bounds(max: 50)
            }, ["wide.NEF"])
    }

    func testSunSearch() async throws {
        try await indexForSearch()
        // The sun sets at 19:07 in Sapporo on June 1st.
        XCTAssertEqual(
            try fixture.names {
                $0.ranges[.sunAltitude] = Bounds(min: 0, max: 10)
                $0.ranges[.sunAzimuth] = Bounds(min: 260, max: 320)
            }, ["tele.NEF"])
    }

    func testValueFilter() {
        let filters: [(filter: ValueFilter, other: ValueFilter)] = [
            (.range(.iso, Bounds(min: 400, max: 400)), .range(.iso, Bounds(min: 800))),
            (.facet(.body, "NIKON Z 9"), .facet(.body, "NIKON Z 8")),
            (.tag(.init(name: "a", kind: .number, bounds: Bounds(min: 1))), .tag(.init(name: "a", kind: .number, bounds: Bounds(min: 2)))),
        ]
        for (filter, other) in filters {
            var query = SearchQuery()
            query.text = "sea"
            let original = query
            query.toggle(other)
            query.toggle(filter)
            XCTAssertTrue(query.contains(filter), "\(filter)")
            XCTAssertFalse(query.contains(other), "\(filter) is added to the condition of the same item")
            query.toggle(filter)
            XCTAssertEqual(query, original, "\(filter)")
        }

        var query = SearchQuery()
        query.text = "sea"
        query.toggle(.text("日本 京都府"))
        XCTAssertEqual(query.text, "sea 日本 京都府")
        XCTAssertTrue(query.contains(.text("日本 京都府")))
        query.toggle(.text("日本 京都府"))
        XCTAssertEqual(query.text, "sea")
    }

    func testTextSearch() async throws {
        try await indexForSearch()
        let id = try photo("wide.NEF").id
        try library.edit([id], SidecarEdit(addedKeywords: ["旅行|東寺", "Night View"]))
        XCTAssertEqual(try fixture.names { $0.text = "京都" }, ["wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "寺" }, ["wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "行寺" }, [])
        XCTAssertEqual(try fixture.names { $0.text = "札幌" }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "NIGHT" }, ["night.JPG", "wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "wide 日本" }, ["wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "n" }, ["night.JPG", "nowhere.JPG", "tele.NEF", "wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.text = "\"' OR *" }, [])
    }

    func testPlaceIsClearedWithPosition() async throws {
        try fixture.write("a.NEF") { $0.coordinate = Coordinate(latitude: 35.0, longitude: 135.77) }
        try await addDisk()
        XCTAssertEqual(try fixture.names { $0.text = "京都" }, ["a.NEF"])
        XCTAssertNotNil(try photo("a.NEF").sunAzimuth)

        try fixture.write("a.NEF") { $0.seed = 9 }
        try await fixture.index()
        XCTAssertNil(try photo("a.NEF").place)
        XCTAssertNil(try photo("a.NEF").sunAzimuth)
        XCTAssertEqual(try fixture.names { $0.text = "京都" }, [])
        XCTAssertEqual(try fixture.names { $0.text = "a.nef" }, ["a.NEF"])
    }

    func testFacets() async throws {
        try await indexForSearch()
        let ids = try fixture.photos().map(\.id)
        try library.edit([ids[0]], SidecarEdit(rating: 5, label: .set("Red")))
        var query = SearchQuery()
        XCTAssertEqual(
            try library.catalog.values(of: .body, in: query), [FacetValue(value: "NIKON Z 9", count: 3), FacetValue(value: "NIKON Z 8", count: 1)])
        XCTAssertEqual(try library.catalog.values(of: .rating, in: query), [FacetValue(value: "5", count: 1), FacetValue(value: "0", count: 3)])
        XCTAssertEqual(try library.catalog.values(of: .label, in: query), [FacetValue(value: "Red", count: 1)])

        query.facets[.body] = ["NIKON Z 8"]
        XCTAssertEqual(try fixture.photos(query).map(\.name), ["night.JPG"])
        // The other choices of the same facet are still counted.
        XCTAssertEqual(try library.catalog.values(of: .body, in: query).count, 2)
        XCTAssertEqual(try library.catalog.values(of: .lens, in: query), [])
        query.facets[.rating] = ["0"]
        XCTAssertEqual(try fixture.photos(query), [])
    }

    func testHierarchicalKeywords() async throws {
        try await indexForSearch()
        for (name, keywords) in [
            ("wide.NEF", ["旅行|京都|東寺", "旅行|京都|清水寺", "夜景"]), ("tele.NEF", ["旅行|札幌", "京都"]), ("night.JPG", ["旅行"]), ("nowhere.JPG", ["旅行記", "a||b"]),
        ] {
            try library.edit([try photo(name).id], SidecarEdit(addedKeywords: keywords))
        }
        for (keyword, names) in [
            ("旅行", ["night.JPG", "tele.NEF", "wide.NEF"]), ("旅行|京都", ["wide.NEF"]), ("旅行|京都|東寺", ["wide.NEF"]), ("旅行|札幌", ["tele.NEF"]),
            ("京都", ["tele.NEF"]), ("旅", []), ("a", ["nowhere.JPG"]),
        ] {
            XCTAssertEqual(try fixture.names { $0.facets[.keyword] = [keyword] }, names, keyword)
        }
        XCTAssertEqual(try fixture.names { $0.facets[.keyword] = ["旅行|京都", "旅行記"] }, ["nowhere.JPG", "wide.NEF"])

        // The photo which has some keywords under the same parent is counted once.
        var query = SearchQuery()
        XCTAssertEqual(
            try library.catalog.values(of: .keyword, in: query),
            [
                ("旅行", 3), ("a", 1), ("a||b", 1), ("京都", 1), ("夜景", 1), ("旅行|京都", 1), ("旅行|京都|東寺", 1), ("旅行|京都|清水寺", 1), ("旅行|札幌", 1), ("旅行記", 1),
            ].map { FacetValue(value: $0.0, count: $0.1) })
        query.text = "tele"
        XCTAssertEqual(
            try library.catalog.values(of: .keyword, in: query),
            [("京都", 1), ("旅行", 1), ("旅行|札幌", 1)].map { FacetValue(value: $0.0, count: $0.1) })

        let keywords = (0..<400).map { "p\($0 / 16)|c\($0)|leaf\($0)" }
        try library.edit([try photo("night.JPG").id], SidecarEdit(addedKeywords: keywords))
        query.text = "night"
        XCTAssertEqual(Set(keywords).subtracting(try library.catalog.values(of: .keyword, in: query).map(\.value)), [], "the keywords are missing")
    }

    func testCommonValues() async throws {
        for (index, name) in ["a.NEF", "b.NEF", "c.NEF"].enumerated() {
            try fixture.write(name) { $0.seed = UInt8(index) }
        }
        try await addDisk()
        let ids = try fixture.photos().map(\.id)
        func common(_ ids: [Int64]) throws -> (Int?, String?, [String]) {
            let values = try library.catalog.commonValues(of: ids)
            return (values.rating, values.label, values.keywords)
        }
        XCTAssertTrue(try common(ids) == (0, nil, []))
        try library.edit(ids, SidecarEdit(rating: 3, label: .set("Red"), addedKeywords: ["海", "旅行|京都", "朝"]))
        XCTAssertTrue(try common(ids) == (3, "Red", ["旅行|京都", "海", "朝"]))
        try library.edit([ids[1]], SidecarEdit(rating: 5, label: .clear, removedKeywords: ["海"]))
        XCTAssertTrue(try common(ids) == (nil, nil, ["旅行|京都", "朝"]))
        XCTAssertTrue(try common([ids[1]]) == (5, nil, ["旅行|京都", "朝"]))
        try library.edit([ids[1]], SidecarEdit(label: .set("Blue")))
        XCTAssertTrue(try common(ids) == (nil, nil, ["旅行|京都", "朝"]))
        XCTAssertTrue(try common([ids[0], ids[2], 999]) == (3, "Red", ["旅行|京都", "海", "朝"]))
        XCTAssertTrue(try common([]) == (nil, nil, []))

        func different(_ ids: [Int64]) throws -> (Bool, Bool) {
            let values = try library.catalog.commonValues(of: ids)
            return (values.hasDifferentRatings, values.hasDifferentLabels)
        }
        XCTAssertTrue(try different(ids) == (true, true))
        XCTAssertTrue(try different([ids[0], ids[2]]) == (false, false))
        XCTAssertTrue(try different([ids[1]]) == (false, false))
        XCTAssertTrue(try different([]) == (false, false))
        // Only some of the photos have the label.
        try library.edit(ids, SidecarEdit(rating: 0, label: .clear))
        XCTAssertTrue(try different(ids) == (false, false))
        try library.edit([ids[0]], SidecarEdit(label: .set("Red")))
        XCTAssertTrue(try different(ids) == (false, true))
    }

    func testLocationSearch() async throws {
        try await indexForSearch()
        XCTAssertEqual(try fixture.names { $0.location = .missing }, ["nowhere.JPG"])
        XCTAssertEqual(try fixture.names { $0.location = .located }, ["night.JPG", "tele.NEF", "wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.location = .inaccurate }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.location = .accurate }, ["night.JPG", "wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.region = Region(south: 34, north: 36, west: 135, east: 136) }, ["wide.NEF"])
        // The region crosses the antimeridian.
        XCTAssertEqual(try fixture.names { $0.region = Region(south: -20, north: -10, west: 170, east: -170) }, ["night.JPG"])
    }

    func testMapCells() async throws {
        try await indexForSearch()
        let world = Region(south: -90, north: 90, west: -180, east: 180)
        XCTAssertEqual(try library.catalog.mapCells(SearchQuery(), region: world, cellSize: 1).map(\.count), [1, 1, 1])
        XCTAssertEqual(try library.catalog.mapCells(SearchQuery(), region: world, cellSize: 90).map(\.count).sorted(), [1, 2])
        var query = SearchQuery()
        query.region = Region(south: 30, north: 40, west: 130, east: 140)
        XCTAssertEqual(try library.catalog.mapCells(query, region: world, cellSize: 90).map(\.count), [1])
        for cell in try library.catalog.mapCells(SearchQuery(), region: world, cellSize: 90) {
            query.region = cell.region
            XCTAssertEqual(try library.catalog.count(query), cell.count)
        }
        let bounds = try XCTUnwrap(try library.catalog.boundingRegion(SearchQuery()))
        XCTAssertEqual(bounds.south, -17.8, accuracy: 0.001)
        XCTAssertEqual(bounds.north, 43.06, accuracy: 0.001)
        query.region = Region(south: 0, north: 1, west: 0, east: 1)
        XCTAssertNil(try library.catalog.boundingRegion(query))
    }

    func testTagSearch() async throws {
        try await indexForSearch()
        let photos = Dictionary(uniqueKeysWithValues: try fixture.photos().map { ($0.name, $0.id) })
        try library.setTag([photos["wide.NEF"]!], name: "点数", value: .number(80))
        try library.setTag([photos["tele.NEF"]!], name: "点数", value: .number(9))
        try library.setTag([photos["tele.NEF"]!], name: "展示", value: .text("Tokyo 2026"))
        try library.setTag([photos["night.JPG"]!], name: "展示日", value: .date(1_767_225_600))
        XCTAssertEqual(try fixture.names { $0.tags = [.init(name: "点数", kind: .number, bounds: Bounds(min: 10))] }, ["wide.NEF"])
        XCTAssertEqual(try fixture.names { $0.tags = [.init(name: "展示", kind: .text, text: "tokyo")] }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.tags = [.init(name: "展示", kind: .text, text: "Tokyo", isExact: true)] }, [])
        XCTAssertEqual(try fixture.names { $0.tags = [.init(name: "展示", kind: .text, text: "Tokyo 2026", isExact: true)] }, ["tele.NEF"])
        XCTAssertEqual(try fixture.names { $0.tags = [.init(name: "展示日", kind: .date, bounds: Bounds(max: 1_767_225_600))] }, ["night.JPG"])
        XCTAssertEqual(try fixture.names { $0.facets[.tag] = ["点数"] }, ["tele.NEF", "wide.NEF"])
        try library.setTag([photos["wide.NEF"]!], name: "点数", value: nil)
        XCTAssertEqual(try fixture.names { $0.facets[.tag] = ["点数"] }, ["tele.NEF"])
        XCTAssertEqual(try library.userStore.tagNames().map(\.name), ["展示", "展示日", "点数"])
    }

    func testTagNameIsNormalized() async throws {
        try await indexForSearch()
        let id = try photo("wide.NEF").id
        let (composed, decomposed) = ("\u{304C}", "\u{304B}\u{3099}")
        try library.setTag([id], name: decomposed, value: .number(1))
        try library.setTag([id], name: composed, value: .number(2))
        XCTAssertEqual(try library.userStore.tagNames().count, 1)
        XCTAssertEqual(try library.userStore.tags(of: id), [composed: .number(2)])
        for name in [composed, decomposed] {
            XCTAssertEqual(try fixture.names { $0.tags = [.init(name: name, kind: .number)] }, ["wide.NEF"])
            XCTAssertEqual(try fixture.names { $0.facets[.tag] = [name] }, ["wide.NEF"])
        }
        try library.setTag([id], name: decomposed, value: nil)
        XCTAssertEqual(try library.userStore.tags(of: id), [:])
    }

    func testSort() async throws {
        try await indexForSearch()
        func names(_ key: PhotoOrder.Key, ascending: Bool) throws -> [String] {
            try fixture.photos(order: PhotoOrder(key: key, ascending: ascending)).map(\.name)
        }
        XCTAssertEqual(try names(.capturedAt, ascending: true), ["nowhere.JPG", "night.JPG", "wide.NEF", "tele.NEF"])
        XCTAssertEqual(try names(.capturedAt, ascending: false), ["tele.NEF", "wide.NEF", "night.JPG", "nowhere.JPG"])
        XCTAssertEqual(try names(.focalLength, ascending: false).first, "tele.NEF")
        // The photos without the lens are at the end in the both directions.
        XCTAssertEqual(try names(.lens, ascending: true).prefix(2), ["wide.NEF", "tele.NEF"])
        XCTAssertEqual(try names(.lens, ascending: false).prefix(2), ["tele.NEF", "wide.NEF"])
    }

    func testGroups() async throws {
        try await indexForSearch()
        try fixture.write("undated.JPG") {
            $0.color = [0, 1, 1]
            $0.dateTime = nil
        }
        try fixture.write("month-end.JPG") {
            $0.color = [0, 0, 1]
            $0.dateTime = "2026:01:31 23:59:59"
        }
        try await fixture.index()
        func groups(_ key: PhotoOrder.Key, ascending: Bool) throws -> [String] {
            try library.catalog.groups(SearchQuery(), order: PhotoOrder(key: key, ascending: ascending)).map { group in
                "\(group.value ?? "nil"): \(try library.catalog.photos(group.ids).map(\.name).joined(separator: " "))"
            }
        }
        XCTAssertEqual(
            try groups(.capturedAt, ascending: false),
            ["2026/06: tele.NEF", "2026/01: month-end.JPG wide.NEF", "2025/06: night.JPG", "2024/06: nowhere.JPG", "nil: undated.JPG"])
        XCTAssertEqual(
            try groups(.capturedAt, ascending: true),
            ["2024/06: nowhere.JPG", "2025/06: night.JPG", "2026/01: wide.NEF month-end.JPG", "2026/06: tele.NEF", "nil: undated.JPG"])
        XCTAssertEqual(try groups(.body, ascending: true).map { $0.prefix(11) }, ["NIKON Z 8: ", "NIKON Z 9: "])
        XCTAssertEqual(try groups(.lens, ascending: true).prefix(2), ["NIKKOR Z 24-70mm f/2.8 S: wide.NEF", "NIKKOR Z 600mm f/4 TC VR S: tele.NEF"])
        for key in PhotoOrder.Key.allCases {
            for ascending in [true, false] {
                let order = PhotoOrder(key: key, ascending: ascending)
                let groups = try library.catalog.groups(SearchQuery(), order: order)
                XCTAssertEqual(groups.flatMap(\.ids), try library.catalog.search(SearchQuery(), order: order), key.rawValue)
                XCTAssertEqual(Set(groups.map(\.value)).count, groups.count, key.rawValue)
            }
        }
        // Almost every photo has the different value.
        XCTAssertEqual(PhotoOrder.Key.allCases.filter { !$0.isGroupable }, [.fileName, .sunAltitude])
        var query = SearchQuery()
        query.text = "nothing"
        XCTAssertEqual(try library.catalog.groups(query, order: PhotoOrder()), [])
    }

    func testHistogram() async throws {
        try await indexForSearch()
        XCTAssertEqual(
            try library.catalog.histogram(of: .focalLength, in: SearchQuery()),
            [HistogramBin(label: "24", count: 1), HistogramBin(label: "50", count: 2), HistogramBin(label: "600", count: 1)])
        XCTAssertEqual(try library.catalog.histogram(of: .shutterSpeed, in: SearchQuery()).map(\.label), ["1/250", "1/30"])
        XCTAssertEqual(try library.catalog.histogram(of: .capturedAt, in: SearchQuery()).map(\.label), ["2024", "2025", "2026"])
        for field in SearchQuery.Field.allCases {
            XCTAssertFalse(try library.catalog.histogram(of: field, in: SearchQuery()).isEmpty, field.rawValue)
        }
    }

    func testMonths() async throws {
        try await indexForSearch()
        try fixture.write("undated.JPG") {
            $0.color = [0, 1, 1]
            $0.dateTime = nil
        }
        try fixture.write("month-end.JPG") {
            $0.color = [0, 0, 1]
            $0.dateTime = "2026:01:31 23:59:59"
        }
        try await fixture.index()
        var query = SearchQuery()
        let all = [("2026/06", 1), ("2026/01", 2), ("2025/06", 1), ("2024/06", 1)].map { FacetValue(value: $0.0, count: $0.1) }
        XCTAssertEqual(try library.catalog.months(in: query), all)
        // The other months are still counted.
        query.ranges[.capturedAt] = Bounds(min: 1_767_225_600)
        XCTAssertEqual(try library.catalog.months(in: query), all)
        query.ranges[.focalLength] = Bounds(min: 400)
        XCTAssertEqual(try library.catalog.months(in: query), [FacetValue(value: "2026/06", count: 1)])
    }

    func testSmartAlbum() async throws {
        try await indexForSearch()
        var query = SearchQuery()
        query.text = "wide"
        query.ranges = [.focalLength: Bounds(max: 100), .iso: Bounds(min: 100)]
        query.facets = [.body: ["NIKON Z 9"]]
        query.region = Region(south: 0, north: 90, west: 0, east: 180)
        query.tags = []
        let order = PhotoOrder(key: .rating, ascending: false)
        let id = try library.userStore.addSmartAlbum(name: "広角", query: query, order: order)
        try fixture.reopen()
        let album = try XCTUnwrap(try library.userStore.smartAlbums().first)
        XCTAssertEqual(album, SmartAlbum(id: id, name: "広角", query: query, order: order))
        XCTAssertEqual(try fixture.photos(album.query).map(\.name), ["wide.NEF"])
        try library.userStore.renameSmartAlbum(id: id, name: "wide")
        XCTAssertEqual(try library.userStore.smartAlbums().map(\.name), ["wide"])
        try library.userStore.removeSmartAlbum(id: id)
        XCTAssertEqual(try library.userStore.smartAlbums(), [])
    }

    func testQueryWithoutKeys() throws {
        func decode(_ json: String) throws -> SearchQuery {
            try JSONDecoder().decode(SearchQuery.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode("{}"), SearchQuery())
        var query = SearchQuery()
        query.text = "wide"
        query.ranges = [.iso: Bounds(min: 100)]
        XCTAssertEqual(try decode(#"{"text": "wide", "ranges": {"iso": {"min": 100}}}"#), query)
        query = SearchQuery()
        query.tags = [.init(name: "展示", kind: .text, text: "tokyo")]
        XCTAssertEqual(try decode(#"{"tags": [{"name": "展示", "kind": "text", "text": "tokyo", "bounds": {}}]}"#), query)
    }
}
