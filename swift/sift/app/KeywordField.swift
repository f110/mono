import AppKit
import SiftLibrary
import SiftXMP
import SwiftUI

/// Shows and edits the keywords which all of the selected photos have as the tokens.
struct KeywordField: View {
    private enum Focus: Hashable {
        case token(String)
        case text
    }

    let model: BrowserModel
    /// It is called after the text became the keyword.
    let onSubmit: () -> Void

    @State private var text = ""
    @FocusState private var focus: Focus?

    var body: some View {
        TokenLayout(spacing: 5) {
            ForEach(model.commonValues.keywords, id: \.self, content: token)
            TextField("キーワードを追加", text: $text, prompt: Text("追加"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .focused($focus, equals: .text)
                // The click only inputs the text unlike the return key, and the comma makes it the keyword.
                .textInputSuggestions(suggestions, id: \.self) { Text(Format.title(ofKeyword: $0)).textInputCompletion($0 + ",") }
                .onSubmit(add)
                .onChange(of: text) {
                    if text.contains(",") { add() }
                }
                .onKeyPress("\u{7f}", phases: .down) { _ in
                    // The text is empty while it is being converted by the input method.
                    let isConverting = (NSApp.mainWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
                    guard text.isEmpty, !isConverting, let last = model.commonValues.keywords.last else { return .ignored }
                    focus = .token(last)
                    return .handled
                }
                .help("階層は | で区切る")
                .accessibilityIdentifier("add-keyword")
        }
        // The accessibility would keep the previous positions of the views if the shape was set to the layout itself.
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { focus = .text }
        }
        .overlay {
            if focus != nil {
                // The padding of the row is included.
                RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 2).padding(-10).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("キーワード")
        .accessibilityIdentifier("keywords")
    }

    private var suggestions: [String] {
        model.keywords.filter { keyword in
            guard !model.commonValues.keywords.contains(keyword) else { return false }
            return text.isEmpty || [keyword, Format.title(ofKeyword: keyword)].contains { $0.localizedStandardContains(text) }
        }
    }

    private func token(_ keyword: String) -> some View {
        let title = Format.title(ofKeyword: keyword)
        let isSelected = focus == .token(keyword)
        let filter = ValueFilter.facet(.keyword, keyword)
        return HStack(spacing: 4) {
            Text(title)
                .lineLimit(1)
                .accessibilityIdentifier("keyword-\(keyword)")
            Button("\(title)を削除", systemImage: "xmark") { remove(keyword) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: 7, weight: .bold))
                .opacity(0.55)
                .accessibilityIdentifier("remove-keyword-\(keyword)")
        }
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: Capsule())
        .contentShape(Capsule())
        .help(title)
        .focusable()
        .focused($focus, equals: .token(keyword))
        .focusEffectDisabled()
        .onTapGesture { focus = .token(keyword) }
        .onKeyPress(keys: ["\u{7f}", .deleteForward], phases: [.down, .repeat]) { press in
            // The next token takes the focus, so that all of the tokens would be removed while the key is held.
            guard press.phase == .down else { return .handled }
            let keywords = model.commonValues.keywords
            focus = keywords.firstIndex(of: keyword).flatMap { $0 > 0 ? .token(keywords[$0 - 1]) : nil } ?? .text
            remove(keyword)
            return .handled
        }
        .contextMenu {
            Button(FilterButton.title(of: title, isOn: model.query.contains(filter))) { model.query.toggle(filter) }
            Button("削除") { remove(keyword) }
        }
    }

    private func add() {
        // The keyword which was written by the other tool may have the comma. It is chosen from the suggestions with the comma at the end.
        let suggestion = model.keywords.first { text == $0 + "," }
        let keywords = suggestion.map { [$0] } ?? text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        text = ""
        guard !keywords.isEmpty else { return }
        model.edit(SidecarEdit(addedKeywords: keywords))
        onSubmit()
    }

    private func remove(_ keyword: String) {
        model.edit(SidecarEdit(removedKeywords: [keyword]))
    }
}

/// Places the tokens from the left and wraps them. The last view is the text field, which fills the rest of the line.
private struct TokenLayout: Layout {
    let spacing: CGFloat

    private static let minimumTextWidth = 60.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: frames(of: subviews, width: width).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(of: subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY), anchor: .leading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(of subviews: Subviews, width: CGFloat) -> [CGRect] {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        var origin = CGPoint.zero
        return subviews.indices.map { index in
            let isText = index == subviews.count - 1
            let minimum = isText ? Self.minimumTextWidth : min(subviews[index].sizeThatFits(.unspecified).width, width)
            if origin.x > 0, origin.x + minimum > width {
                origin = CGPoint(x: 0, y: origin.y + height + spacing)
            }
            let frame = CGRect(x: origin.x, y: origin.y, width: isText ? max(width - origin.x, 0) : minimum, height: height)
            origin.x += minimum + spacing
            return frame
        }
    }
}
