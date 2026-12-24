import Foundation
import SiftSQLite
import XCTest

final class DatabaseTest: XCTestCase {
    func testRoundTripOfValues() throws {
        let db = try Database(path: ":memory:")
        try db.execute("CREATE TABLE t (a, b, c, d, e)")
        try db.execute("INSERT INTO t VALUES (?, ?, ?, ?, ?)", [1, 2.5, "日本語", Data([0, 1, 2]), String?.none])
        try db.execute("INSERT INTO t VALUES (2, 0, '', ?, 'x')", [Data()])

        let rows = try db.query("SELECT a, b, c, d, e FROM t ORDER BY a") { row in
            (row.int(0), row.double(1), row.string(2), row.data(3), row.optionalString(4))
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].0, 1)
        XCTAssertEqual(rows[0].1, 2.5)
        XCTAssertEqual(rows[0].2, "日本語")
        XCTAssertEqual(rows[0].3, Data([0, 1, 2]))
        XCTAssertNil(rows[0].4)
        XCTAssertEqual(rows[1].3, Data())
        XCTAssertEqual(rows[1].4, "x")
    }

    func testTransactionRollsBackOnError() throws {
        struct Failure: Error {}
        let db = try Database(path: ":memory:")
        try db.execute("CREATE TABLE t (a)")
        XCTAssertThrowsError(
            try db.transaction {
                try db.execute("INSERT INTO t VALUES (1)")
                try db.transaction { try db.execute("INSERT INTO t VALUES (2)") }
                throw Failure()
            })
        XCTAssertEqual(try db.queryOne("SELECT count(*) FROM t") { $0.int(0) }, 0)

        try db.transaction { try db.execute("INSERT INTO t VALUES (3)") }
        XCTAssertEqual(try db.queryOne("SELECT count(*) FROM t") { $0.int(0) }, 1)
    }

    func testNestedQueryWithSameStatement() throws {
        let db = try Database(path: ":memory:")
        try db.executeScript("CREATE TABLE t (a); INSERT INTO t VALUES (1); INSERT INTO t VALUES (2);")
        var pairs = 0
        try db.forEach("SELECT a FROM t") { _ in
            try db.forEach("SELECT a FROM t") { _ in pairs += 1 }
        }
        XCTAssertEqual(pairs, 4)
    }

    func testErrorContainsStatement() throws {
        let db = try Database(path: ":memory:")
        XCTAssertThrowsError(try db.execute("SELECT * FROM missing")) { error in
            XCTAssertTrue("\(error)".contains("missing"))
        }
    }

    func testRequiredExtensionsAreAvailable() throws {
        let db = try Database(path: ":memory:")
        try db.execute("CREATE VIRTUAL TABLE f USING fts5(x, content='', contentless_delete=1)")
        try db.execute("CREATE VIRTUAL TABLE r USING rtree(id, x0, x1, y0, y1)")
    }

    func testReaderSeesCommittedDataWhileWriting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("test.sqlite").path
        let writer = try Database(path: path)
        try writer.executeScript("CREATE TABLE t (a); INSERT INTO t VALUES (1);")
        let reader = try Database(path: path, readOnly: true)

        try writer.transaction {
            try writer.execute("INSERT INTO t VALUES (2)")
            XCTAssertEqual(try reader.queryOne("SELECT count(*) FROM t") { $0.int(0) }, 1)
        }
        XCTAssertEqual(try reader.queryOne("SELECT count(*) FROM t") { $0.int(0) }, 2)
    }
}
