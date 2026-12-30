import AppKit
import SiftLibrary

/// The actions are implemented by the responders.
@MainActor
@objc protocol PhotoActions {
    func openPhoto(_ sender: Any?)
    func openInEditor(_ sender: Any?)
    func revealInFinder(_ sender: Any?)
    func uploadToGooglePhotos(_ sender: Any?)
    func setRating(_ sender: NSMenuItem)
    func setLabel(_ sender: NSMenuItem)
    func showMode(_ sender: NSMenuItem)
    func startSlideshow(_ sender: Any?)
    func setInfoOverlay(_ sender: NSMenuItem)
    func showNextInfoOverlay(_ sender: Any?)
    func setOrderKey(_ sender: NSMenuItem)
    func setOrderDirection(_ sender: NSMenuItem)
    func toggleGrouping(_ sender: Any?)
    func enlargeThumbnails(_ sender: Any?)
    func shrinkThumbnails(_ sender: Any?)
    func zoomIn(_ sender: Any?)
    func zoomOut(_ sender: Any?)
    func zoomToFit(_ sender: Any?)
    func zoomToActualSize(_ sender: Any?)
    func saveSmartAlbum(_ sender: Any?)
    func focusSearch(_ sender: Any?)
}

@MainActor
enum MainMenu {
    /// Makes the main menu and registers the menus which are managed by the system.
    static func make() -> NSMenu {
        let menu = NSMenu()
        let services = NSMenuItem(title: "サービス", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: services.title)
        NSApp.servicesMenu = services.submenu
        let hideOthers = NSMenuItem(title: "ほかを非表示", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        add(
            to: menu, title: "Sift",
            [
                NSMenuItem(title: "Siftについて", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "設定…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ","),
                .separator(),
                services,
                .separator(),
                NSMenuItem(title: "Siftを非表示", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
                hideOthers,
                NSMenuItem(title: "すべてを表示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "Siftを終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
            ])
        add(
            to: menu, title: "ファイル",
            [
                NSMenuItem(title: "フォルダを追加…", action: #selector(AppDelegate.addFolder(_:)), keyEquivalent: "o"),
                NSMenuItem(title: "スマートアルバムとして保存…", action: #selector(PhotoActions.saveSmartAlbum(_:)), keyEquivalent: "s"),
                .separator(),
                NSMenuItem(title: "ウインドウを閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"),
            ])
        add(
            to: menu, title: "編集",
            [
                NSMenuItem(title: "取り消す", action: Selector(("undo:")), keyEquivalent: "z"),
                NSMenuItem(title: "やり直す", action: Selector(("redo:")), keyEquivalent: "Z"),
                .separator(),
                NSMenuItem(title: "カット", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                NSMenuItem(title: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                NSMenuItem(title: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                NSMenuItem(title: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
                .separator(),
                NSMenuItem(title: "検索", action: #selector(PhotoActions.focusSearch(_:)), keyEquivalent: "f"),
            ])
        let inspector = NSMenuItem(title: "インスペクタを表示/隠す", action: #selector(NSSplitViewController.toggleInspector(_:)), keyEquivalent: "i")
        inspector.keyEquivalentModifierMask = [.command, .option]
        // The plus key needs the shift key in some layouts of the keyboard.
        let zoomInWithoutShift = NSMenuItem(title: "写真を拡大", action: #selector(PhotoActions.zoomIn(_:)), keyEquivalent: "=")
        zoomInWithoutShift.isHidden = true
        zoomInWithoutShift.allowsKeyEquivalentWhenHidden = true
        add(
            to: menu, title: "表示",
            BrowserModel.Mode.allCases.enumerated().map { index, mode in
                let item = NSMenuItem(title: mode.title, action: #selector(PhotoActions.showMode(_:)), keyEquivalent: "\(index + 1)")
                item.keyEquivalentModifierMask = [.command, .option]
                item.tag = mode.rawValue
                return item
            } + [
                .separator(),
                NSMenuItem(title: "スライドショー…", action: #selector(PhotoActions.startSlideshow(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "サムネイルを拡大", action: #selector(PhotoActions.enlargeThumbnails(_:)), keyEquivalent: ""),
                NSMenuItem(title: "サムネイルを縮小", action: #selector(PhotoActions.shrinkThumbnails(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "写真を拡大", action: #selector(PhotoActions.zoomIn(_:)), keyEquivalent: "+"),
                zoomInWithoutShift,
                NSMenuItem(title: "写真を縮小", action: #selector(PhotoActions.zoomOut(_:)), keyEquivalent: "-"),
                NSMenuItem(title: "画面にフィット", action: #selector(PhotoActions.zoomToFit(_:)), keyEquivalent: "0"),
                NSMenuItem(title: "等倍", action: #selector(PhotoActions.zoomToActualSize(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "サイドバーを表示/隠す", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: ""),
                inspector,
            ])
        let next = NSMenuItem(title: "切り替える", action: #selector(PhotoActions.showNextInfoOverlay(_:)), keyEquivalent: "i")
        next.keyEquivalentModifierMask = []
        add(
            to: menu.items.last!.submenu!, title: "情報オーバーレイ",
            BrowserModel.InfoOverlay.allCases.map { overlay in
                let item = NSMenuItem(title: overlay.title, action: #selector(PhotoActions.setInfoOverlay(_:)), keyEquivalent: "")
                item.tag = overlay.rawValue
                return item
            } + [.separator(), next])
        add(
            to: menu.items.last!.submenu!, title: "並べ替え",
            PhotoOrder.Key.allCases.map { key in
                let item = NSMenuItem(title: Format.title(of: key), action: #selector(PhotoActions.setOrderKey(_:)), keyEquivalent: "")
                item.representedObject = key
                return item
            } + [.separator()]
                + [true, false].map { ascending in
                    let item = NSMenuItem(title: Format.title(ofAscending: ascending), action: #selector(PhotoActions.setOrderDirection(_:)), keyEquivalent: "")
                    item.representedObject = ascending
                    return item
                })
        let grouping = NSMenuItem(title: "グループに分ける", action: #selector(PhotoActions.toggleGrouping(_:)), keyEquivalent: "0")
        grouping.keyEquivalentModifierMask = [.command, .control]
        menu.items.last!.submenu!.addItem(grouping)
        let photo = photoMenu()
        photo.title = "写真"
        let photoItem = NSMenuItem()
        photoItem.submenu = photo
        menu.addItem(photoItem)
        NSApp.windowsMenu = add(
            to: menu, title: "ウインドウ",
            [
                NSMenuItem(title: "しまう", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
                NSMenuItem(title: "拡大/縮小", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
                .separator(),
                NSMenuItem(title: "すべてを手前に移動", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""),
            ])
        NSApp.helpMenu = add(to: menu, title: "ヘルプ", [])
        return menu
    }

    /// The context menu for the selected photos. It has only the items which the validator accepts and doesn't show the shortcuts.
    static func photoContextMenu(validator: any NSMenuItemValidation) -> NSMenu {
        let menu = photoMenu()
        menu.items = menu.items.filter { $0.action == nil || validator.validateMenuItem($0) }
        for item in menu.items + menu.items.flatMap({ $0.submenu?.items ?? [] }) {
            item.keyEquivalent = ""
        }
        return menu
    }

    /// The menu for the selected photos.
    static func photoMenu() -> NSMenu {
        let menu = NSMenu()
        menu.items = [
            NSMenuItem(title: "写真を開く", action: #selector(PhotoActions.openPhoto(_:)), keyEquivalent: ""),
            NSMenuItem(title: "外部エディタで開く", action: #selector(PhotoActions.openInEditor(_:)), keyEquivalent: "e"),
            NSMenuItem(title: "Finderで表示", action: #selector(PhotoActions.revealInFinder(_:)), keyEquivalent: "r"),
            NSMenuItem(title: "Google Photosにアップロード…", action: #selector(PhotoActions.uploadToGooglePhotos(_:)), keyEquivalent: ""),
            .separator(),
        ]
        add(
            to: menu, title: "レーティング",
            [0, 1, 2, 3, 4, 5, -1].map { rating in
                let item = NSMenuItem(
                    title: Format.title(ofRating: rating), action: #selector(PhotoActions.setRating(_:)), keyEquivalent: rating > 0 ? "\(rating)" : "")
                item.tag = rating
                return item
            })
        add(
            to: menu, title: "ラベル",
            ([("", "なし")] + Format.labels.map { ($0.value, $0.title) }).map { value, title in
                let item = NSMenuItem(title: title, action: #selector(PhotoActions.setLabel(_:)), keyEquivalent: "")
                item.representedObject = value
                return item
            })
        return menu
    }

    @discardableResult
    private static func add(to menu: NSMenu, title: String, _ items: [NSMenuItem]) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.items = items
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }
}
