import Foundation

/// The metadata which is stored in the sidecar.
public struct SidecarValues: Codable, Equatable, Sendable {
    /// -1 is rejected, 0 is unrated and 1 to 5 are the number of the stars.
    public var rating = 0
    public var label: String?
    /// The flat keywords of dc:subject.
    public var keywords: [String] = []
    /// The keywords of lr:hierarchicalSubject. The levels are separated by "|".
    public var hierarchicalKeywords: [String] = []

    public init() {}

    /// The hierarchical keywords and the flat keywords which are not a part of them.
    public var allKeywords: [String] {
        let components = Set(hierarchicalKeywords.flatMap(SidecarEdit.components))
        return hierarchicalKeywords + keywords.filter { !components.contains($0) }
    }
}

/// The change of the metadata. Only the specified fields are changed.
public struct SidecarEdit: Codable, Hashable, Sendable {
    public enum Label: Codable, Hashable, Sendable {
        case set(String)
        case clear
    }

    /// The keywords which are added and removed as they are, regardless of the levels of the hierarchical keywords.
    private struct Difference: Codable, Hashable, Sendable {
        let added: [String]
        let removed: [String]

        init?(from old: [String], to new: [String]) {
            let (oldSet, newSet) = (Set(old), Set(new))
            guard oldSet != newSet else { return nil }
            added = new.filter { !oldSet.contains($0) }
            removed = old.filter { !newSet.contains($0) }
        }

        func apply(to keywords: [String]) -> [String] {
            let kept = keywords.filter { !removed.contains($0) }
            return kept + added.filter { !kept.contains($0) }
        }
    }

    public var rating: Int?
    public var label: Label?
    /// A keyword which contains "|" is hierarchical.
    public var addedKeywords: [String]
    public var removedKeywords: [String]
    private var keywordDifference: Difference?
    private var hierarchicalKeywordDifference: Difference?

    public init(rating: Int? = nil, label: Label? = nil, addedKeywords: [String] = [], removedKeywords: [String] = []) {
        self.rating = rating
        self.label = label
        self.addedKeywords = addedKeywords
        self.removedKeywords = removedKeywords
    }

    /// Returns the change which restores the previous values. The values which are the same are not changed, so that the later changes of them are kept.
    /// It is nil when all values are the same.
    public static func restoring(_ before: SidecarValues, from after: SidecarValues) -> SidecarEdit? {
        var edit = SidecarEdit()
        if before.rating != after.rating {
            edit.rating = before.rating
        }
        if before.label != after.label {
            edit.label = before.label.map(Label.set) ?? .clear
        }
        edit.keywordDifference = Difference(from: after.keywords, to: before.keywords)
        edit.hierarchicalKeywordDifference = Difference(from: after.hierarchicalKeywords, to: before.hierarchicalKeywords)
        return edit == SidecarEdit() ? nil : edit
    }

    public func apply(to values: SidecarValues) -> SidecarValues {
        var result = values
        if let rating {
            result.rating = rating
        }
        switch label {
        case .set(let value): result.label = value
        case .clear: result.label = nil
        case nil: break
        }
        for keyword in removedKeywords {
            let path = Self.components(keyword)
            guard path.count > 1 else {
                result.keywords.removeAll { $0 == keyword }
                result.hierarchicalKeywords.removeAll { Self.components($0).contains(keyword) }
                continue
            }
            result.hierarchicalKeywords.removeAll { $0 == keyword }
            let used = Set(result.hierarchicalKeywords.flatMap(Self.components))
            result.keywords.removeAll { path.contains($0) && !used.contains($0) }
        }
        for keyword in addedKeywords {
            let path = Self.components(keyword)
            if path.count > 1, !result.hierarchicalKeywords.contains(keyword) {
                result.hierarchicalKeywords.append(keyword)
            }
            for component in path where !result.keywords.contains(component) {
                result.keywords.append(component)
            }
        }
        if let keywordDifference {
            result.keywords = keywordDifference.apply(to: result.keywords)
        }
        if let hierarchicalKeywordDifference {
            result.hierarchicalKeywords = hierarchicalKeywordDifference.apply(to: result.hierarchicalKeywords)
        }
        return result
    }

    static func components(_ keyword: String) -> [String] {
        keyword.split(separator: "|").map(String.init)
    }
}

public struct SidecarError: Error, CustomStringConvertible, LocalizedError {
    public let description: String

