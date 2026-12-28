import AppKit
import SiftXMP
import SwiftUI

/// Shows and edits the keywords which all of the selected photos have as the tokens.
struct KeywordField: NSViewRepresentable {
    let model: BrowserModel
    /// The field is updated when it changes because the tokens may differ from the keywords even if the keywords are the same as before the edit.
    let loadCount: Int

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        private let model: BrowserModel
        /// The tokens in the field except the text which isn't a token yet.
        private var keywords: [String] = []
        private var selection: Set<Int64> = []
        private var loadCount = 0

        init(model: BrowserModel) {
            self.model = model
        }

        /// The text which is being typed is kept unless the photos are changed.
        func update(_ field: NSTokenField) {
            guard selection != model.selection || loadCount != model.loadCount && !Self.isTyping(in: field) else { return }
            (selection, loadCount) = (model.selection, model.loadCount)
            show(model.commonValues.keywords, in: field)
        }

        private func show(_ newKeywords: [String], in field: NSTokenField) {
            keywords = newKeywords
            if Self.keywords(in: field) != newKeywords {
                field.objectValue = newKeywords
            }
            field.invalidateIntrinsicContentSize()
        }

        /// Applies the difference of the tokens to the photos.
        private func commit(_ field: NSTokenField) {
            var newKeywords: [String] = []
            for keyword in Self.keywords(in: field) where !keyword.isEmpty && !newKeywords.contains(keyword) {
                newKeywords.append(keyword)
            }
            let edit = SidecarEdit(
                addedKeywords: newKeywords.filter { !keywords.contains($0) }, removedKeywords: keywords.filter { !newKeywords.contains($0) })
            show(newKeywords, in: field)
            guard !edit.addedKeywords.isEmpty || !edit.removedKeywords.isEmpty else {
                update(field)
                return
            }
            // The field has its own history, which is undone before the history of the window. The text would be restored instead of the keywords.
            field.currentEditor()?.undoManager?.removeAllActions()
            model.edit(edit)
        }

        private static func keywords(in field: NSTokenField) -> [String] {
            field.objectValue as? [String] ?? []
        }

        /// The tokens are the attachments in the text of the editor.
        private static func isTyping(in field: NSTokenField) -> Bool {
            field.currentEditor()?.string.contains { $0 != "\u{fffc}" } == true
        }

        @objc private func toggleFilter(_ item: NSMenuItem) {
            guard let keyword = item.representedObject as? String else { return }
            model.query.toggle(.facet(.keyword, keyword))
        }

        @objc private func remove(_ item: NSMenuItem) {
            guard let keyword = item.representedObject as? String else { return }
            model.edit(SidecarEdit(removedKeywords: [keyword]))
        }

        // MARK: NSTokenFieldDelegate

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTokenField else { return }
            field.invalidateIntrinsicContentSize()
            if !Self.isTyping(in: field) {
                commit(field)
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTokenField else { return }
            commit(field)
        }

        func tokenField(_ tokenField: NSTokenField, displayStringForRepresentedObject representedObject: Any) -> String? {
            (representedObject as? String).map(Format.title(ofKeyword:))
        }

        func tokenField(_ tokenField: NSTokenField, editingStringForRepresentedObject representedObject: Any) -> String? {
            representedObject as? String
        }

        /// The string is the title of the keyword when it is chosen from the completions.
        func tokenField(_ tokenField: NSTokenField, representedObjectForEditing editingString: String) -> Any? {
            let text = editingString.trimmingCharacters(in: .whitespaces)
            return model.keywords.first { Format.title(ofKeyword: $0) == text } ?? text
        }

        func tokenField(
            _ tokenField: NSTokenField, completionsForSubstring substring: String, indexOfToken tokenIndex: Int,
            indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?
        ) -> [Any]? {
            // The typed text is a new keyword unless the completion is chosen.
            selectedIndex?.pointee = -1
            return model.keywords.filter { !keywords.contains($0) }.map(Format.title(ofKeyword:)).filter { $0.localizedStandardContains(substring) }
        }

        func tokenField(_ tokenField: NSTokenField, hasMenuForRepresentedObject representedObject: Any) -> Bool { true }

        func tokenField(_ tokenField: NSTokenField, menuForRepresentedObject representedObject: Any) -> NSMenu? {
            guard let keyword = representedObject as? String else { return nil }
            let filterTitle = FilterButton.title(of: Format.title(ofKeyword: keyword), isOn: model.query.contains(.facet(.keyword, keyword)))
            let menu = NSMenu()
            for (title, action) in [(filterTitle, #selector(toggleFilter)), ("削除", #selector(remove))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = keyword
            }
            return menu
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.delegate = context.coordinator
        field.controlSize = .small
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.placeholderString = "新規 (階層は | で区切る)"
        field.setAccessibilityLabel("キーワード")
        field.setAccessibilityIdentifier("keywords")
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        context.coordinator.update(field)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTokenField, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        return CGSize(width: width, height: field.cell?.cellSize(forBounds: bounds).height ?? 0)
    }
}
