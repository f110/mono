import AppKit
import SiftGooglePhotos
import SiftLibrary
import SwiftUI
import UniformTypeIdentifiers

/// The dependencies on the outside of the application. They are replaced by the tests.
@MainActor
public struct AppConfiguration {
    static let editorKey = "externalEditor"
    static let infoOverlayKey = "infoOverlay"
    static let mapRectKey = "mapRect"
    static let modeKey = "mode"
    static let orderKey = "order"
    static let slideshowIntervalKey = "slideshowInterval"
    static let slideshowTransitionKey = "slideshowTransition"
    static let thumbnailWidthKey = "thumbnailWidth"
    static let groupedKey = "grouped"
    static let googleClientIDKey = "googleClientID"
    static let albumTemplateKey = "albumTemplate"
    static let uploadIconKey = "uploadIcon"
    static let zoomKey = "zoom"

    public var libraryDirectory = URL.applicationSupportDirectory.appendingPathComponent("Sift")
    public var placesPath = Bundle.main.path(forResource: "places", ofType: "sqlite")
    public var resolver: any VolumeResolver = SystemVolumeResolver()
    public var defaults = UserDefaults.standard
    /// AppKit saves the layout with this name only in the standard defaults. The layout isn't saved when it is nil.
    public var windowLayoutName: String? = "Main"

    /// The length of a second in the slideshow. The tests shorten it.
    public var slideshowSecond = Duration.seconds(1)

    public var chooseFolders: @MainActor () -> [URL] = {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "追加"
        return panel.runModal() == .OK ? panel.urls : []
    }

    public var chooseApplication: @MainActor () -> URL? = {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Opens the files by the application. The default application is used when it is nil.
    public var openFiles: @MainActor (_ urls: [URL], _ application: URL?) -> Void = { urls, application in
        guard let application else {
            for url in urls {
                NSWorkspace.shared.open(url)
            }
            return
        }
        NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
    }

    public var revealInFinder: @MainActor (_ urls: [URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

    /// The responses aren't cached because they have the private data.
    public var transport: any HTTPTransport = URLSession(configuration: .ephemeral)
    public var tokenStore: any TokenStore = KeychainTokenStore()
    public var authenticate: @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL = {
        try await WebAuthentication().start($0, callbackScheme: $1)
    }

    public var showError: @MainActor (_ message: BrowserModel.ErrorMessage, _ window: NSWindow?) -> Void = { message, window in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message.title
        alert.informativeText = message.details
        guard let window else { return }
        alert.beginSheetModal(for: window)
    }

    public init() {}

    func openInEditor(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let path = defaults.string(forKey: Self.editorKey) ?? ""
        openFiles(urls, path.isEmpty ? nil : URL(fileURLWithPath: path))
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public private(set) var windowController: MainWindowController?
    public private(set) var settingsWindow: NSWindow?

    private let configuration: AppConfiguration
    private var library: Library?

    public init(configuration: AppConfiguration = AppConfiguration()) {
        self.configuration = configuration
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        do {
            let library = try Library(directory: configuration.libraryDirectory, placesPath: configuration.placesPath, resolver: configuration.resolver)
            self.library = library
            let model = BrowserModel(library: library)
            let controller = MainWindowController(model: model, configuration: configuration)
            windowController = controller
            controller.showWindow(nil)
            try library.start()
        } catch {
            let alert = NSAlert()
            alert.messageText = "ライブラリを開けません"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(self, selector: #selector(volumesDidChange(_:)), name: name, object: nil)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        windowController?.uploads.cancel()
        windowController?.model.close()
        // The batch may wait for the download of the photos for minutes.
        library?.stop(waitsForBatch: false)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @objc func volumesDidChange(_ notification: Notification) {
        try? library?.volumesDidChange()
    }

    @objc func addFolder(_ sender: Any?) {
        windowController?.model.addFolders(configuration.chooseFolders())
    }

    @objc func showSettings(_ sender: Any?) {
        guard let model = windowController?.model else { return }
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model, configuration: configuration)))
            window.title = "設定"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
