import AppKit
import SiftImage
import SiftLibrary

/// Loads the images in the background and keeps the recent ones in the memory.
@MainActor
final class ImageLoader {
    private final class Entry: Sendable {
        let photo: Photo
        let image: CGImage?

        init(photo: Photo, image: CGImage?) {
            self.photo = photo
            self.image = image
        }
    }

    private struct Request {
        let operation: Operation
        var handlers: [(CGImage) -> Void]
    }

    private let library: Library
    private let thumbnailQueue = OperationQueue()
    private let previewQueue = OperationQueue()
    private let thumbnails = NSCache<NSString, Entry>()
    private let previews = NSCache<NSString, CGImage>()
    private var requests: [String: Request] = [:]

    init(library: Library) {
        self.library = library
        thumbnailQueue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        thumbnailQueue.qualityOfService = .userInitiated
        previewQueue.maxConcurrentOperationCount = 3
        previewQueue.qualityOfService = .userInteractive
        thumbnails.totalCostLimit = 512 << 20
        previews.countLimit = 12
    }

    /// The details may be changed by the other process or the user.
    func invalidateThumbnails() {
        thumbnails.removeAllObjects()
    }

    /// Passes the photo and the thumbnail to the handler. The handler is called immediately when they are in the memory.
    /// The returned operation can be cancelled when they become unnecessary.
    func loadThumbnail(of id: Int64, size: ThumbnailStore.Size, handler: @escaping (Photo, CGImage?) -> Void) -> Operation? {
        let key = "\(id)-\(size.rawValue)" as NSString
        if let entry = thumbnails.object(forKey: key) {
            handler(entry.photo, entry.image)
            return nil
        }
        let library = library
        let operation = BlockOperation()
        let completion = MainActorHandler { [weak self, weak operation] (entry: Entry) in
            guard operation?.isCancelled == false else { return }
            // The image is generated later when it doesn't exist.
            if let image = entry.image {
                self?.thumbnails.setObject(entry, forKey: key, cost: image.bytesPerRow * image.height)
            }
            handler(entry.photo, entry.image)
        }
        operation.addExecutionBlock { [weak operation] in
            guard operation?.isCancelled == false, let photo = try? library.catalog.photos([id]).first else { return }
            completion(Entry(photo: photo, image: photo.contentHash.flatMap { library.thumbnails.image(for: $0, size: size) }))
        }
        thumbnailQueue.addOperation(operation)
        return operation
    }

    /// Passes the image which fits in the size to the handler. The JPEG next to the RAW file is preferred because it is much smaller to download
    /// when the files are on the cloud storage. The stored thumbnail is used when the volume is offline.
    func loadPreview(of photo: Photo, maxPixelSize: Int, handler: @escaping (CGImage) -> Void) {
        let companion = photo.companion(for: maxPixelSize)
        let key = "\(photo.id)-\(maxPixelSize)-\((companion?.contentHash ?? photo.contentHash)?.hashValue ?? 0)"
        if let image = previews.object(forKey: key as NSString) {
            handler(image)
            return
        }
        if requests[key]?.operation.isCancelled == false {
            requests[key]?.handlers.append(handler)
            return
        }
        let library = library
        let completion = MainActorHandler { [weak self] (image: CGImage?) in
            let request = self?.requests.removeValue(forKey: key)
            guard let image else { return }
            self?.previews.setObject(image, forKey: key as NSString)
            for handler in request?.handlers ?? [] {
                handler(image)
            }
        }
        let operation = BlockOperation {
            completion(Self.preview(of: photo, maxPixelSize: maxPixelSize, library: library))
        }
        requests[key] = Request(operation: operation, handlers: [handler])
        previewQueue.addOperation(operation)
    }

    /// Passes the image in the original size of the file which is used by `loadPreview`. The handler isn't called when the file can't be read.
    /// The image isn't kept in the memory because it is much larger than the preview.
    func loadOriginal(of photo: Photo, maxPixelSize: Int, handler: @escaping (CGImage) -> Void) {
        guard let url = library.url(of: photo), let size = Self.originalSize(of: photo, maxPixelSize: maxPixelSize) else { return }
        let companion = photo.companion(for: maxPixelSize)
        let completion = MainActorHandler { handler($0) }
        previewQueue.addOperation {
            guard let image = Self.decode(url, companion: companion, maxPixelSize: Int(max(size.width, size.height))) else { return }
            completion(image)
        }
    }

    /// Reads the image which is passed by `loadPreview`. It is nil when neither the file nor the thumbnail can be read.
    nonisolated static func preview(of photo: Photo, maxPixelSize: Int, library: Library) -> CGImage? {
        decode(library.url(of: photo), companion: photo.companion(for: maxPixelSize), maxPixelSize: maxPixelSize)
            ?? storedPreview(of: photo, maxPixelSize: maxPixelSize, library: library)
    }

    private nonisolated static func decode(_ url: URL?, companion: Photo.Companion?, maxPixelSize: Int) -> CGImage? {
        // The first element of the lazy sequence would be decoded twice.
        for case let url? in [companion.flatMap({ url?.deletingLastPathComponent().appendingPathComponent($0.name) }), url] {
            if let image = try? ImageFile(url: url)?.preview(maxPixelSize: maxPixelSize) { return image }
        }
        return nil
    }

    /// Returns the largest thumbnail of the file which is used by `loadPreview`.
    nonisolated static func storedPreview(of photo: Photo, maxPixelSize: Int, library: Library) -> CGImage? {
        for case let hash? in [photo.companion(for: maxPixelSize)?.contentHash, photo.contentHash] {
            if let image = library.thumbnails.image(for: hash, size: .large) { return image }
        }
        return nil
    }

    /// Returns the original size of the file which is used by `loadPreview`. It is nil when the size isn't known.
    nonisolated static func originalSize(of photo: Photo, maxPixelSize: Int) -> CGSize? {
        let size = photo.companion(for: maxPixelSize).map { ($0.width, $0.height) } ?? (photo.metadata.width, photo.metadata.height)
        return size.0 > 0 && size.1 > 0 ? CGSize(width: size.0, height: size.1) : nil
    }

    /// Drops the loads which haven't started because the other photo was opened.
    func cancelPendingPreviews() {
        for operation in previewQueue.operations where !operation.isExecuting {
            operation.cancel()
        }
    }

    /// Loads the images to show them soon.
    func prefetchPreviews(of photos: [Photo], maxPixelSize: Int) {
        for photo in photos {
            loadPreview(of: photo, maxPixelSize: maxPixelSize) { _ in }
        }
    }
}

extension Photo {
    /// Returns the JPEG which isn't inferior to the photo in the size.
    fileprivate func companion(for maxPixelSize: Int) -> Companion? {
        let required = min(maxPixelSize, max(metadata.width, metadata.height))
        return companions.first {
            ImageKind(pathExtension: ($0.name as NSString).pathExtension) == .jpeg && $0.width > 0 && max($0.width, $0.height) >= required
        }
    }
}

/// Calls the closure on the main thread from the background.
private struct MainActorHandler<T: Sendable>: Sendable {
    private let body: @MainActor (T) -> Void

    init(_ body: @escaping @MainActor (T) -> Void) {
        self.body = body
    }

    func callAsFunction(_ value: T) {
        let body = body
        DispatchQueue.main.async { body(value) }
    }
}
