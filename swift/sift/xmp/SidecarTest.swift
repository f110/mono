import Foundation
import SiftXMP
import XCTest

final class SidecarTest: XCTestCase {
    private static let darktable = """
        <?xml version="1.0" encoding="UTF-8"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 4.4.0-Exiv2">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:darktable="http://darktable.sf.net/"
            xmlns:foo="http://example.com/foo/"
           xmp:Rating="3"
           darktable:xmp_version="5"
           foo:bar="a &amp; b">
           <dc:subject>
            <rdf:Bag>
             <rdf:li>sunset</rdf:li>
             <rdf:li>海</rdf:li>
            </rdf:Bag>
           </dc:subject>
           <darktable:history>
            <rdf:Seq>
             <rdf:li
              darktable:num="0"
              darktable:operation="exposure"
              darktable:params="gz11eJ"/>
            </rdf:Seq>
           </darktable:history>
           <foo:empty/>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """

    private static let lightroom = """
        <?xpacket begin="\u{feff}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description r:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/">
           <tiff:Make>NIKON</tiff:Make>
          </r:Description>
          <r:Description r:about="" xmlns:xap="http://ns.adobe.com/xap/1.0/" xmlns:lr="http://ns.adobe.com/lightroom/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
           <xap:Rating>4</xap:Rating>
           <xap:Label>Red</xap:Label>
           <dc:subject><r:Bag><r:li>旅行</r:li><r:li>京都</r:li><r:li>寺</r:li></r:Bag></dc:subject>
           <lr:hierarchicalSubject><r:Bag><r:li>旅行|京都</r:li></r:Bag></lr:hierarchicalSubject>
          </r:Description>
         </r:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

    private func text(_ sidecar: Sidecar) -> String {
        String(decoding: sidecar.data, as: UTF8.self)
    }

    /// Ignores the order and the white spaces of the attributes.
    private func assertSameDocument(_ actual: String, _ expected: String, line: UInt = #line) throws {
        let documents = try [actual, expected].map { try XMLDocument(xmlString: $0, options: .nodePreserveAll).canonicalXMLStringPreservingComments(true) }
        XCTAssertEqual(documents[0], documents[1], line: line)
    }

    func testRead() throws {
        let darktable = try Sidecar(data: Data(Self.darktable.utf8)).values
        XCTAssertEqual(darktable.rating, 3)
        XCTAssertNil(darktable.label)
        XCTAssertEqual(darktable.keywords, ["sunset", "海"])

        let lightroom = try Sidecar(data: Data(Self.lightroom.utf8)).values
        XCTAssertEqual(lightroom.rating, 4)
        XCTAssertEqual(lightroom.label, "Red")
        XCTAssertEqual(lightroom.keywords, ["旅行", "京都", "寺"])
        XCTAssertEqual(lightroom.hierarchicalKeywords, ["旅行|京都"])
        XCTAssertEqual(lightroom.allKeywords, ["旅行|京都", "寺"])
    }

    func testDocumentWithoutChangeIsKept() throws {
        for source in [Self.darktable, Self.lightroom] {
            let sidecar = try Sidecar(data: Data(source.utf8))
            sidecar.apply(SidecarEdit(rating: sidecar.values.rating))
            XCTAssertEqual(text(sidecar), source)
        }
    }

    func testOnlyEditedPropertiesChange() throws {
        let sidecar = try Sidecar(data: Data(Self.darktable.utf8))
        sidecar.apply(SidecarEdit(rating: 5))
        try assertSameDocument(text(sidecar), Self.darktable.replacingOccurrences(of: "xmp:Rating=\"3\"", with: "xmp:Rating=\"5\""))

        let elements = try Sidecar(data: Data(Self.lightroom.utf8))
        elements.apply(SidecarEdit(rating: -1, label: .set("Blue")))
        try assertSameDocument(
            text(elements),
            Self.lightroom.replacingOccurrences(of: "<xap:Rating>4<", with: "<xap:Rating>-1<").replacingOccurrences(of: ">Red<", with: ">Blue<"))
    }

    func testUnknownFieldsAreKept() throws {
        let sidecar = try Sidecar(data: Data(Self.darktable.utf8))
        sidecar.apply(SidecarEdit(rating: 1, label: .set("Green"), addedKeywords: ["旅行|奈良"], removedKeywords: ["sunset"]))
        let result = text(sidecar)
        for part in ["darktable:params=\"gz11eJ\"", "darktable:xmp_version=\"5\"", "foo:bar=\"a &amp; b\"", "foo:empty"] {
            XCTAssertTrue(result.contains(part), "\(part) is lost: \(result)")
        }
        let values = try Sidecar(data: sidecar.data).values
        XCTAssertEqual(values.rating, 1)
        XCTAssertEqual(values.label, "Green")
        XCTAssertEqual(values.keywords, ["海", "旅行", "奈良"])
        XCTAssertEqual(values.hierarchicalKeywords, ["旅行|奈良"])
    }

    private func document(_ content: String, prologue: String = "", epilogue: String = "") -> String {
        """
        \(prologue)<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
        <rdf:Description rdf:about="" xmlns:foo="http://example.com/foo/" xmlns:xmp="http://ns.adobe.com/xap/1.0/" \(content)</rdf:Description>\
        </rdf:RDF></x:xmpmeta>\(epilogue)
        """
    }

    func testEscapedValuesAreKept() throws {
        let values = [
            "Tom&#39;s &amp; Bob": "Tom's & Bob", "it&#39;s &lt;ok&gt;": "it's <ok>", "a&#xA;b &amp; c": "a\nb & c", "a&#9;b": "a\tb", "a&#13;b": "a\rb",
            "a&#13;&#10;b": "a\r\nb", "a]]&gt;b": "a]]>b", "&quot;a&quot; &apos;b&apos;": "\"a\" 'b'", "&amp;amp; &amp;#39;": "&amp; &#39;", " a  b ": " a  b ",
            "&#x1F4F7; 海": "📷 海", "&amp;&#x301;&lt;&#x301;": "&\u{301}<\u{301}", "&#x85;&#x2028;&#xA0;": "\u{85}\u{2028}\u{a0}",
        ]
        for (escaped, value) in values {
            let source = document("foo:a=\"\(escaped)\" xmp:Rating=\"1\"><foo:b foo:c=\"\(escaped)\">\(escaped)</foo:b>")
            let sidecar = try Sidecar(data: Data(source.utf8))
            sidecar.apply(SidecarEdit(rating: 5, label: .set(value), addedKeywords: [value]))
            let result = try Sidecar(data: sidecar.data).values
            XCTAssertEqual(result.rating, 5, escaped)
            XCTAssertEqual(result.keywords.map { Array($0.utf8) }, [Array(value.utf8)], escaped)

            let written = try ValueReader(sidecar.data).values
            for key in ["rdf:Description@foo:a", "foo:b", "foo:b@foo:c"] {
                XCTAssertEqual(written[key].map { Array($0.utf8) }, Array(value.utf8), "\(key) \(escaped)")
            }
        }
    }

    func testWhiteSpaceValuesAreKept() throws {
        for (escaped, value) in [" ": " ", "&#xA;&#9;&#13;": "\n\t\r"] {
            let sidecar = try Sidecar(data: Data(document("foo:a=\"\(escaped)\" xmp:Rating=\"1\"><foo:b>\(escaped)</foo:b>").utf8))
            sidecar.apply(SidecarEdit(rating: 5))
            let written = try ValueReader(sidecar.data).values
            XCTAssertEqual(written["rdf:Description@foo:a"], value)
            XCTAssertEqual(written["foo:b"], value)
        }
    }

    func testCDATAIsKept() throws {
        let sidecar = try Sidecar(data: Data(document("xmp:Rating=\"1\"><foo:b>x<![CDATA[<raw> & ]]>y</foo:b>").utf8))
        sidecar.apply(SidecarEdit(rating: 5))
        XCTAssertEqual(try ValueReader(sidecar.data).values["foo:b"], "x<raw> & y")
    }

    func testOutsideOfRootIsKept() throws {
        let parts = [
            (["<!-- <x:xmpmeta sample -->", "<?sample?>"], ["<!-- </x:xmpmeta> -->"]),
            (["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<?sample <x:xmpmeta >?>"], ["<?sample </x:xmpmeta>?>"]),
            (["<?xpacket begin=\"\u{feff}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"], ["<?xpacket end=\"w\"?>"]),
        ]
        for (before, after) in parts {
            let source = document("xmp:Rating=\"1\">", prologue: before.joined(separator: "\n") + "\n", epilogue: "\n" + after.joined(separator: "\n"))
            let sidecar = try Sidecar(data: Data(source.utf8))
            sidecar.apply(SidecarEdit(rating: 5))
            XCTAssertEqual(try Sidecar(data: sidecar.data).values.rating, 5)
            let lines = text(sidecar).components(separatedBy: "\n")
            XCTAssertEqual(Array(lines.prefix(before.count)), before)
            XCTAssertEqual(Array(lines.suffix(after.count)), after)
        }
    }

    func testOtherEncoding() throws {
        let source = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n" + document("foo:a=\"海\" xmp:Rating=\"1\">")
        let sidecar = try Sidecar(data: try XCTUnwrap(source.data(using: .utf16)))
        sidecar.apply(SidecarEdit(rating: 5))
        XCTAssertEqual(text(sidecar).components(separatedBy: "\n").first, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        XCTAssertTrue(text(sidecar).contains("foo:a=\"海\""))
        XCTAssertEqual(try Sidecar(data: sidecar.data).values.rating, 5)
    }

    func testRatingOutOfRange() throws {
        for (text, rating) in ["nan": 0, "inf": 5, "-inf": -1, "1e300": 5, "-1e300": -1, "3.7": 3, "7": 5, "": 0, "x": 0] {
            XCTAssertEqual(try Sidecar(data: Data(document("xmp:Rating=\"\(text)\">").utf8)).values.rating, rating, text)
        }
    }

    func testClear() throws {
        let sidecar = try Sidecar(data: Data(Self.lightroom.utf8))
        sidecar.apply(SidecarEdit(rating: 0, label: .clear, removedKeywords: ["旅行|京都", "寺"]))
        XCTAssertEqual(try Sidecar(data: sidecar.data).values, SidecarValues())
        XCTAssertTrue(text(sidecar).contains("<tiff:Make>NIKON</tiff:Make>"))
    }

    func testEmptyDocument() throws {
        let sidecar = Sidecar()
        XCTAssertEqual(sidecar.values, SidecarValues())
        sidecar.apply(SidecarEdit(rating: 2, label: .set("赤 & <青>"), addedKeywords: ["海", "旅行|京都"]))
        let values = try Sidecar(data: sidecar.data).values
        XCTAssertEqual(values.rating, 2)
        XCTAssertEqual(values.label, "赤 & <青>")
        XCTAssertEqual(values.allKeywords, ["旅行|京都", "海"])
    }

    func testHierarchicalKeywords() {
        var values = SidecarEdit(addedKeywords: ["旅行|京都", "旅行|奈良", "海"]).apply(to: SidecarValues())
        XCTAssertEqual(values.keywords, ["旅行", "京都", "奈良", "海"])
        values = SidecarEdit(removedKeywords: ["旅行|京都"]).apply(to: values)
        XCTAssertEqual(values.keywords, ["旅行", "奈良", "海"])
        values = SidecarEdit(removedKeywords: ["奈良"]).apply(to: values)
        XCTAssertEqual(values.hierarchicalKeywords, [])
        XCTAssertEqual(values.keywords, ["旅行", "海"])
    }

    func testRestoringEdit() throws {
        func values(rating: Int = 0, label: String? = nil, _ keywords: [String] = [], _ hierarchicalKeywords: [String] = []) -> SidecarValues {
            var values = SidecarValues()
            (values.rating, values.label, values.keywords, values.hierarchicalKeywords) = (rating, label, keywords, hierarchicalKeywords)
            return values
        }
        let cases: [(before: SidecarValues, edit: SidecarEdit)] = [
            (values(rating: 2, label: "Red"), SidecarEdit(rating: 5, label: .clear)),
            (values(), SidecarEdit(label: .set("Blue"), addedKeywords: ["海", "旅行|京都"])),
            (values(["京都"]), SidecarEdit(addedKeywords: ["旅行|京都"])),
            (values(["海"], ["旅行|京都"]), SidecarEdit(removedKeywords: ["旅行|京都"])),
            (values(["旅行", "京都", "奈良"], ["旅行|京都", "旅行|奈良"]), SidecarEdit(removedKeywords: ["旅行"])),
        ]
        for (before, edit) in cases {
            let after = edit.apply(to: before)
            let restoring = try XCTUnwrap(SidecarEdit.restoring(before, from: after))
            let decoded = try JSONDecoder().decode(SidecarEdit.self, from: JSONEncoder().encode(restoring))
            let result = decoded.apply(to: after)
            XCTAssertEqual(result.rating, before.rating)
            XCTAssertEqual(result.label, before.label)
            XCTAssertEqual(result.keywords.sorted(), before.keywords.sorted())
            XCTAssertEqual(result.hierarchicalKeywords.sorted(), before.hierarchicalKeywords.sorted())
        }

        let restoring = try XCTUnwrap(SidecarEdit.restoring(values(["海"]), from: values(["海", "朝"])))
        XCTAssertEqual(restoring.apply(to: values(rating: 4, label: "Red", ["海", "朝", "外部"])), values(rating: 4, label: "Red", ["海", "外部"]))
        XCTAssertNil(SidecarEdit.restoring(values(rating: 3), from: values(rating: 3)))
    }

    func testBrokenDocument() {
        XCTAssertThrowsError(try Sidecar(data: Data("broken".utf8)))
        XCTAssertThrowsError(try Sidecar(data: Data("<a/>".utf8)))
    }

    func testWrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = Sidecar.url(for: directory.appendingPathComponent("DSC_0001.NEF"))
        XCTAssertEqual(url.lastPathComponent, "DSC_0001.NEF.xmp")

        try Sidecar.write([SidecarEdit(rating: 4), SidecarEdit(addedKeywords: ["海"])], to: url)
        let values = try Sidecar(data: Data(contentsOf: url)).values
        XCTAssertEqual(values.rating, 4)
        XCTAssertEqual(values.keywords, ["海"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["DSC_0001.NEF.xmp"])

        // The file which can't be parsed must not be overwritten.
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try Sidecar.write([SidecarEdit(rating: 1)], to: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("broken".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["DSC_0001.NEF.xmp"])

        // The character which can't be written to XML must not break the file.
        let original = Data(Self.darktable.utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try Sidecar.write([SidecarEdit(addedKeywords: ["a\u{1}b"])], to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["DSC_0001.NEF.xmp"])
    }
}

/// Reads the values without XMLDocument, which is used by the implementation.
private final class ValueReader: NSObject, XMLParserDelegate {
    private(set) var values: [String: String] = [:]
    private var path: [String] = []

    init(_ data: Data) throws {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw parser.parserError ?? CocoaError(.fileReadCorruptFile) }
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        path.append(name)
        for (attribute, value) in attributes {
            values["\(name)@\(attribute)"] = value
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        path.removeLast()
    }

    func parser(_ parser: XMLParser, foundCharacters text: String) {
        values[path.last!, default: ""] += text
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        values[path.last!, default: ""] += String(decoding: data, as: UTF8.self)
    }
}
