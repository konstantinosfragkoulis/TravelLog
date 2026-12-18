//
//  SQLiteStatementCacheTests.swift
//  TravelLogDataTests
//
//  `SQLiteConnection` caches prepared statements and, when full, evicts the
//  least recently used one. Pins that a flood of one-off statements past the
//  limit, interleaved with a hot statement, still
//  returns the right rows from every statement.
//

import Foundation
import Testing
@testable import TravelLog

struct SQLiteStatementCacheTests {

    @Test("statements past the cache limit keep returning the right rows")
    func evictionKeepsResultsRight() throws {
        let db = try SQLiteConnection(path: ":memory:", readOnly: false)
        try db.execute("CREATE TABLE t (k INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES (1, 'a'), (2, 'b'), (3, 'c');")
        for index in 0..<1_000 {
            // A one-off statement (its SQL text is new each time) ...
            let oneOff = try db.query("SELECT \(index) + ?", [.integer(1)])
            #expect(oneOff == [[.integer(Int64(index + 1))]])
            // ... and a hot one, used throughout.
            let hot = try db.query("SELECT v FROM t WHERE k = ?", [.integer(Int64(index % 3 + 1))])
            #expect(hot == [[.text(["a", "b", "c"][index % 3])]])
        }
        #expect(try db.scalarInt("SELECT count(*) FROM t") == 3)
        try db.close()
    }
}
