import CoreGraphics
import CryptoKit
import Foundation
import SiftGeo
import SiftImage
import SiftXMP
import os

/// The change of the metadata. The photos are grouped by the value because it may differ between the photos.
public enum MetadataChange: Sendable {
    case values([SidecarEdit: [Int64]])
    /// The tag is stored only in the database. It is removed from the photos of nil.
    case tag(name: String, values: [TagValue?: [Int64]])

    public var isEmpty: Bool {
        switch self {
        case .values(let edits): edits.isEmpty
        case .tag(_, let values): values.isEmpty
        }
    }
}

/// The photos in the registered folders and the background work to index them.
public final class Library: Sendable {
    public enum Event: Sendable, Equatable {
        /// The result of the search may be changed.
        case changed
        case progress(Progress)
        case failed(title: String, details: String)
    }

    public enum Progress: Sendable, Equatable {
        case idle
        /// The files are being listed, so that the total isn't known.
        case scanning
        case working(Work, completed: Int, total: Int)
    }

    /// The work whose files can be counted.
    public enum Work: Sendable {
        case importing
        case thumbnail
        case makerNote
        case derived
        case writing
    }

    private struct Scan: Hashable {
        let location: FileLocation
        let recursive: Bool
    }

    private struct State {
        var scans: [Scan] = []
        var needsWrite = false
        var needsStages = false
        var isRunning = false
        var isStopped = false
        var observers: [UUID: AsyncStream<Event>.Continuation] = [:]
    }

    public let userStore: UserStore
    public let catalog: Catalog
    public let thumbnails: ThumbnailStore
    public let resolver: any VolumeResolver

