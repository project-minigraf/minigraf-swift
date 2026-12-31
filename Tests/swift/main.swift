// Run by CI (swift-test job): compiled together with the generated bindings and
// Sources/MinigrafKit into one module, linked against libminigraf_ffi.
import Foundation

var failures = 0
func check(_ condition: Bool, _ what: String, line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(what)")
        failures += 1
    }
}

func errorText(_ body: () throws -> Void) -> String {
    do {
        try body()
        return "no error"
    } catch let e as MiniGrafError {
        return e.message
    } catch {
        return "unexpected error"
    }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
let ref = "00000000-0000-4000-8000-000000000001"
let query = "(query [:find ?e ?n :where [?e :n ?n]])"

// Cursor (#462)
do {
    let db = try MiniGrafDb.openInMemory()
    for i in 0..<25 { _ = try db.execute(datalog: "(transact [[:e\(i) :n \(i)]])") }
    let all = try JSONSerialization.jsonObject(with: Data(try db.execute(datalog: query).utf8)) as! [String: Any]
    let expected = (all["results"] as! [[Any]]).count
    for size: Int32 in [1, 7, 1000] {
        let cursor = try db.query(datalog: query)
        check(cursor.vars() == ["?e", "?n"], "vars")
        var rows = 0
        try cursor.forEachBatch(size: size) { batch in
            let decoded = try JSONSerialization.jsonObject(with: Data(batch.utf8)) as! [[Any]]
            check(!decoded.isEmpty && decoded.count <= Int(size), "batch size")
            rows += decoded.count
        }
        check(rows == expected, "rows for batch size \(size)")
    }
    let fixed = try db.query(datalog: query)
    _ = try db.execute(datalog: "(transact [[:late :n 99]])")
    var fixedRows = 0
    try fixed.forEachBatch { fixedRows += (try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [[Any]]).count }
    check(fixedRows == 25, "cursor fixed at open")
    let closed = try db.query(datalog: query)
    closed.close()
    check(try closed.nextBatch(maxRows: 1) == nil, "closed cursor ends")
    check(errorText { _ = try db.query(datalog: "(transact [[:a :n 1]])") }.hasPrefix("[API-012]"), "API-012")
}

// Open options (#465)
do {
    let p = path("ro.graph")
    do {
        let db = try MiniGrafDb.open(path: p)
        _ = try db.execute(datalog: "(transact [[:a :n 1] [:b :n 2]])")
        try db.checkpoint()
    }
    let ro = try MiniGrafDb.openWithOptions(path: p, options: OpenOptions(readOnly: true, pageCacheSize: 16))
    let ro2 = try MiniGrafDb.openWithOptions(path: p, options: OpenOptions(readOnly: true))
    check(try ro.currentTxCount() == 1 && ro2.currentTxCount() == 1, "two read-only handles")
    check(errorText { _ = try ro.execute(datalog: "(transact [[:c :n 3]])") }.hasPrefix("[API-014]"), "API-014")
    check(errorText { _ = try MiniGrafDb.open(path: p) }.hasPrefix("[STG-02"), "writer refused")
    let missing = path("missing.graph")
    check(errorText { _ = try MiniGrafDb.openWithOptions(path: missing, options: OpenOptions(readOnly: true)) }.hasPrefix("[STG-042]"), "STG-042")
    check(!FileManager.default.fileExists(atPath: missing), "missing file not created")
}

// Fact log and log writer (#467)
do {
    let src = try MiniGrafDb.open(path: path("src.graph"))
    _ = try src.execute(datalog: #"(transact {:valid-from "2024-01-01" :valid-to "2025-01-01"} [[:alice :name "Alice"] [:alice :tag :t/admin]])"#)
    _ = try src.execute(datalog: "(transact [[:bob :friend #uuid \"\(ref)\"] [:bob :score 2.5]])")
    _ = try src.execute(datalog: #"(retract [[:alice :name "Alice"]])"#)

    func records(_ db: MiniGrafDb, _ filter: FactFilter = FactFilter()) throws -> [FactRecord] {
        var out: [FactRecord] = []
        try db.factLog(filter: filter).forEachRecord(batchSize: 2) { out.append($0) }
        return out
    }
    let recs = try records(src)
    check(recs.count == 5, "five records")
    check(recs.map(\.txCount) == recs.map(\.txCount).sorted(), "tx order")
    check(recs.first { $0.attribute == ":friend" }?.value == .ref(value: ref), "ref value")
    check(recs.first { $0.attribute == ":tag" }?.value == .keyword(value: ":t/admin"), "keyword value")
    check(recs.first { $0.attribute == ":score" }?.validTo == validTimeForever, "forever")
    check(try records(src, FactFilter(txFrom: 2, txTo: 2)).allSatisfy { $0.txCount == 2 }, "tx filter")
    check(errorText { _ = try src.factLog(filter: FactFilter(entities: ["alice"])) }.hasPrefix("[API-017]"), "API-017")

    let out = path("out.graph")
    let w = try MiniGrafLogWriter.create(path: out, options: OpenOptions())
    try w.append(record: recs[0])
    try w.appendBatch(records: Array(recs.dropFirst()))
    try w.advanceTxCount(txCount: try src.currentTxCount())
    check(try w.txCount() == 3, "writer tx_count")
    try w.finish()
    check(errorText { try w.finish() }.hasPrefix("[API-018]"), "API-018")
    let copy = try MiniGrafDb.openWithOptions(path: out, options: OpenOptions(readOnly: true))
    check(try copy.currentTxCount() == src.currentTxCount(), "copied tx count")
    check(try records(copy) == recs, "copied records")

    let hole = path("hole.graph")
    let h = try MiniGrafLogWriter.create(path: hole, options: OpenOptions())
    try h.appendBatch(records: recs.filter { $0.txCount != 2 })
    try h.advanceTxCount(txCount: 3)
    try h.finish()
    let hdb = try MiniGrafDb.openWithOptions(path: hole, options: OpenOptions(readOnly: true))
    check(Set(try records(hdb).map(\.txCount)) == [1, 3], "hole")

    let bad = path("bad.graph")
    let b = try MiniGrafLogWriter.create(path: bad, options: OpenOptions())
    try b.append(record: recs.last!)
    let order = errorText { try b.appendBatch(records: [recs.last!, recs.first!]) }
    check(order.hasPrefix("[API-015]") && order.hasSuffix("(batch index 1)"), "API-015 batch index")
    b.close()
    check(!b.isOpen(), "closed writer")
    check(!FileManager.default.fileExists(atPath: bad) && !FileManager.default.fileExists(atPath: bad + ".partial"), "abandoned build leaves no file")
    check(errorText { _ = try MiniGrafLogWriter.create(path: out, options: OpenOptions()) }.hasPrefix("[STG-043]"), "STG-043")
}

// #322: walCheckpointNever leaves the WAL when the handle closes.
do {
    let p = path("never.graph")
    do {
        let db = try MiniGrafDb.openWithOptions(path: p, options: OpenOptions(walCheckpointThreshold: walCheckpointNever))
        _ = try db.execute(datalog: "(transact [[:a :n 1]])")
    }
    check(FileManager.default.fileExists(atPath: p + ".wal"), "WAL kept on close")
}

// #549: a query that would hold more than queryMemoryLimit bytes throws QRY-012.
do {
    // A cartesian product holds one side in full.
    let product = "(query [:find ?a ?b :where [?a :n _] [?b :m _]])"
    let small = try MiniGrafDb.openWithOptions(path: path("small.graph"), options: OpenOptions(queryMemoryLimit: 64))
    _ = try small.execute(datalog: "(transact [[:a :n 1] [:b :m 2]])")
    var isQuery = false
    do { _ = try small.execute(datalog: product) } catch MiniGrafError.Query { isQuery = true }
    check(isQuery, "QRY-012 is a query error")
    check(errorText { _ = try small.execute(datalog: product) }.hasPrefix("[QRY-012]"), "QRY-012")
    let max = try MiniGrafDb.openWithOptions(path: path("max.graph"), options: OpenOptions(queryMemoryLimit: Int64.max))
    _ = try max.execute(datalog: "(transact [[:a :n 1] [:b :m 2]])")
    check(errorText { _ = try max.execute(datalog: product) } == "no error", "Int64.max is no limit")
}

// #181: prepared queries.
do {
    let db = try MiniGrafDb.openInMemory()
    _ = try db.execute(datalog: #"(transact [[:a :n 1] [:b :n 2] [:c :n 3] [:a :s "x"] [:a :f 2.5] [:a :w 2.0] [:a :t true] [:a :k :kw] [:a :z nil]])"#)
    func rows(_ json: String) -> [[Any]] {
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        return object?["results"] as? [[Any]] ?? []
    }
    let pq = try db.prepare(datalog: "(query [:find ?x :where [?e :n $n] [?e :n ?x]])")
    for n in 1...3 {
        let r = rows(try pq.execute(["n": n]))
        check(r.count == 1 && (r[0][0] as? NSNumber)?.intValue == n, "prepared row for \(n)")
    }
    check(rows(try pq.execute(["n": 9])).isEmpty, "no row for 9")

    let plain: [(String, (any MinigrafBindable)?)] = [
        (":n", Int64(1)), (":n", Int32(1)), (":s", "x"), (":f", 2.5), (":f", Float(2.5)),
        (":w", 2.0), (":t", true), (":z", nil),
    ]
    for (attr, value) in plain {
        let q = try db.prepare(datalog: "(query [:find ?e :where [?e \(attr) $v]])")
        check(rows(try q.execute(["v": value])).count == 1, "plain value for \(attr)")
    }

    let entity = rows(try db.execute(datalog: #"(query [:find ?e :where [?e :s "x"]])"#))[0][0] as! String
    let uuid = UUID(uuidString: entity)!
    check(rows(try db.prepare(datalog: "(query [:find ?x :where [$e :n ?x]])").execute(["e": uuid])).count == 1, "UUID in an entity slot")
    _ = try db.execute(datalog: "(transact [[:b :friend #uuid \"\(entity)\"]])")
    check(rows(try db.prepare(datalog: "(query [:find ?x :where [?x :friend $f]])").execute(["f": uuid])).count == 1, "UUID in a value slot")

    let typed: [(String, any MinigrafBindable)] = [
        ("(query [:find ?e :where [?e :k $v]])", MiniGrafValue.keyword(value: ":kw")),
        ("(query [:find ?x :where [$v :n ?x]])", MiniGrafValue.ref(value: entity)),
        ("(query [:find ?x :as-of $v :where [?e :n ?x]])", MiniGrafBindValue.txCount(value: 1)),
        ("(query [:find ?x :as-of $v :where [?e :n ?x]])", MiniGrafBindValue.timestamp(value: Int64.max)),
        ("(query [:find ?x :valid-at $v :where [:a :n ?x]])", MiniGrafBindValue.anyValidTime),
    ]
    for (q, value) in typed {
        check(!rows(try db.prepare(datalog: q).execute(["v": value])).isEmpty, "typed value in \(q)")
    }

    var seen = 0
    try pq.query(["n": 2]).forEachBatch(size: 1) { batch in
        seen += ((try JSONSerialization.jsonObject(with: Data(batch.utf8))) as? [[Any]])?.count ?? 0
    }
    check(seen == 1, "prepared cursor")

    var isApi = false
    do { _ = try pq.execute([:]) } catch MiniGrafError.Api { isApi = true }
    check(isApi, "a missing slot is an API error")
    check(errorText { _ = try pq.execute([:]) }.hasPrefix("[API-022]"), "API-022")
    check(errorText { _ = try pq.execute(["n": MiniGrafBindValue.txCount(value: 1)]) }.hasPrefix("[API-024]"), "API-024")
    check(errorText { _ = try db.prepare(datalog: "(query [:find ?v :where [?e $a ?v]])") }.hasPrefix("[API-023]"), "API-023")
    check(errorText { _ = try pq.execute(["n": MiniGrafBindValue.txCount(value: -1)]) }.hasPrefix("[API-017]"), "API-017")

    // #316: sets.
    let member = try db.prepare(datalog: "(query [:find ?e :where [?e :n ?n] [(in? ?n $s)]])")
    check(rows(try member.execute(["s": Set([1, 3])])).count == 2, "a Swift Set binds")
    check(rows(try member.execute(["s": Set<Int64>()])).isEmpty, "an empty set binds")
    check(rows(try member.execute(["s": MiniGrafValue.set(value: [.int64(value: 2), .int64(value: 2)])])).count == 1, "a typed set binds")
    _ = try db.execute(datalog: #"(transact [[:a :tags #{1 :k "x"}]])"#)
    let equal = try db.prepare(datalog: "(query [:find ?e :where [?e :tags $s]])")
    let tags: Set<MiniGrafValue> = [.int64(value: 1), .text(value: "x"), .keyword(value: ":k")]
    check(rows(try equal.execute(["s": tags])).count == 1, "a set equals a stored set")
    check(rows(try equal.execute(["s": Set<MiniGrafValue>([.int64(value: 1), .text(value: "x"), .text(value: ":k")])])).isEmpty, "a string is no keyword")
    let out = rows(try db.execute(datalog: "(query [:find ?t :where [:a :tags ?t]])"))
    check((out.first?.first as? [Any])?.count == 3, "a set is a JSON array")
    var records: [FactRecord] = []
    try db.factLog(filter: FactFilter(attributes: [":tags"])).forEachRecord(batchSize: 10) { records.append($0) }
    check(records.first?.value == .set(value: [.text(value: "x"), .int64(value: 1), .keyword(value: ":k")]), "a fact record holds the set")
    let refs = try db.prepare(datalog: "(query [:find ?x :where [$e :n ?x] [(in? $e $s)]])")
    check(rows(try refs.execute(["e": uuid, "s": Set([uuid])])).count == 1, "a UUID element is a ref")
    check(errorText { _ = try member.execute(["s": Set<MiniGrafValue>([.set(value: [])])]) }.hasPrefix("[API-021]"), "API-021")
}

// #180: user predicates and aggregates written in Swift.
final class IsEven: MiniGrafPredicate {
    func test(value: MiniGrafValue) throws -> Bool {
        guard case .int64(let n) = value else { throw MiniGrafUdfError.Failed(msg: "not an integer") }
        return n % 2 == 0
    }
}

/// Sums integers; `step` throws on `failOn`. One accumulator is used by one
/// query on one thread at a time, so its state needs no lock.
final class Total: MiniGrafAggregate {
    let failOn: Int64?
    init(failOn: Int64? = nil) { self.failOn = failOn }

    final class Sum: MiniGrafAccumulator, @unchecked Sendable {
        let failOn: Int64?
        var sum: Int64 = 0
        init(failOn: Int64?) { self.failOn = failOn }
        func step(value: MiniGrafValue) throws {
            guard case .int64(let n) = value else { throw MiniGrafUdfError.Failed(msg: "not an integer") }
            if n == failOn { throw MiniGrafUdfError.Failed(msg: "refused \(n)") }
            sum += n
        }
        func finish(count: Int64) throws -> MiniGrafValue { .int64(value: sum) }
    }

    func accumulator() throws -> MiniGrafAccumulator { Sum(failOn: failOn) }
}

final class Throws: MiniGrafPredicate {
    struct Own: Error, CustomStringConvertible { var description: String { "own error" } }
    func test(value: MiniGrafValue) throws -> Bool { throw Own() }
}

/// Calls the transaction whose statement runs it (minigraf#886) and counts
/// the calls refused with INT-001.
final class CallsItsTx: MiniGrafPredicate {
    let tx: MiniGrafWriteTransaction
    init(_ tx: MiniGrafWriteTransaction) { self.tx = tx }
    func test(value: MiniGrafValue) throws -> Bool {
        let refused = [
            errorText { _ = try tx.execute(datalog: "(query [:find ?n :where [?e :person/name ?n]])") },
            errorText { try tx.commit() },
            errorText { try tx.rollback() },
            errorText { _ = try tx.incomingRefs(target: "82958a33-8334-5ef8-ae38-de39ce3fab69", maxLinks: 2, maxRecords: 100) },
            errorText { _ = try tx.incomingRefs(target: "invalid", maxLinks: -1, maxRecords: -1) },
        ].allSatisfy { $0.hasPrefix("[INT-001]") }
        return refused && tx.isOpen()
    }
}

final class BadRef: MiniGrafAggregate {
    final class Acc: MiniGrafAccumulator {
        func step(value: MiniGrafValue) throws {}
        func finish(count: Int64) throws -> MiniGrafValue { .ref(value: "nope") }
    }
    func accumulator() throws -> MiniGrafAccumulator { Acc() }
}

/// Answers by querying the database it is registered on.
final class InGroup2: MiniGrafPredicate {
    let db: MiniGrafDb
    init(_ db: MiniGrafDb) { self.db = db }
    func test(value: MiniGrafValue) throws -> Bool {
        guard case .int64(let n) = value else { return false }
        return !udfRows(try db.execute(datalog: "(query [:find ?e :where [?e :n \(n)] [?e :g 2]])")).isEmpty
    }
}

/// Each call waits until a call from another thread arrives.
final class Rendezvous: MiniGrafPredicate, @unchecked Sendable {
    let lock = NSCondition()
    var arrived = 0
    func test(value: MiniGrafValue) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        arrived += 1
        lock.broadcast()
        let deadline = Date().addingTimeInterval(10)
        while arrived < 2 {
            if !lock.wait(until: deadline) { throw MiniGrafUdfError.Failed(msg: "the other query never arrived") }
        }
        return true
    }
}

func udfRows(_ json: String) -> [[Int]] {
    let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    let rows = object?["results"] as? [[Any]] ?? []
    return rows.map { $0.map { ($0 as? NSNumber)?.intValue ?? Int.min } }.sorted { $0.lexicographicallyPrecedes($1) }
}

func queryError(_ body: () throws -> Void) -> String {
    do {
        try body()
        return "no error"
    } catch MiniGrafError.Query(let msg) {
        return msg
    } catch {
        return "not a query error: \(error)"
    }
}

func udfDb() throws -> MiniGrafDb {
    let db = try MiniGrafDb.openInMemory()
    _ = try db.execute(datalog: "(transact [[:a :n 1] [:b :n 2] [:c :n 3] [:d :n 4] [:a :g 1] [:b :g 1] [:c :g 2] [:d :g 2]])")
    return db
}

do {
    let evenQuery = "(query [:find ?n :where [?e :n ?n] [(even? ?n)]])"

    let db = try udfDb()
    try db.registerPredicate(name: "even?", predicate: IsEven())
    check(udfRows(try db.execute(datalog: evenQuery)) == [[2], [4]], "a predicate filters rows")

    try db.registerAggregate(name: "total", aggregate: Total())
    check(udfRows(try db.execute(datalog: "(query [:find (total ?n) :where [?e :n ?n]])")) == [[10]], "an aggregate in :find")
    // A running total per group: 1, 1+2 in group 1; 3, 3+4 in group 2.
    let over = "(query [:find ?n (total ?n :over (:partition-by ?g :order-by ?n)) :where [?e :n ?n] [?e :g ?g]])"
    check(udfRows(try db.execute(datalog: over)) == [[1, 1], [2, 3], [3, 3], [4, 7]], "an aggregate with :over")

    var found: [[Int]] = []
    try db.query(datalog: evenQuery).forEachBatch(size: 1) { batch in
        found += ((try JSONSerialization.jsonObject(with: Data(batch.utf8))) as? [[NSNumber]] ?? []).map { $0.map(\.intValue) }
    }
    check(found.sorted { $0.lexicographicallyPrecedes($1) } == [[2], [4]], "a cursor calls a predicate")

    check(errorText { try db.registerPredicate(name: "even?", predicate: IsEven()) }.hasPrefix("[INT-040]"), "a name registers once")

    _ = try db.execute(datalog: #"(transact [[:e :n "x"]])"#)
    let failed = queryError { _ = try db.execute(datalog: evenQuery) }
    check(failed.hasPrefix("[QRY-014]") && failed.contains("not an integer"), "MiniGrafUdfError is QRY-014 with its message")

    let own = try udfDb()
    try own.registerPredicate(name: "broken?", predicate: Throws())
    check(queryError { _ = try own.execute(datalog: "(query [:find ?n :where [?e :n ?n] [(broken? ?n)]])") }
        == "[QRY-014] user function `broken?` failed: own error", "any Swift error is QRY-014 with its description")

    let step = try udfDb()
    try step.registerAggregate(name: "total", aggregate: Total(failOn: 2))
    let stepped = queryError { _ = try step.execute(datalog: "(query [:find (total ?n) :where [?e :n ?n]])") }
    check(stepped.hasPrefix("[QRY-014]") && stepped.contains("refused 2"), "a failing step is QRY-014")
    let cursorFailed = queryError {
        try step.query(datalog: "(query [:find (total ?n) :where [?e :n ?n]])").forEachBatch(size: 10) { _ in }
    }
    check(cursorFailed.hasPrefix("[QRY-014]"), "a failure in a cursor is QRY-014")

    let bad = try udfDb()
    try bad.registerAggregate(name: "bad", aggregate: BadRef())
    check(queryError { _ = try bad.execute(datalog: "(query [:find (bad ?n) :where [?e :n ?n]])") }.hasPrefix("[QRY-014]"),
          "a non-UUID ref from finish is QRY-014")

    let reentry = try udfDb()
    try reentry.registerPredicate(name: "g2?", predicate: InGroup2(reentry))
    check(udfRows(try reentry.execute(datalog: "(query [:find ?n :where [?e :n ?n] [(g2? ?n)]])")) == [[3], [4]],
          "a predicate queries the same database")

    let pq = try reentry.prepare(datalog: "(query [:find (total ?n) :where [?e :g $g] [?e :n ?n]])")
    check(errorText { _ = try pq.execute(["g": 1]) } != "no error", "an unregistered aggregate fails")
    try reentry.registerAggregate(name: "total", aggregate: Total())
    check(udfRows(try pq.execute(["g": 1])) == [[3]], "a prepared query sees functions registered before each run")
    var prepared: [String] = []
    try pq.query(["g": 2]).forEachBatch(size: 10) { prepared.append($0) }
    check(prepared == ["[[7]]"], "a prepared cursor calls an aggregate")

    // Each call waits until a call from the other thread arrives: this only
    // finishes if neither query holds a binding lock while the core runs.
    let shared = try udfDb()
    try shared.registerPredicate(name: "meet?", predicate: Rendezvous())
    let group = DispatchGroup()
    let outcomesLock = NSLock()
    var outcomes: [String] = []
    for _ in 0..<2 {
        group.enter()
        Thread.detachNewThread {
            let outcome = queryError { _ = try shared.execute(datalog: "(query [:find ?n :where [:a :n ?n] [(meet? ?n)]])") }
            outcomesLock.lock()
            outcomes.append(outcome)
            outcomesLock.unlock()
            group.leave()
        }
    }
    group.wait()
    check(outcomes == ["no error", "no error"], "two queries are in one predicate at once")
}

// #872: the override list, the new open options and the prepared setters.
do {
    check(Overridable.defaults == [.maxDerivedFacts, .maxResults, .maxIterations], "defaults from core")
    func rows(_ json: String) -> Int {
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        return (object?["results"] as? [Any])?.count ?? -1
    }
    func reachDb(_ name: String, _ options: OpenOptions = OpenOptions()) throws -> MiniGrafDb {
        let db = try MiniGrafDb.openWithOptions(path: path("\(name).graph"), options: options)
        _ = try db.execute(datalog: "(transact [[:a :edge :b] [:b :edge :c] [:c :edge :d] [:d :edge :e] [:p :v 1] [:q :v 1] [:r :v 2]])")
        _ = try db.execute(datalog: "(rule [(reach ?x ?y) [?x :edge ?y]])")
        _ = try db.execute(datalog: "(rule [(reach ?x ?y) [?x :edge ?z] (reach ?z ?y)])")
        return db
    }
    let reach = "(query [:find ?x ?y :where (reach ?x ?y)])"
    let grouped = "(query [:find ?v (count ?e) :where [?e :v ?v]])"
    let derivedKeyword = "(query [:find ?x ?y :where (reach ?x ?y) :max-derived-facts 100])"
    let memoryKeyword = "(query [:find ?x ?y :where (reach ?x ?y) :query-memory-limit 1000000])"
    let cases: [(String, [Overridable]?, Bool, Bool)] = [
        ("ov-absent", nil, true, false),
        ("ov-defaults", Overridable.defaults, true, false),
        ("ov-empty", [], false, false),
        ("ov-memory", [.queryMemoryLimit, .queryMemoryLimit], false, true),
        ("ov-all", [.maxDerivedFacts, .maxResults, .queryMemoryLimit, .maxIterations], true, true),
    ]
    for (name, list, derivedOk, memoryOk) in cases {
        let db = try reachDb(name, OpenOptions(allowOverrides: list))
        for (q, ok) in [(derivedKeyword, derivedOk), (memoryKeyword, memoryOk)] {
            if ok {
                check(rows(try db.execute(datalog: q)) == 10, "\(name) allows \(q)")
                _ = try db.query(datalog: q)
                _ = try db.prepare(datalog: q)
            } else {
                check(errorText { _ = try db.execute(datalog: q) }.hasPrefix("[API-025]"), "\(name) execute API-025")
                check(errorText { _ = try db.query(datalog: q) }.hasPrefix("[API-025]"), "\(name) query API-025")
                check(errorText { _ = try db.prepare(datalog: q) }.hasPrefix("[API-025]"), "\(name) prepare API-025")
            }
        }
    }

    let chunkPath = path("chunk.graph")
    do {
        let db = try MiniGrafDb.openWithOptions(path: chunkPath, options: OpenOptions(transactionChunkFacts: 2))
        let facts = (0..<10).map { "[:e\($0) :n \($0)]" }.joined()
        _ = try db.execute(datalog: "(transact [\(facts)])")
    }
    check(rows(try MiniGrafDb.open(path: chunkPath).execute(datalog: "(query [:find ?n :where [?e :n ?n]])")) == 10, "chunked transaction committed")
    check(errorText { _ = try MiniGrafDb.openWithOptions(path: path("bad-chunk.graph"), options: OpenOptions(transactionChunkFacts: -1)) }.hasPrefix("[API-017]"), "negative chunk API-017")

    check(rows(try reachDb("it-default").execute(datalog: reach)) == 10, "default rounds")
    check(errorText { _ = try reachDb("it-one", OpenOptions(maxIterations: 1)).execute(datalog: reach) }.hasPrefix("[INT-020]"), "maxIterations 1 INT-020")
    check(rows(try reachDb("it-max", OpenOptions(maxIterations: Int64.max)).execute(datalog: reach)) == 10, "Int64.max rounds")
    check(errorText { _ = try MiniGrafDb.openWithOptions(path: path("bad-it.graph"), options: OpenOptions(maxIterations: -1)) }.hasPrefix("[API-017]"), "negative maxIterations API-017")

    let out = path("ov-out.graph")
    let writer = try MiniGrafLogWriter.create(path: out, options: OpenOptions(allowOverrides: [], transactionChunkFacts: 2, maxIterations: 5))
    try writer.finish()
    check(FileManager.default.fileExists(atPath: out), "log writer takes the new options")

    // These setters still work when query-text overrides are disabled.
    let db = try reachDb("setters", OpenOptions(allowOverrides: []))
    let setters: [(String, (MiniGrafPreparedQuery, Int64) throws -> MiniGrafPreparedQuery, Int64, String)] = [
        (reach, { try $0.withMaxDerivedFacts(n: $1) }, 1, "[INT-020]"),
        (reach, { try $0.withMaxIterations(n: $1) }, 1, "[INT-020]"),
        (grouped, { try $0.withQueryMemoryLimit(bytes: $1) }, 16, "[QRY-012]"),
    ]
    for (q, setter, limit, code) in setters {
        let pq = try db.prepare(datalog: q)
        let before = rows(try pq.execute([:]))
        let derived = try setter(pq, limit)
        check(errorText { _ = try derived.execute([:]) }.hasPrefix(code), "derived \(code)")
        check(errorText { try derived.query([:]).forEachBatch(size: 100) { _ in } }.hasPrefix(code), "derived cursor \(code)")
        check(rows(try pq.execute([:])) == before, "receiver unchanged")
        check(rows(try setter(derived, Int64.max).execute([:])) == before, "Int64.max is no limit")
        check(errorText { _ = try setter(pq, -1) }.hasPrefix("[API-017]"), "negative setter API-017")
    }
    let pq = try db.prepare(datalog: reach)
    let chained = try pq.withMaxDerivedFacts(n: 1).withMaxIterations(n: 1).withMaxIterations(n: Int64.max)
    check(errorText { _ = try chained.execute([:]) }.hasPrefix("[INT-020]"), "earlier limit kept")
    check(rows(try chained.withMaxDerivedFacts(n: Int64.max).execute([:])) == 10, "last value applies")
}

// Write transactions (minigraf#824)
do {
    let names = "(query [:find ?n :where [?e :person/name ?n]])"
    func namesOf(_ json: String) -> [String] {
        let v = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        return (v["results"] as! [[Any]]).map { $0[0] as! String }.sorted()
    }
    let p = path("tx.graph")
    do {
        let db = try MiniGrafDb.open(path: p)
        _ = try db.execute(datalog: "(transact [[:alice :person/name \"Alice\"] [:bob :person/name \"Bob\"]])")
        let tx = try db.beginWrite()
        check(try tx.execute(datalog: "(transact [[:carol :person/name \"Carol\"]])") == "{\"ok\":true}", "staged ok")
        _ = try tx.execute(datalog: "(retract [[:bob :person/name \"Bob\"]])")
        check(namesOf(try tx.execute(datalog: names)) == ["Alice", "Carol"], "read your own writes")
        check(errorText { _ = try db.execute(datalog: names) }.hasPrefix("[INT-001]"), "INT-001 on the begin thread")
        try tx.commit()
        check(!tx.isOpen(), "finished")
        check(errorText { _ = try tx.execute(datalog: names) }.hasPrefix("[API-018]"), "API-018 execute")
        check(errorText { try tx.commit() }.hasPrefix("[API-018]"), "API-018 commit")
        try tx.rollback()

        try db.withWriteTransaction { t in
            _ = try t.execute(datalog: "(transact [[:dave :person/name \"Dave\"]])")
        }
        check(namesOf(try db.execute(datalog: names)) == ["Alice", "Carol"], "no commit on return")
        struct Boom: Error {}
        do {
            try db.withWriteTransaction { t in
                _ = try t.execute(datalog: "(transact [[:erin :person/name \"Erin\"]])")
                throw Boom()
            }
            check(false, "the throw passes through")
        } catch is Boom {}
        check(namesOf(try db.execute(datalog: names)) == ["Alice", "Carol"], "rolled back on a throw")
        let n = try db.withWriteTransaction(options: TxOptions(synchronous: .normal, chunkFacts: 2)) { t -> Int in
            for i in 0..<5 { _ = try t.execute(datalog: "(transact [[:p\(i) :person/name \"P\(i)\"]])") }
            try t.commit()
            return 5
        }
        check(n == 5, "the closure's result")
        check(errorText { _ = try db.beginWrite(options: TxOptions(chunkFacts: -1)) }.hasPrefix("[API-017]"), "negative chunkFacts")
    }
    let again = try MiniGrafDb.open(path: p)
    check(namesOf(try again.execute(datalog: names)).count == 7, "commits survive reopen")

    // minigraf#886: a user function calling its own transaction waited forever.
    let own = try MiniGrafDb.openInMemory()
    _ = try own.execute(datalog: "(transact [[:alice :person/name \"Alice\"] [:bob :person/name \"Bob\"]])")
    let tx = try own.beginWrite()
    try own.registerPredicate(name: "calls-tx?", predicate: CallsItsTx(tx))
    // A row passes only if every call was refused with INT-001 and isOpen was true.
    check(namesOf(try tx.execute(datalog: "(query [:find ?n :where [?e :person/name ?n] [(calls-tx? ?n)]])")) == ["Alice", "Bob"],
          "INT-001 for a user function calling its own transaction")
    check(tx.isOpen(), "the refused commit and rollback left it open")
    try tx.commit()
}

// Incoming references (minigraf#925)
do {
    let incomingPath = path("incoming.graph")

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

do {
    let update = """
        (update [:where [?e :task/status :draft]
            :retract [[?e :task/status :draft]] :assert [[?e $attr $next]]
            :max-work $work :max-writes $writes])
        """
    let status = "(query [:find ?s :where [?e :task/status ?s] :order-by [?s]])"
    let bindings: [String: (any MinigrafBindable)?] = [
        "attr": MiniGrafValue.keyword(value: ":task/status"),
        "next": MiniGrafValue.keyword(value: ":ready"), "work": 1000, "writes": 6,
    ]
    func statuses(_ value: String) -> String {
        "{\"results\":[[\"\(value)\"],[\"\(value)\"],[\"\(value)\"]],\"variables\":[\"?s\"]}"
    }
    let updatePath = path("updates.graph")
    do {
        let db = try MiniGrafDb.open(path: updatePath)
        check(errorText { _ = try db.execute(datalog: update) }.hasPrefix("[API-028]"), "explicit transaction required")
        try db.withWriteTransaction { tx in
            _ = try tx.execute(datalog: "(transact [[:a :task/status :draft] [:b :task/status :draft] [:c :task/status :draft]])")
            for (slot, cap, code) in [("work", 0, "QRY-016"), ("writes", 5, "QRY-017")] {
                var limited = bindings
                limited[slot] = cap
                check(errorText { _ = try tx.executeWith(update, limited) }.hasPrefix("[\(code)]"), code)
                check(try tx.execute(datalog: status) == statuses(":draft"), "failure keeps earlier statements")
            }
            var wrong = bindings
            wrong["attr"] = ":status"
            check(errorText { _ = try tx.executeWith(update, wrong) }.hasPrefix("[API-024]"), "attribute needs Keyword")
            check(try tx.executeWith(update, bindings) == "{\"ok\":true}", "retry")
            check(try tx.executeWith("(query [:find ?s :where [?e :task/status ?s] [(= ?s $wanted)]])",
                ["wanted": MiniGrafValue.keyword(value: ":ready")]) == statuses(":ready"), "typed query")
            _ = try tx.execute(datalog: "(update [:where [?e :task/status :ready] :assert [[?e :seen true]] :max-work 1000 :max-writes 3])")
            try tx.commit()
            check(errorText { _ = try tx.executeWith("invalid", ["bad": MiniGrafBindValue.entity(uuid: "invalid")]) }.hasPrefix("[API-018]"), "finished before conversion")
            check(errorText { _ = try tx.execute(datalog: update) }.hasPrefix("[API-018]"), "finished literal")
        }
    }
    let db = try MiniGrafDb.open(path: updatePath)
    check(try db.execute(datalog: status) == statuses(":ready"), "reopen")
    for explicit in [false, true] {
        try db.withWriteTransaction { tx in
            _ = try tx.executeWith("(update [:where [?e :task/status :ready] :retract [[?e :task/status :ready]] :max-work 1000 :max-writes 3])", [:])
            check(try tx.execute(datalog: status) == "{\"results\":[],\"variables\":[\"?s\"]}", "staged retraction")
            if explicit { try tx.rollback() }
        }
        check(try db.execute(datalog: status) == statuses(":ready"), "rollback and scope exit")
    }
    let target = "00000000-0000-0000-0000-000000000007"
    let text = "\"]) (transact [[:evil :n 1]])"
    let values: [MiniGrafValue] = [.ref(value: target), .keyword(value: ":" + target), .text(value: target), .text(value: text)]
    try db.withWriteTransaction { tx in
        _ = try tx.execute(datalog: "(transact [[:e :seed 1]])")
        for value in values {
            _ = try tx.executeWith("(update [:where [?e :seed 1] :assert [[?e :value $v]] :max-work 100 :max-writes 1])", ["v": value])
        }
        check(try tx.executeWith("(query [:find ?v :where [?e :value ?v] [(ref? ?v)]])", [:]) == "{\"results\":[[\"\(target)\"]],\"variables\":[\"?v\"]}", "Ref distinct")
        check(try tx.executeWith("(query [:find ?v :where [?e :value ?v] [(keyword? ?v)]])", [:]) == "{\"results\":[[\":\(target)\"]],\"variables\":[\"?v\"]}", "Keyword distinct")
        try tx.commit()
    }
    let log = try db.factLog(filter: FactFilter(attributes: [":value"]))
    let records = try log.nextBatch(maxRecords: 100)!
    check(Set(records.map { $0.value }) == Set(values), "stored Ref, Keyword and String remain distinct")
    log.close()

    final class UpdateCallback: MiniGrafPredicate {
        let tx: MiniGrafWriteTransaction
        init(_ tx: MiniGrafWriteTransaction) { self.tx = tx }
        func test(value: MiniGrafValue) throws -> Bool {
            let calls: [() throws -> Void] = [
                { _ = try self.tx.execute(datalog: "invalid") },
                { _ = try self.tx.executeWith("invalid", ["bad": MiniGrafBindValue.entity(uuid: "invalid")]) },
                { _ = try self.tx.incomingRefs(target: "invalid", maxLinks: -1, maxRecords: -1) },
                { try self.tx.commit() }, { try self.tx.rollback() },
            ]
            for call in calls {
                do { try call(); return false }
                catch let error as MiniGrafError {
                    if !error.message.hasPrefix("[INT-001]") { return false }
                }
            }
            return true
        }
    }
    try db.withWriteTransaction { tx in
        try db.registerPredicate(name: "update-callback?", predicate: UpdateCallback(tx))
        let query = "(query [:find ?s :where [?e :task/status ?s] [(update-callback? ?s)]])"
        check(try tx.execute(datalog: query) == statuses(":ready"), "execute callback reentry")
        check(try tx.executeWith(query, [:]) == statuses(":ready"), "executeWith callback reentry")
        _ = try tx.executeWith(update, bindings)
        try tx.commit()
    }
}

// Read and commit versions (minigraf#1031)
final class CallsBack: MiniGrafPredicate, @unchecked Sendable {
    var call: () throws -> Void = {}
    var texts: [String] = []
    func test(value: MiniGrafValue) throws -> Bool {
        texts.append(errorText(call))
        return true
    }
}

do {
    let numbers = "(query [:find ?n :where [?e :n ?n]])"
    let db = try MiniGrafDb.openInMemory()
    let empty = try db.query(datalog: numbers)
    check(try empty.snapshotVersion() == 0, "empty history")
    check(try empty.nextBatch(maxRows: 1) == nil, "no rows")
    check(try empty.snapshotVersion() == 0, "empty history after the end")
    _ = try db.execute(datalog: "(transact [[:a :n 1]])")
    _ = try db.execute(datalog: "(transact [[:b :n 2]])")
    let cursors = [
        try db.query(datalog: numbers),
        try db.prepare(datalog: numbers).query([:]),
        try db.query(datalog: "(query [:find ?n :as-of 1 :where [?e :n ?n]])"),
    ]
    let version: UInt64? = try db.withWriteTransaction { tx in
        _ = try tx.execute(datalog: "(transact [[:c :n 3]])")
        let version = try tx.commitWithVersion()
        check(errorText { _ = try tx.commitWithVersion() }.hasPrefix("[API-018]"), "finished commitWithVersion")
        return version
    }
    check(version == 3, "the commit's own number")
    for (cursor, expected) in zip(cursors, [2, 2, 1]) {
        check(try cursor.snapshotVersion() == 2, "version before a batch")
        var rows = 0
        try cursor.forEachBatch(size: 1) { _ in rows += 1 }
        check(rows == expected, "every row")
        check(try cursor.snapshotVersion() == 2, "version after the end")
        cursor.close()
        check(errorText { _ = try cursor.snapshotVersion() }.hasPrefix("[API-018]"), "version after close")
    }
    check(try db.query(datalog: numbers).snapshotVersion() == version, "a later read includes the commit")
    let none = try db.withWriteTransaction { tx in
        _ = try tx.execute(datalog: numbers)
        return try tx.commitWithVersion()
    }
    check(none == nil, "no facts, no version")

    let back = CallsBack()
    try db.registerPredicate(name: "version-callback?", predicate: back)
    let own = try db.query(datalog: "(query [:find ?n :where [:a :n ?n] [(version-callback? ?n)]])")
    back.call = { _ = try own.snapshotVersion() }
    check(try own.nextBatch(maxRows: 10) == "[[1]]", "the batch goes on")
    check(back.texts == ["the cursor is already reading a batch"], "a cursor's own batch")
    try db.withWriteTransaction { tx in
        _ = try tx.execute(datalog: "(transact [[:d :n 4]])")
        back.call = { _ = try tx.commitWithVersion() }
        _ = try tx.execute(datalog: "(query [:find ?n :where [:d :n ?n] [(version-callback? ?n)]])")
        check(back.texts.count == 2 && back.texts[1].hasPrefix("[INT-001]"), "a transaction's own statement")
        check(try tx.commitWithVersion() == 4, "still open")
    }
    back.call = {}
}

try? FileManager.default.removeItem(at: dir)
if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("all Swift checks passed")
