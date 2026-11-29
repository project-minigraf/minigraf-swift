// The consumer contract: in-memory and file-backed use, a reopen, prepared
// queries, set values, user functions, and the error type.
import XCTest
import Consumer
import MinigrafKit

final class ContractTests: XCTestCase {
    private func rows(_ json: String) throws -> [[Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        return try XCTUnwrap(object?["results"] as? [[Any]], "no results in \(json)")
    }

    func testInMemory() throws {
        let db = try MiniGrafDb.openInMemory()
        _ = try db.execute(datalog: #"(transact [[:alice :name "Alice"] [:alice :age 30]])"#)
        let r = try rows(db.execute(datalog: "(query [:find ?n ?a :where [?e :name ?n] [?e :age ?a]])"))
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r.first?.first as? String, "Alice")
        XCTAssertEqual((r.first?.last as? NSNumber)?.intValue, 30)
    }

    func testFileBackedSurvivesReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("consumer.graph").path

        do {
            let db = try openDatabase(path: path)
            _ = try db.execute(datalog: #"(transact [[:bob :name "Bob"]])"#)
            try db.checkpoint()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "no .graph file at \(path)")

        let reopened = try openDatabase(path: path)
        let r = try rows(reopened.execute(datalog: "(query [:find ?n :where [?e :name ?n]])"))
        XCTAssertEqual(r.first?.first as? String, "Bob", "file-backed database lost its data on reopen")
    }

    func testPreparedQuery() throws {
        let db = try MiniGrafDb.openInMemory()
        _ = try db.execute(datalog: #"(transact [[:alice :name "Alice"] [:bob :name "Bob"]])"#)
        let pq = try db.prepare(datalog: "(query [:find ?n :where [?e :name $name] [?e :name ?n]])")
        for name in ["Alice", "Bob"] {
            XCTAssertEqual(try rows(pq.execute(["name": name])).first?.first as? String, name)
        }
        let typed = try rows(pq.execute(["name": MiniGrafValue.text(value: "Alice")]))
        XCTAssertEqual(typed.first?.first as? String, "Alice", "a typed value binds")
    }

    func testSetValues() throws {
        let db = try MiniGrafDb.openInMemory()
        _ = try db.execute(datalog: #"(transact [[:alice :tags #{1 "x"}] [:alice :name "Alice"]])"#)
        let tags = try rows(db.execute(datalog: "(query [:find ?t :where [?e :tags ?t]])"))
        XCTAssertEqual((tags.first?.first as? [Any])?.count, 2, "a set value comes back as an array")
        let pq = try db.prepare(datalog: "(query [:find ?n :where [?e :tags ?t] [(in? 1 $s)] [?e :name ?n]])")
        XCTAssertEqual(try rows(pq.execute(["s": Set([1, 2])])).first?.first as? String, "Alice", "a set binds")
    }

    func testUserFunctions() throws {
        final class Adult: MiniGrafPredicate {
            func test(value: MiniGrafValue) throws -> Bool {
                guard case .int64(let age) = value else { throw MiniGrafUdfError.Failed(msg: "age is not an integer") }
                return age >= 18
            }
        }
        final class Product: MiniGrafAggregate {
            final class Acc: MiniGrafAccumulator, @unchecked Sendable {
                var product: Int64 = 1
                func step(value: MiniGrafValue) throws {
                    guard case .int64(let n) = value, n != 0 else { throw MiniGrafUdfError.Failed(msg: "zero") }
                    product *= n
                }
                func finish(count: Int64) throws -> MiniGrafValue { .int64(value: product) }
            }
            func accumulator() throws -> MiniGrafAccumulator { Acc() }
        }
        let db = try MiniGrafDb.openInMemory()
        _ = try db.execute(datalog: #"(transact [[:alice :name "Alice"] [:alice :age 30] [:bob :name "Bob"] [:bob :age 12]])"#)
        try db.registerPredicate(name: "adult?", predicate: Adult())
        try db.registerAggregate(name: "product", aggregate: Product())
        let adults = try rows(db.execute(datalog: "(query [:find ?n :where [?e :age ?a] [(adult? ?a)] [?e :name ?n]])"))
        XCTAssertEqual(adults.map { $0.first as? String }, ["Alice"])
        let product = try rows(db.execute(datalog: "(query [:find (product ?a) :where [?e :age ?a]])"))
        XCTAssertEqual((product.first?.first as? NSNumber)?.int64Value, 360)
        _ = try db.execute(datalog: "(transact [[:carol :age 0]])")
        XCTAssertThrowsError(try db.execute(datalog: "(query [:find (product ?a) :where [?e :age ?a]])")) { error in
            guard case MiniGrafError.Query(let msg) = error else { return XCTFail("threw \(error), not MiniGrafError.Query") }
            XCTAssertTrue(msg.hasPrefix("[QRY-014]") && msg.contains("zero"), msg)
        }
    }

    // minigraf#872: the override list, the new open options and a prepared setter.
    func testOverridesOptionsAndSetters() throws {
        XCTAssertEqual(Overridable.defaults, [.maxDerivedFacts, .maxResults, .maxIterations])
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("overrides-\(UUID().uuidString).graph").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try MiniGrafDb.openWithOptions(
            path: path,
            options: OpenOptions(allowOverrides: [], transactionChunkFacts: 2, maxIterations: 1000)
        )
        _ = try db.execute(datalog: "(transact [[:a :edge :b] [:b :edge :c] [:c :edge :d]])")
        _ = try db.execute(datalog: "(rule [(reach ?x ?y) [?x :edge ?y]])")
        _ = try db.execute(datalog: "(rule [(reach ?x ?y) [?x :edge ?z] (reach ?z ?y)])")
        XCTAssertThrowsError(try db.execute(datalog: "(query [:find ?x ?y :where (reach ?x ?y) :max-derived-facts 10])")) { error in
            guard case MiniGrafError.Api(let msg) = error else { return XCTFail("threw \(error), not MiniGrafError.Api") }
            XCTAssertTrue(msg.hasPrefix("[API-025]"), msg)
        }
        let pq = try db.prepare(datalog: "(query [:find ?x ?y :where (reach ?x ?y)])")
        let derived = try pq.withMaxIterations(n: 1)
        XCTAssertThrowsError(try derived.execute([:])) { error in
            XCTAssertTrue(String(describing: error).contains("[INT-020]"), "threw \(error)")
        }
        XCTAssertEqual(try rows(pq.execute([:])).count, 6)
    }

    // minigraf#824: write transactions through the package.
    func testWriteTransactions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("tx.graph").path
        let names = "(query [:find ?n :where [?e :name ?n]])"
        do {
            let db = try MiniGrafDb.open(path: path)
            _ = try db.execute(datalog: #"(transact [[:alice :name "Alice"]])"#)
            let tx = try db.beginWrite(options: TxOptions(chunkFacts: 1000))
            _ = try tx.execute(datalog: #"(transact [[:bob :name "Bob"]])"#)
            XCTAssertEqual(try rows(tx.execute(datalog: names)).count, 2, "the transaction reads its own write")
            try tx.commit()
            XCTAssertThrowsError(try tx.execute(datalog: names)) { error in
                XCTAssertTrue((error as? MiniGrafError)?.message.hasPrefix("[API-018]") ?? false, "\(error)")
            }
            struct Leave: Error {}
            XCTAssertThrowsError(try db.withWriteTransaction { t in
                _ = try t.execute(datalog: #"(transact [[:carol :name "Carol"]])"#)
                throw Leave()
            })
            XCTAssertEqual(try rows(db.execute(datalog: names)).count, 2, "a throw rolls back")
        }
        let reopened = try MiniGrafDb.open(path: path)
        XCTAssertEqual(try rows(reopened.execute(datalog: names)).count, 2, "the commit survives reopen")
    }

    func testErrorType() throws {
        let db = try MiniGrafDb.openInMemory()
        XCTAssertThrowsError(try db.execute(datalog: "(nosuchcommand [])")) { error in
            XCTAssertTrue(error is MiniGrafError, "threw \(type(of: error)), not MiniGrafError")
            let text = String(describing: error)
            XCTAssertNotNil(text.range(of: #"\[[A-Z]{3}-\d{3}\]"#, options: .regularExpression),
                            "the error has no code: \(text)")
        }
    }

    func testIncomingRefs() throws {
        func check(_ condition: Bool, _ message: String) { XCTAssertTrue(condition, message) }
        func errorText(_ body: () throws -> Void) -> String {
            do { try body(); return "no error" }
            catch let error as MiniGrafError { return error.message }
            catch { return "unexpected error" }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let incomingPath = dir.appendingPathComponent("incoming.graph").path

        let target = "82958a33-8334-5ef8-ae38-de39ce3fab69"
        let source = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let expected: Set<IncomingRef> = [IncomingRef(source: source, attribute: ":edge"), IncomingRef(source: source, attribute: ":other")]
        let setup = """
            (transact [[#uuid "\(source)" :edge #uuid "\(target)"]
              [#uuid "\(source)" :other #uuid "\(target)"] [:alias :edge :target]])
            """
        func complete(_ tx: MiniGrafWriteTransaction) throws -> Set<IncomingRef> {
            switch try tx.incomingRefs(target: target.uppercased(), maxLinks: 2, maxRecords: 100) {
            case .complete(let links, let recordsExamined):
                check(recordsExamined >= 2 && recordsExamined <= 100, "bounded record count")
                return Set(links)
            case .exhausted:
                check(false, "expected complete")
                return []
            }
        }
        let memory = try MiniGrafDb.openInMemory()
        let tx = try memory.beginWrite()
        if case .complete(let links, let recordsExamined) = try tx.incomingRefs(target: target, maxLinks: 0, maxRecords: 0) {
            check(links.isEmpty && recordsExamined == 0, "complete-empty")
        } else { check(false, "expected complete-empty") }
        _ = try tx.execute(datalog: setup)
        let limits: [(Int64, Int64, IncomingRefBudget)] = [(1, 100, .links), (2, 1, .records), (0, 0, .records)]
        for (links, records, budget) in limits {
            switch try tx.incomingRefs(target: target, maxLinks: links, maxRecords: records) {
            case .complete:
                check(false, "expected exhaustion")
            case .exhausted(let actual, let recordsExamined):
                check(actual == budget && recordsExamined <= records, "typed exhaustion")
            }
        }
        check(try complete(tx) == expected, "retry includes both scalar refs, excluding Keyword")
        let invalid: [(String, Int64, Int64)] = [("invalid", 2, 100), (target, -1, 100), (target, 2, -1)]
        for (id, links, records) in invalid {
            check(errorText { _ = try tx.incomingRefs(target: id, maxLinks: links, maxRecords: records) }.hasPrefix("[API-017]"), "invalid arguments")
        }
        check(try complete(tx) == expected, "invalid arguments leave earlier writes")
        try tx.rollback()
        check(errorText { _ = try tx.incomingRefs(target: "invalid", maxLinks: -1, maxRecords: -1) }.hasPrefix("[API-018]"), "finished before validation")
        try memory.withWriteTransaction { t in
            if case .complete(let links, _) = try t.incomingRefs(target: target, maxLinks: 0, maxRecords: 0) {
                check(links.isEmpty, "rollback discarded references")
            } else { check(false, "expected complete-empty after rollback") }
        }
        do {
            let db = try MiniGrafDb.open(path: incomingPath)
            try db.withWriteTransaction { t in
                _ = try t.execute(datalog: setup)
                check(try complete(t) == expected, "lookup in withWriteTransaction")
                try t.commit()
                check(errorText { _ = try t.incomingRefs(target: target, maxLinks: 2, maxRecords: 100) }.hasPrefix("[API-018]"), "finished after commit")
            }
        }
        let reopened = try MiniGrafDb.open(path: incomingPath)
        try reopened.withWriteTransaction { t in
            check(try complete(t) == expected, "commit survives reopen")
            _ = try t.execute(datalog: "(retract [[#uuid \"\(source)\" :edge #uuid \"\(target)\"]])")
            check(try complete(t) == [IncomingRef(source: source, attribute: ":other")], "staged retraction hides committed link")
        }
        try reopened.withWriteTransaction { t in
            check(try complete(t) == expected, "scope rollback restores links")
        }
    }

    func testIncomingRefsReentry() throws {
        final class CallsItsTx: MiniGrafPredicate {
            let tx: MiniGrafWriteTransaction
            init(_ tx: MiniGrafWriteTransaction) { self.tx = tx }
            func test(value: MiniGrafValue) throws -> Bool {
                let arguments: [(String, Int64, Int64)] = [
                    ("82958a33-8334-5ef8-ae38-de39ce3fab69", 2, 100), ("invalid", -1, -1),
                ]
                for (target, links, records) in arguments {
                    do {
                        _ = try tx.incomingRefs(target: target, maxLinks: links, maxRecords: records)
                        return false
                    } catch let error as MiniGrafError {
                        if !error.message.hasPrefix("[INT-001]") { return false }
                    }
                }
                return tx.isOpen()
            }
        }
        let db = try MiniGrafDb.openInMemory()
        _ = try db.execute(datalog: "(transact [[:probe :n 1]])")
        try db.withWriteTransaction { tx in
            try db.registerPredicate(name: "incoming?", predicate: CallsItsTx(tx))
            XCTAssertEqual(try rows(tx.execute(datalog: "(query [:find ?n :where [?e :n ?n] [(incoming? ?n)]])")).count, 1)
            try tx.commit()
        }
    }
}