    public var errorDescription: String? { description }
}

/// The document of XMP. The properties which are not known are kept as they are.
public final class Sidecar {
    private let document: XMLDocument
    private let descriptions: [XMLElement]
    private let unknownContent: [UnknownContent.Event]
    private let original: Data
    private var isModified = false

    fileprivate enum Namespace {
        static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        static let xmp = "http://ns.adobe.com/xap/1.0/"
        static let dc = "http://purl.org/dc/elements/1.1/"
        static let lr = "http://ns.adobe.com/lightroom/1.0/"
    }

    /// The path of the sidecar of the photo, e.g. DSC_0001.NEF.xmp
    public static func url(for photo: URL) -> URL {
        photo.appendingPathExtension("xmp")
    }

    /// Creates the empty document.
    public convenience init() {
        let template = """
            <?xml version="1.0" encoding="UTF-8"?>
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Sift">
             <rdf:RDF xmlns:rdf="\(Namespace.rdf)">
              <rdf:Description rdf:about=""/>
             </rdf:RDF>
            </x:xmpmeta>
            """
        try! self.init(data: Data(template.utf8))
    }

    public init(data: Data) throws {
        original = data
        // The document has to be checked first because XMLDocument sometimes crashes when it throws an error.
        unknownContent = try UnknownContent(data).events
        // nodePreserveAll breaks the text which has the escaped characters.
        document = try XMLDocument(data: data, options: [.nodePreserveWhitespace, .nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement() else { throw SidecarError(description: "the document is empty") }
        let rdf = Self.matches(root, Namespace.rdf, "RDF") ? root : root.elements(forLocalName: "RDF", uri: Namespace.rdf).first
        guard let rdf else { throw SidecarError(description: "rdf:RDF is not found") }
        descriptions = rdf.elements(forLocalName: "Description", uri: Namespace.rdf)
        guard !descriptions.isEmpty else { throw SidecarError(description: "rdf:Description is not found") }
    }

    /// The document in UTF-8. The values are the same as the original except for the edited properties, but the notation may be different.
    public var data: Data {
        guard isModified else { return original }
        var lines = (document.children ?? []).map { node in
            switch node.kind {
            case .element: return Self.serialize(node as! XMLElement)
            case .comment: return "<!--\(node.stringValue ?? "")-->"
            case .processingInstruction: return "<?\([node.name, node.stringValue].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "))?>"
            default: return node.xmlString
            }
        }
        if let dtd = document.dtd {
            lines.insert(dtd.xmlString, at: 0)
        }
        if document.characterEncoding != nil {
            lines.insert("<?xml version=\"1.0\" encoding=\"UTF-8\"?>", at: 0)
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// XMLDocument writes the control characters without escaping, so that the parser changes them to other white spaces.
    /// The new lines and the tabs of the attributes are written as the characters which don't exist in the document
    /// to distinguish them from the ones between the elements, and replaced by the references.
    private static func serialize(_ root: XMLElement) -> String {
        let options: XMLNode.Options = [.nodePreserveWhitespace, .nodePreserveCDATA]
        let used = Set(root.xmlString(options: options).unicodeScalars)
        let unused = (0xe000...0xf8ff).lazy.compactMap(Unicode.Scalar.init).filter { !used.contains($0) }
        let substitutes = Dictionary(uniqueKeysWithValues: zip(["\n", "\t"] as [Unicode.Scalar], unused))
        let copy = root.copy() as! XMLElement
        var elements = [copy]
        while let element = elements.popLast() {
            for attribute in element.attributes ?? [] {
                guard let value = attribute.stringValue, value.unicodeScalars.contains(where: { substitutes[$0] != nil }) else { continue }
                attribute.stringValue = String(String.UnicodeScalarView(value.unicodeScalars.map { substitutes[$0] ?? $0 }))
            }
            elements += (element.children ?? []).compactMap { $0 as? XMLElement }
        }
        var references = Dictionary(uniqueKeysWithValues: substitutes.map { ($1, "&#\($0.value);") })
        // The parser changes the carriage returns to the new lines unless they are the references.
        references["\r"] = "&#13;"
        return copy.xmlString(options: options).unicodeScalars.reduce(into: "") { $0 += references[$1] ?? String($1) }
    }

    public var values: SidecarValues {
        var result = SidecarValues()
        if let rating = simpleValue(Namespace.xmp, "Rating").flatMap(Double.init), !rating.isNaN {
            result.rating = Int(max(-1, min(5, rating)))
        }
        result.label = simpleValue(Namespace.xmp, "Label").flatMap { $0.isEmpty ? nil : $0 }
        result.keywords = items(Namespace.dc, "subject")
        result.hierarchicalKeywords = items(Namespace.lr, "hierarchicalSubject")
        return result
    }

    /// Applies the change. The properties which don't change are not touched.
    public func apply(_ edit: SidecarEdit) {
        let before = values
        let after = edit.apply(to: before)
        guard after != before else { return }
        isModified = true
        if after.rating != before.rating {
            setSimpleValue(String(after.rating), Namespace.xmp, "Rating", prefix: "xmp")
        }
        if after.label != before.label {
            setSimpleValue(after.label, Namespace.xmp, "Label", prefix: "xmp")
        }
        if after.keywords != before.keywords {
            setItems(after.keywords, Namespace.dc, "subject", prefix: "dc")
        }
        if after.hierarchicalKeywords != before.hierarchicalKeywords {
            setItems(after.hierarchicalKeywords, Namespace.lr, "hierarchicalSubject", prefix: "lr")
        }
    }

    /// Applies the change to the file. Returns the content which is written.
    @discardableResult
    public static func write(_ edits: [SidecarEdit], to url: URL) throws -> Data {
        try read(url, applying: edits).save(to: url)
    }

    /// Reads the sidecar and applies the change. The sidecar is new when the file doesn't exist.
    public static func read(_ url: URL, applying edits: [SidecarEdit]) throws -> Sidecar {
        let sidecar: Sidecar
        do {
            sidecar = try Sidecar(data: try Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            sidecar = Sidecar()
        }
        for edit in edits {
            sidecar.apply(edit)
        }
        return sidecar
    }

    /// Replaces the file atomically. The file is not touched when nothing changes.
    /// It throws an error without touching the file when the content which is read from the result is not the expected one.
    /// Returns the content which is written.
    @discardableResult
    public func save(to url: URL) throws -> Data {
        guard isModified else { return original }
        let data = data
        let written = try Sidecar(data: data)
        guard written.values == values, written.unknownContent == unknownContent else {
            throw SidecarError(description: "the sidecar can't be written without changing other values")
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return data
    }

    private func attribute(_ uri: String, _ name: String) -> (XMLElement, XMLNode)? {
        for description in descriptions {
            if let node = description.attributes?.first(where: { Self.matches($0, uri, name) }) {
                return (description, node)
            }
        }
        return nil
    }

    private func element(_ uri: String, _ name: String) -> XMLElement? {
        descriptions.lazy.compactMap { $0.elements(forLocalName: name, uri: uri).first }.first
    }

    private func simpleValue(_ uri: String, _ name: String) -> String? {
        (attribute(uri, name)?.1.stringValue ?? element(uri, name)?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func items(_ uri: String, _ name: String) -> [String] {
        guard let container = element(uri, name)?.children?.lazy.compactMap({ $0 as? XMLElement }).first else { return [] }
        return container.elements(forLocalName: "li", uri: Namespace.rdf).compactMap(\.stringValue)
    }

    private func setSimpleValue(_ value: String?, _ uri: String, _ name: String, prefix: String) {
        if let (parent, node) = attribute(uri, name) {
            guard let value else {
                parent.removeAttribute(forName: node.name!)
                return
            }
            node.stringValue = value
            return
        }
        if let element = element(uri, name) {
            guard let value else {
                element.detach()
                return
            }
            element.stringValue = value
            return
        }
        guard let value else { return }
        let qualifiedName = declare(uri, prefix: prefix, on: descriptions[0]) + ":" + name
        descriptions[0].addAttribute(XMLNode.attribute(withName: qualifiedName, uri: uri, stringValue: value) as! XMLNode)
    }

    private func setItems(_ values: [String], _ uri: String, _ name: String, prefix: String) {
        guard !values.isEmpty else {
            element(uri, name)?.detach()
            return
        }
        let property: XMLElement
        if let element = element(uri, name) {
            property = element
        } else {
            property = XMLElement(name: declare(uri, prefix: prefix, on: descriptions[0]) + ":" + name, uri: uri)
            descriptions[0].addChild(property)
        }
        let rdfPrefix = property.resolvePrefix(forNamespaceURI: Namespace.rdf) ?? descriptions[0].prefix ?? "rdf"
        let container: XMLElement
        if let existing = property.children?.lazy.compactMap({ $0 as? XMLElement }).first {
            container = existing
        } else {
            container = XMLElement(name: "\(rdfPrefix):Bag", uri: Namespace.rdf)
            property.addChild(container)
        }
        var remaining = values
        for item in container.elements(forLocalName: "li", uri: Namespace.rdf) {
            if let index = remaining.firstIndex(of: item.stringValue ?? "") {
                remaining.remove(at: index)
            } else {
                item.detach()
            }
        }
        for value in remaining {
            let item = XMLElement(name: "\(rdfPrefix):li", uri: Namespace.rdf)
            item.stringValue = value
            container.addChild(item)
        }
    }

    /// Returns the prefix of the namespace. It is declared when the document doesn't have it.
    private func declare(_ uri: String, prefix: String, on element: XMLElement) -> String {
        if let existing = element.resolvePrefix(forNamespaceURI: uri), !existing.isEmpty {
            return existing
        }
        var candidate = prefix
        var number = 1
        while element.resolveNamespace(forName: "\(candidate):x") != nil {
            candidate = "\(prefix)\(number)"
            number += 1
        }
        element.addNamespace(XMLNode.namespace(withName: candidate, stringValue: uri) as! XMLNode)
        return candidate
    }

    /// Whether the property is edited by the application.
    fileprivate static func isEditable(_ uri: String?, _ name: String) -> Bool {
        switch uri {
        case Namespace.xmp: name == "Rating" || name == "Label"
        case Namespace.dc: name == "subject"
        case Namespace.lr: name == "hierarchicalSubject"
        default: false
        }
    }

    private static func matches(_ node: XMLNode, _ uri: String, _ name: String) -> Bool {
        guard node.localName == name else { return false }
        if let nodeURI = node.uri {
            return nodeURI == uri
        }
        guard let prefix = node.prefix, let parent = node.parent as? XMLElement else { return false }
        return parent.resolveNamespace(forName: "\(prefix):\(name)")?.stringValue == uri
    }
}

/// The content of the document except for the properties which are edited by Sidecar.
/// It is read by XMLParser to find the problems of XMLDocument, e.g. it hides the text which only has the white spaces.
private final class UnknownContent: NSObject, XMLParserDelegate {
    enum Event: Equatable {
        case start(name: String, uri: String?, attributes: [String: Data])
        case end
        case text(Data)
        case comment(String)
        case instruction(String, String)
    }

    private(set) var events: [Event] = []
    private var text = ""
    private var namespaces: [String: [String]] = [:]
    /// The number of the open elements in the edited property.
    private var editedDepth = 0

    init(_ data: Data) throws {
        super.init()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = self
        guard parser.parse() else { throw parser.parserError ?? CocoaError(.fileReadCorruptFile) }
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
        namespaces[prefix, default: []].append(uri)
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        namespaces[prefix]?.removeLast()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if editedDepth > 0 || Sidecar.isEditable(namespaceURI, name) {
            editedDepth += 1
            return
        }
        append(
            .start(
                name: qualifiedName ?? name, uri: namespaceURI,
                attributes: attributes.filter { name, _ in
                    let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
                    return parts.count == 1 || !Sidecar.isEditable(namespaces[parts[0]]?.last, parts[1])
                }.mapValues { Data($0.utf8) }))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if editedDepth > 0 {
            editedDepth -= 1
        } else {
            append(.end)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if editedDepth == 0 {
            text += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, foundComment comment: String) {
        if editedDepth == 0 {
            append(.comment(comment))
        }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        if editedDepth == 0 {
            append(.instruction(target, data ?? ""))
        }
    }

    /// The white spaces between the elements are ignored because they change when a property is added or removed.
    private func append(_ event: Event) {
        var isValue = text.unicodeScalars.contains { !" \t\r\n".unicodeScalars.contains($0) }
        if !isValue, !text.isEmpty, event == .end, case .start(let name, let uri, _) = events.last {
            isValue = uri != Sidecar.Namespace.rdf || !name.hasSuffix("Description")
        }
        if isValue {
            events.append(.text(Data(text.utf8)))
        }
        text = ""
        events.append(event)
    }
}
