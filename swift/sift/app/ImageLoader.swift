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
        let url = library.url(of: photo)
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
            let urls = [companion.flatMap { url?.deletingLastPathComponent().appendingPathComponent($0.name) }, url].compactMap { $0 }
            let image = urls.lazy.compactMap { try? ImageFile(url: $0)?.preview(maxPixelSize: maxPixelSize) }.first
            completion(image ?? Self.storedPreview(of: photo, maxPixelSize: maxPixelSize, library: library))
        }
        requests[key] = Request(operation: operation, handlers: [handler])
        previewQueue.addOperation(operation)
    }

    /// Returns the largest thumbnail of the file which is used by `loadPreview`.
    nonisolated static func storedPreview(of photo: Photo, maxPixelSize: Int, library: Library) -> CGImage? {
        [photo.companion(for: maxPixelSize)?.contentHash, photo.contentHash].lazy
            .compactMap { $0 }
            .compactMap { library.thumbnails.image(for: $0, size: .large) }
            .first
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
