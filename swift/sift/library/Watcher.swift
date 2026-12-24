import CoreServices
import Foundation

/// Watches the changes of the directories by FSEvents.
final class Watcher: @unchecked Sendable {
    struct Change: Hashable {
        let path: String
        /// Whether the descendants of the path have to be scanned.
        let recursive: Bool
    }

    private let handler: @Sendable (Set<Change>) -> Void
    private let queue = DispatchQueue(label: "dev.f110.sift.watcher", qos: .utility)
    private var stream: FSEventStreamRef?

    init(handler: @escaping @Sendable (Set<Change>) -> Void) {
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// Replaces the directories to watch.
    func watch(_ paths: [String]) {
        queue.sync {
            stop()
            guard !paths.isEmpty else { return }
            var context = FSEventStreamContext()
            context.info = Unmanaged.passUnretained(self).toOpaque()
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
            stream = FSEventStreamCreate(
                nil,
                { _, info, count, paths, flags, _ in
                    let watcher = Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue()
                    let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as! [String]
                    watcher.handler(Set((0..<count).compactMap { Watcher.change(path: paths[$0], flags: flags[$0]) }))
                }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, FSEventStreamCreateFlags(flags))
            guard let stream else { return }
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    private func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private static func change(path: String, flags: FSEventStreamEventFlags) -> Change? {
        let url = URL(fileURLWithPath: path)
        let recursive = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagItemIsDir
        if Int(flags) & recursive != 0 {
            return Change(path: path, recursive: true)
        }
        // The temporary files don't affect the photos.
        guard !url.lastPathComponent.hasPrefix(".") else { return nil }
        return Change(path: url.deletingLastPathComponent().path, recursive: false)
    }
}