    private let geocoder: ReverseGeocoder?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "dev.f110.sift.library", qos: .utility)
    /// It is held while a sidecar is replaced.
    private let sidecarLock = NSLock()
    private let watcher = OSAllocatedUnfairLock<Watcher?>(uncheckedState: nil)
    private let logger = Logger(subsystem: "dev.f110.sift", category: "library")

    private static let batchSize = 64
    /// The window is drawn for each notification.
    private static let progressInterval = Duration.milliseconds(50)
    /// The position is not accurate when the camera couldn't fix it for this time.
    private static let positionTolerance = 60.0

    /// Opens the library whose databases are stored in the directory. The names of the places are not available without the path of the database.
    public init(directory: URL, placesPath: String?, resolver: any VolumeResolver = SystemVolumeResolver()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let userPath = directory.appendingPathComponent("user.sqlite").path
        userStore = try UserStore(path: userPath)
        catalog = try Catalog(path: directory.appendingPathComponent("catalog.sqlite").path, userPath: userPath)
        thumbnails = ThumbnailStore(directory: directory.appendingPathComponent("thumbnails"))
        geocoder = try placesPath.map { try ReverseGeocoder(path: $0) }
        self.resolver = resolver
        // The process may have exited before the catalog was updated after the user store, or the user store may have been deleted.
        for location in try catalog.removeUnidentified() {
            _ = try userStore.fileID(at: location)
        }
        watcher.withLock { $0 = Watcher { [weak self] in self?.handle($0) } }
    }

    // MARK: Lifecycle

    /// Scans all folders and starts watching them.
    public func start() throws {
        try volumesDidChange()
    }

    /// Stops the background work after the current batch. The rest is resumed by the next start.
    /// Without waiting for the batch, the process can exit at any time after this returns: no sidecar is written anymore.
    public func stop(waitsForBatch: Bool = true) {
        state.withLock { $0.isStopped = true }
        guard waitsForBatch else {
            sidecarLock.withLock {}
            return
        }
        watcher.withLock { $0 }?.watch([])
        queue.sync {}
    }

    /// Scans the folders again because the volumes were mounted or unmounted.
    public func volumesDidChange() throws {
        let folders = try userStore.folders()
        try watch(folders)
        state.withLock { state in
            state.needsWrite = true
            state.needsStages = true
        }
        schedule(folders.map { Scan(location: $0.location, recursive: true) })
        notify(.changed)
    }

    public func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let id = UUID()
            state.withLock { $0.observers[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                _ = self?.state.withLock { $0.observers.removeValue(forKey: id) }
            }
        }
    }

    /// Waits until all of the scheduled work finishes.
    public func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    // MARK: Folders

    public func addFolder(_ url: URL) throws {
        guard let location = resolver.location(of: url) else {
            throw LibraryError(description: "ボリュームを識別できません: \(url.path)")
        }
        try userStore.addFolder(location)
        try watch(try userStore.folders())
        schedule([Scan(location: location, recursive: true)])
    }

    /// Removes the photos in the folder from the catalog. The tags are kept for the case that the folder is added again.
    public func removeFolder(_ folder: Folder) throws {
        try userStore.removeFolder(id: folder.id)
        let folders = try userStore.folders()
        try watch(folders)
        try catalog.transaction {
            for (location, file) in try catalog.files(in: folder.location, recursive: true) {
                if !folders.contains(where: { $0.location.contains(location) }) {
                    try catalog.remove(id: file.id)
                }
            }
        }
        notify(.changed)
    }

    /// Returns nil when the volume is offline.
    public func url(of photo: Photo) -> URL? {
        resolver.url(of: photo.location)
    }

    /// Returns the URLs of the photos in the order of the IDs. The photos in the volumes which are offline are skipped.
    public func urls(of ids: [Int64]) throws -> [URL] {
        let locations = try catalog.locations(of: ids)
        let mountPoints = mountPoints(of: locations)
        return locations.compactMap { mountPoints[$0.volume]?.appendingPathComponent($0.path, isDirectory: false) }
    }

    /// Whether the volumes of some of the photos are mounted.
    public func hasOnlinePhoto(_ ids: [Int64]) throws -> Bool {
        try catalog.volumes(of: ids).contains { resolver.mountPoint(of: $0) != nil }
    }

    /// Returns the mount points of the volumes which are online. The volume is resolved only once because it takes time for a lot of photos.
    private func mountPoints(of locations: [FileLocation]) -> [String: URL] {
        Dictionary(uniqueKeysWithValues: Set(locations.map(\.volume)).compactMap { volume in resolver.mountPoint(of: volume).map { (volume, $0) } })
    }

    // MARK: Editing

    /// Applies the change to the photos immediately and writes the values to the sidecars in the background.
    /// The sidecars of the volumes which are offline are written when the volume is mounted.
    /// The values of the photos which are not in the catalog are not changed.
    /// Returns the change which restores the previous values.
    @discardableResult
    public func apply(_ change: MetadataChange) throws -> MetadataChange {
        let result: MetadataChange
        switch change {
        case .values(let edits):
            // The photos have to be read first because the background work applies the waiting changes to them.
            let photos = try edits.mapValues { try catalog.photos($0) }
            try userStore.enqueue(photos.mapValues { $0.map(\.id) })
            var previous: [SidecarEdit: [Int64]] = [:]
            try catalog.transaction {
                for (edit, photos) in photos {
                    for photo in photos {
                        let values = edit.apply(to: photo.values)
                        try catalog.setValues(values, of: photo.id)
                        if let edit = SidecarEdit.restoring(photo.values, from: values) {
                            previous[edit, default: []].append(photo.id)
                        }
                    }
                }
            }
            state.withLock { $0.needsWrite = true }
            schedule([])
            result = .values(previous)
        case .tag(let name, let values):
            result = .tag(name: name, values: try userStore.setTag(name, values))
        }
        notify(.changed)
        return result
    }

    public func edit(_ ids: [Int64], _ edit: SidecarEdit) throws {
        try apply(.values([edit: ids]))
    }

    /// Sets the tag to the photos. The tag is removed when the value is nil.
    public func setTag(_ ids: [Int64], name: String, value: TagValue?) throws {
        try apply(.tag(name: name, values: [value: ids]))
    }

    /// Records that the photos which have the image are in Google Photos.
    public func recordUpload(imageHash: Data, mediaItemID: String) throws {
        try userStore.addUpload(imageHash: imageHash, mediaItemID: mediaItemID)
        notify(.changed)
    }

    // MARK: Background work

    private func watch(_ folders: [Folder]) throws {
        let paths = folders.compactMap { resolver.url(of: $0.location)?.realPath.path }
        watcher.withLock { $0 }?.watch(paths)
    }

    private func handle(_ changes: Set<Watcher.Change>) {
        guard let folders = try? userStore.folders() else { return }
        let scans = changes.flatMap { change -> [Scan] in
            folders.compactMap { folder in
                guard let root = resolver.url(of: folder.location)?.realPath.path else { return nil }
                if change.path == root || root.hasPrefix(change.path + "/") {
                    return Scan(location: folder.location, recursive: change.recursive)
                }
                guard change.path.hasPrefix(root + "/") else { return nil }
                let components = change.path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
                // The enumerator only skips the directories under the one where it begins.
                var url = URL(fileURLWithPath: root)
                for component in components {
                    url.appendPathComponent(component)
                    let values = try? url.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
                    guard values?.isHidden != true, values?.isPackage != true else { return nil }
                }
                let path = join(folder.location.path, components[...])
                return Scan(location: FileLocation(volume: folder.location.volume, path: path), recursive: change.recursive)
            }
        }
        schedule(scans)
    }

    private func schedule(_ scans: [Scan]) {
        let starts = state.withLock { state in
            for scan in scans where !state.scans.contains(scan) {
                state.scans.append(scan)
            }
            guard !state.isRunning, !state.isStopped else { return false }
            state.isRunning = true
            return true
        }
        if starts {
            queue.async { self.run() }
        }
    }

    private func run() {
        enum Work {
            case scan(Scan)
            case write
            case stages
        }
        var completed: [Stage: Int] = [:]
        while true {
            let work = state.withLock { state -> Work? in
                if !state.isStopped {
                    if !state.scans.isEmpty { return .scan(state.scans.removeFirst()) }
                    if state.needsWrite {
                        state.needsWrite = false
                        return .write
                    }
                    if state.needsStages { return .stages }
                }
                state.isRunning = false
                return nil
            }
            do {
                switch work {
                case .scan(let scan):
                    notify(.progress(.scanning))
                    if try self.scan(scan) {
                        state.withLock { $0.needsStages = true }
                        notify(.changed)
                    }
                case .write:
                    if try writeSidecars() {
                        notify(.changed)
                    }
                case .stages:
                    if try processBatch(&completed) {
                        notify(.changed)
                    } else {
                        state.withLock { $0.needsStages = false }
                        try catalog.optimize()
                    }
                case nil:
                    notify(.progress(.idle))
                    return
                }
            } catch {
                logger.error("The background work failed: \(error, privacy: .public)")
                // The work is retried by the next change to avoid the infinite loop.
                state.withLock { state in
                    if case .stages = work {
                        state.needsStages = false
                    }
                }
                let title =
                    switch work {
                    case .scan: "フォルダを確認できません"
                    case .write: "サイドカーを書き込めません"
                    case .stages, nil: "写真を取り込めません"
                    }
                notify(.failed(title: title, details: error.localizedDescription))
            }
        }
    }

    private func notify(_ event: Event) {
        for observer in state.withLock({ Array($0.observers.values) }) {
            observer.yield(event)
        }
    }

    /// Notifies the progress and returns the closure to call for each finished file.
    private func counter(_ work: Work, completed: Int = 0, total: Int) -> @Sendable () -> Void {
        notify(.progress(.working(work, completed: completed, total: total)))
        let state = OSAllocatedUnfairLock(initialState: (completed: completed, notifiedAt: ContinuousClock.now))
        return { [self] in
            state.withLock { state in
                state.completed += 1
                let now = ContinuousClock.now
                guard state.completed == total || now - state.notifiedAt >= Self.progressInterval else { return }
                state.notifiedAt = now
                notify(.progress(.working(work, completed: state.completed, total: total)))
            }
        }
    }

    // MARK: Scan

    private struct FoundFile {
        var size = 0
        var modifiedAt = 0.0
    }

    /// Updates the catalog with the files in the directory. Returns whether something changes.
    private func scan(_ scan: Scan) throws -> Bool {
        guard try isRegistered(scan), let root = resolver.url(of: scan.location) else { return false }
        var photos: [FileLocation: FoundFile] = [:]
        var sidecars: [String: FoundFile] = [:]
        var unreadable: [String] = []

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !scan.recursive {
            options.insert(.skipsSubdirectoryDescendants)
        }
        if FileManager.default.fileExists(atPath: root.path) {
            let rootDepth = root.realPath.pathComponents.count
            let enumerator = FileManager.default.enumerator(at: root.realPath, includingPropertiesForKeys: Array(keys), options: options) { url, _ in
                unreadable.append(self.join(scan.location.path, url.pathComponents.dropFirst(rootDepth)))
                return true
            }
            while let url = enumerator?.nextObject() as? URL {
                let isSidecar = url.pathExtension.lowercased() == "xmp"
                guard isSidecar || ImageKind(pathExtension: url.pathExtension) != nil,
                    let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true
                else { continue }
                let path = join(scan.location.path, url.pathComponents.suffix(enumerator!.level))
                let file = FoundFile(size: values.fileSize ?? 0, modifiedAt: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
                if isSidecar {
                    sidecars[path] = file
                } else {
                    photos[FileLocation(volume: scan.location.volume, path: path)] = file
                }
            }
        }
        // The files are not removed when the volume was unmounted while scanning.
        guard resolver.mountPoint(of: scan.location.volume) != nil else { return false }

        let known = try catalog.files(in: scan.location, recursive: scan.recursive)
        var changed = try store(photos, sidecars: sidecars, known: known, scan: scan)
        let missing = known.filter { location, _ in
            photos[location] == nil && !unreadable.contains { $0.isEmpty || location.path == $0 || location.path.hasPrefix($0 + "/") }
        }
        if !missing.isEmpty {
            try remove(missing, volume: scan.location.volume)
            changed = true
        }
        return changed
    }

    private func store(_ photos: [FileLocation: FoundFile], sidecars: [String: FoundFile], known: [FileLocation: Catalog.FileState], scan: Scan) throws -> Bool {
        struct Loaded {
            var location: FileLocation
            var state: Catalog.FileState
            /// It is nil when only the sidecar was changed.
            var metadata: BasicMetadata?
            var values: SidecarValues?
            var error: String?
        }

        let targets = photos.filter { location, file in
            guard let state = known[location] else { return true }
            let sidecar = sidecars[location.path + ".xmp"]
            return state.size != file.size || state.modifiedAt != file.modifiedAt || state.sidecarSize != sidecar?.size
                || state.sidecarModifiedAt != sidecar?.modifiedAt
        }.keys.sorted { $0.path < $1.path }
        guard !targets.isEmpty, let mountPoint = resolver.mountPoint(of: scan.location.volume) else { return false }

        var changed = false
        let advance = counter(.importing, total: targets.count)
        for start in stride(from: 0, to: targets.count, by: Self.batchSize * 4) {
            guard !state.withLock({ $0.isStopped }) else { return changed }
            let loaded = concurrentMap(Array(targets[start..<min(start + Self.batchSize * 4, targets.count)])) { location -> Loaded? in
                defer { advance() }
                let url = mountPoint.appendingPathComponent(location.path)
                let file = photos[location]!
                let sidecar = sidecars[location.path + ".xmp"]
                var result = Loaded(location: location, state: known[location] ?? Catalog.FileState(id: 0, size: -1, modifiedAt: 0))
                do {
                    if result.state.size != file.size || result.state.modifiedAt != file.modifiedAt {
                        do {
                            result.metadata = try ImageFile(url: url)?.basicMetadata() ?? BasicMetadata()
                        } catch let error as ImageFormatError {
                            result.metadata = BasicMetadata()
                            result.error = "\(error)"
                        }
                        result.state.size = file.size
                        result.state.modifiedAt = file.modifiedAt
                    }
                    let data = try sidecar.map { _ in try Data(contentsOf: Sidecar.url(for: url)) }
                    let hash = data.map { Data(SHA256.hash(data: $0)) }
                    if known[location] == nil || result.state.sidecarHash != hash || result.metadata != nil {
                        do {
                            result.values = try data.map { try Sidecar(data: $0).values } ?? SidecarValues()
                        } catch {
                            result.values = SidecarValues()
                            result.error = "\(error)"
                        }
                    }
                    result.state.sidecarSize = sidecar?.size
                    result.state.sidecarModifiedAt = sidecar?.modifiedAt
                    result.state.sidecarHash = hash
                    return result
                } catch {
                    // The state isn't updated, so that the next scan reads the file again.
                    self.logger.error("The file can't be read: \(url.path, privacy: .private): \(error, privacy: .public)")
                    guard known[location] == nil else { return nil }
                    result.metadata = result.metadata ?? BasicMetadata()
                    result.values = SidecarValues()
                    result.error = "\(error)"
                    return result
                }
            }.compactMap { $0 }

            let ids = try userStore.database.transaction {
                try loaded.map { try userStore.fileID(at: $0.location) }
            }
            let isStored = try catalog.transaction {
                // The folder may have been removed while the files were read.
                guard try isRegistered(scan) else { return false }
                let hasPendingWrites = try userStore.pendingWriteCount() > 0
                var directories: Set<String> = []
                for (id, var file) in zip(ids, loaded) {
                    file.state.id = id
                    if hasPendingWrites, let values = file.values {
                        file.values = try userStore.pendingWrites(of: id).reduce(values) { $1.edit.apply(to: $0) }
                    }
                    if let metadata = file.metadata {
                        let url = URL(fileURLWithPath: file.location.path)
                        try catalog.store(
                            file.state, location: file.location, kind: ImageKind(pathExtension: url.pathExtension)!,
                            metadata: metadata, isPositionInaccurate: Self.isPositionInaccurate(metadata), values: file.values ?? SidecarValues(),
                            error: file.error)
                        directories.insert(file.location.path.split(separator: "/").dropLast().joined(separator: "/"))
                        changed = true
                        continue
                    }
                    try catalog.setSidecar(file.state)
                    if let values = file.values {
                        try catalog.setValues(values, of: id)
                        changed = true
                    }
                }
                for directory in directories {
                    try catalog.updateCompanions(volume: scan.location.volume, directory: directory)
                }
                return true
            }
            guard isStored else { return changed }
            if changed {
                notify(.changed)
            }
        }
        return changed
    }

    private func remove(_ files: [FileLocation: Catalog.FileState], volume: String) throws {
        try userStore.database.transaction {
            for file in files.values {
                try userStore.markMissing(id: file.id)
            }
        }
        let successors = try files.values.compactMap { file in
            try userStore.successor(ofMissing: file.id).map { (source: $0, destination: file.id) }
        }
        try catalog.transaction {
            for file in files.values {
                try catalog.remove(id: file.id)
            }
            for (source, destination) in successors {
                try catalog.changeID(from: source, to: destination)
            }
            for directory in Set(files.keys.map { $0.path.split(separator: "/").dropLast().joined(separator: "/") }) {
                try catalog.updateCompanions(volume: volume, directory: directory)
            }
        }
    }

    /// The photos must not be stored after the folder was removed because they are never scanned again.
    private func isRegistered(_ scan: Scan) throws -> Bool {
        try userStore.folders().contains { $0.location.contains(scan.location) }
    }

    private func join(_ base: String, _ components: ArraySlice<String>) -> String {
        ([base].filter { !$0.isEmpty } + components).joined(separator: "/")
    }

    private static func isPositionInaccurate(_ metadata: BasicMetadata) -> Bool {
        guard metadata.coordinate != nil, let gpsTime = metadata.gpsTime, let capturedAt = metadata.capturedAt else { return false }
        return abs(capturedAt - Double(utcOffset(metadata)) - gpsTime) > positionTolerance
    }

    /// Returns the seconds from UTC of the clock of the camera. It is estimated when the camera didn't record it.
    private static func utcOffset(_ metadata: BasicMetadata) -> Int {
        if let offset = metadata.utcOffset {
            return offset
        }
        guard let capturedAt = metadata.capturedAt else { return 0 }
        if let gpsTime = metadata.gpsTime, abs(capturedAt - gpsTime) < 15 * 3600 {
            // All of the time zones are the multiple of 15 minutes.
            return Int(((capturedAt - gpsTime) / 900).rounded()) * 900
        }
        return TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: capturedAt))
    }

    // MARK: Stages

    /// Processes some photos of the earliest stage. Returns false when all photos are done.
    /// The numbers of the photos which are already processed are kept by the caller to show the progress over the batches.
    private func processBatch(_ completed: inout [Stage: Int]) throws -> Bool {
        let volumes = try catalog.volumes().filter { resolver.mountPoint(of: $0) != nil }
        guard !volumes.isEmpty else { return false }
        for stage in [Stage.thumbnail, .makerNote, .derived] {
            let photos = try catalog.pending(stage, volumes: volumes, limit: Self.batchSize)
            guard !photos.isEmpty else { continue }
            let remaining = try catalog.pendingCount(stage, volumes: volumes)
            let done = completed[stage, default: 0]
            let total = done + remaining
            switch stage {
            case .thumbnail:
                try processThumbnails(photos, advance: counter(.thumbnail, completed: done, total: total))
            case .makerNote:
                try processMakerNotes(photos, advance: counter(.makerNote, completed: done, total: total))
            case .derived:
                try processDerived(photos, advance: counter(.derived, completed: done, total: total))
            case .done:
                break
            }
            completed[stage] = done + photos.count
            return true
        }
        return false
    }

    private func processThumbnails(_ photos: [Photo], advance: @Sendable () -> Void) throws {
        let results = concurrentMap(photos) { photo -> Result<(hashes: ImageHashes?, error: String?), any Error> in
            defer { advance() }
            return Result {
                var hashes: ImageHashes?
                do {
                    let file = try self.file(of: photo)
                    let calculated = try file.hashes()
                    hashes = calculated
                    if !self.thumbnails.contains(calculated.content) {
                        try self.thumbnails.store(try file.preview(maxPixelSize: ThumbnailStore.Size.large.rawValue), for: calculated.content)
                    }
                    return (hashes, nil)
                } catch let error as ImageFormatError {
                    return (hashes, "\(error)")
                }
            }
        }
        // The photos are processed again after the volume is mounted.
        let offline = Set(photos.map(\.location.volume)).filter { resolver.mountPoint(of: $0) == nil }
        let processed = try zip(photos, results).filter { photo, _ in !offline.contains(photo.location.volume) }.map { photo, result in
            (photo, result, try (try? result.get())?.hashes.map { try userStore.identify(id: photo.id, imageHash: $0.image) } ?? photo.id)
        }
        try catalog.transaction {
            for (photo, result, id) in processed {
                if photo.id != id {
                    try catalog.changeID(from: photo.id, to: id)
                }
                switch result {
                case .success(let result): try catalog.finishThumbnail(id: id, contentHash: result.hashes?.content, error: result.error)
                case .failure(let error): try skip(.thumbnail, of: photo, error)
                }
            }
        }
    }

    private func processMakerNotes(_ photos: [Photo], advance: @Sendable () -> Void) throws {
        let results = concurrentMap(photos) { photo -> Result<MakerNote?, any Error> in
            defer { advance() }
            return Result {
                do {
                    return try self.file(of: photo).makerNote()
                } catch is ImageFormatError {
                    return nil
                }
            }
        }
        try catalog.transaction {
            for (photo, result) in zip(photos, results) {
                switch result {
                case .success(let makerNote):
                    try catalog.finishMakerNote(
                        id: photo.id, lens: photo.metadata.lensModel ?? makerNote?.lensName ?? makerNote?.lensID, lensID: makerNote?.lensID,
                        settings: makerNote?.settings)
                case .failure(let error): try skip(.makerNote, of: photo, error)
                }
            }
        }
    }

    private func file(of photo: Photo) throws -> ImageFile {
        guard let url = url(of: photo), let file = ImageFile(url: url) else { throw CocoaError(.fileNoSuchFile) }
        return file
    }

    private func skip(_ stage: Stage, of photo: Photo, _ error: any Error) throws {
        logger.error("The file can't be read: \(photo.location.path, privacy: .private): \(error, privacy: .public)")
        try catalog.skip(stage, id: photo.id)
    }

    private func processDerived(_ photos: [Photo], advance: @Sendable () -> Void) throws {
        let results = concurrentMap(photos) { photo -> (sun: SunPosition?, place: String?) in
            defer { advance() }
            guard let coordinate = photo.metadata.coordinate else { return (nil, nil) }
            let sun = photo.metadata.capturedAt.map { capturedAt in
                SunPosition(
                    at: Date(timeIntervalSince1970: capturedAt - Double(Self.utcOffset(photo.metadata))), latitude: coordinate.latitude,
                    longitude: coordinate.longitude)
            }
            return (sun, (try? self.geocoder?.name(latitude: coordinate.latitude, longitude: coordinate.longitude)) ?? nil)
        }
        try catalog.transaction {
            for (photo, result) in zip(photos, results) {
                try catalog.finishDerived(id: photo.id, sunAzimuth: result.sun?.azimuth, sunAltitude: result.sun?.altitude, place: result.place)
            }
        }
    }

    // MARK: Sidecars

    /// Writes the changes which are waiting. Returns whether some sidecars are written.
    private func writeSidecars() throws -> Bool {
        let pending = Dictionary(grouping: try userStore.pendingWrites(), by: \.photoID).sorted { $0.value[0].sequence < $1.value[0].sequence }
        let located = try pending.compactMap { id, writes in try userStore.location(of: id).map { (id: id, writes: writes, location: $0) } }
        let mountPoints = mountPoints(of: located.map(\.location))
        // The others wait until the volume is mounted.
        let targets = located.compactMap { id, writes, location -> (id: Int64, writes: [PendingWrite], photo: URL)? in
            guard let photo = mountPoints[location.volume]?.appendingPathComponent(location.path), FileManager.default.fileExists(atPath: photo.path) else {
                return nil
            }
            return (id, writes, photo)
        }
        var failures: [String] = []
        var isWritten = false
        let advance = targets.isEmpty ? {} : counter(.writing, total: targets.count)
        for (id, writes, photo) in targets {
            guard !state.withLock({ $0.isStopped }) else { break }
            defer { advance() }
            // The volume may be unmounted while the other sidecars are written.
            guard FileManager.default.fileExists(atPath: photo.path) else { continue }
            let url = Sidecar.url(for: photo)
            do {
                let sidecar = try Sidecar.read(url, applying: writes.map(\.edit))
                let written = try sidecarLock.withLock {
                    // The temporary file would be left in the folder of the photo if the process exited here.
                    state.withLock({ $0.isStopped }) ? nil : try sidecar.save(to: url)
                }
                guard let data = written else { break }
                let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                var values = try Sidecar(data: data).values
                try userStore.removePendingWrites(writes)
                try catalog.transaction {
                    for write in try userStore.pendingWrites(of: id) {
                        values = write.edit.apply(to: values)
                    }
                    try catalog.setSidecar(
                        Catalog.FileState(
                            id: id, size: 0, modifiedAt: 0, sidecarSize: attributes?.fileSize,
                            sidecarModifiedAt: attributes?.contentModificationDate?.timeIntervalSince1970,
                            sidecarHash: attributes == nil ? nil : Data(SHA256.hash(data: data))))
                    try catalog.setValues(values, of: id)
                }
                isWritten = true
            } catch {
                logger.error("The sidecar can't be written: \(url.path, privacy: .private): \(error, privacy: .public)")
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            notify(.failed(title: "サイドカーを書き込めません", details: failures.prefix(3).joined(separator: ", ")))
        }
        return isWritten
    }
}

/// Transforms the elements on all cores and keeps the order.
private func concurrentMap<T: Sendable, U>(_ elements: [T], _ transform: @Sendable (T) -> U) -> [U] {
    nonisolated(unsafe) let results = UnsafeMutableBufferPointer<U?>.allocate(capacity: elements.count)
    results.initialize(repeating: nil)
    defer {
        results.deinitialize()
        results.deallocate()
    }
    DispatchQueue.concurrentPerform(iterations: elements.count) { index in
        autoreleasepool {
            results[index] = transform(elements[index])
        }
    }
    return results.map { $0! }
}
