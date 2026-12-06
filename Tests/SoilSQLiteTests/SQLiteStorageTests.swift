import Foundation
import Soil
import Testing
@testable import SoilSQLite

@Suite("SQLite storage")
struct SQLiteStorageTests {

    private let base = Date(timeIntervalSince1970: 1000)

    private func time(_ offset: Double) -> Timestamp {
        base.addingTimeInterval(offset)
    }

    private func makeStorage() throws -> SQLiteStorage {
        try SQLiteStorage(errorHandler: { Issue.record($0) })
    }

    private var testTree: SampleTree {
        SampleTree(
            samples: (1...5).map { Sample(value: .integer($0), timestamp: time(Double($0))) },
            children: [
                "a": SampleTree(
                    samples: [Sample(value: .string("x"), timestamp: time(2)), Sample(value: .string("y"), timestamp: time(4))],
                    children: ["b": SampleTree(sample: Sample(value: .integer(9), timestamp: time(3)))]
                ),
                "c": SampleTree(children: ["d": SampleTree(sample: Sample(value: .double(1.5), timestamp: time(1)))]),
            ]
        )
    }

    /// Fill both storages with the same data, optionally using a proxy of the SQLite storage
    private func makeStorages(proxy: Bool = false) throws -> (SQLiteStorage, InMemorySynchronousStorage) {
        let root = try makeStorage()
        // Data outside of the proxy must not be visible
        root.accept(.integer(0), for: ["x"], at: time(1))
        root.accept(.integer(0), for: ["other", "root"], at: time(1))
        let storage = proxy ? root.storage(at: ["x", "y"]) : root.storage(at: ["other"])
        let reference = InMemorySynchronousStorage()
        storage.accept(testTree, for: ["root"])
        reference.accept(testTree, for: ["root"])
        return (storage, reference)
    }

    @Test("Same results as InMemorySynchronousStorage", arguments: [
        (nil, nil, nil, nil),
        (nil, nil, nil, 2),
        (nil, nil, 0, nil),
        (nil, 3.0, 0, 1),
        (nil, 3.5, nil, 2),
        (nil, 3.5, 1, 1),
        (1.0, nil, nil, 2),
        (1.0, 4.0, 1, nil),
        (1.0, 4.0, 1, 0),
        (4.0, 1.0, nil, 2),
        (4.0, 1.0, 0, nil),
        (2.0, 2.0, nil, nil),
    ] as [(Double?, Double?, Int?, Int?)])
    func sameResults(start: Double?, end: Double?, depth: Int?, limit: Int?) throws {
        let (storage, reference) = try makeStorages(proxy: true)
        for path: Path in [[], ["root"], ["root", "a"], ["root", "c"], ["missing"]] {
            let expected = reference.tree(for: path, from: start.map(time), to: end.map(time), depth: depth, limitPerNode: limit)
            let result = storage.tree(for: path, from: start.map(time), to: end.map(time), depth: depth, limitPerNode: limit)
            #expect(result.isEqual(to: expected), "\(path):\n\(result)\n!=\n\(expected)")
        }
    }

    @Test("Delete intervals", arguments: [
        (nil, nil, 0, nil),
        (nil, 3.0, 0, nil),
        (2.0, nil, nil, nil),
        (1.0, 4.0, 1, nil),
        (4.0, 1.0, nil, nil),
        (nil, nil, nil, nil),
        (nil, nil, 1, nil),
        (2.0, 2.0, nil, nil),
        (nil, nil, nil, 1),
        (nil, nil, nil, 0),
        (nil, 3.5, nil, 2),
        (1.0, nil, nil, 2),
        (1.0, 4.0, 1, 1),
        (4.0, 1.0, nil, 2),
        (nil, nil, 1, 10),
    ] as [(Double?, Double?, Int?, Int?)])
    func delete(start: Double?, end: Double?, depth: Int?, limit: Int?) throws {
        let (storage, reference) = try makeStorages(proxy: true)
        storage.delete(path: ["root"], from: start.map(time), to: end.map(time), depth: depth, limitPerNode: limit)
        reference.delete(path: ["root"], from: start.map(time), to: end.map(time), depth: depth, limitPerNode: limit)
        let expected = reference.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)
        let result = storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)
        #expect(result.isEqual(to: expected), "\(result)\n!=\n\(expected)")
    }

    @Test("Deleted sub-trees are removed")
    func deleteTree() throws {
        let (storage, _) = try makeStorages()
        storage.delete(path: ["root", "a"], from: nil, to: nil, depth: nil)
        #expect(storage.tree(for: ["root", "a"], from: nil, to: nil, depth: nil, limitPerNode: nil).children.isEmpty)
        storage.delete(path: [], from: nil, to: nil, depth: nil)
        let tree = storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)
        #expect(tree.isEmpty)
        #expect(tree.children.isEmpty)
        // Writing again after deleting works
        storage.accept(.integer(1), for: ["root", "a", "b"], at: time(1))
        #expect(storage.value(for: ["root", "a", "b"]) == .integer(1))
    }

    @Test("Value round trip", arguments: [
        Value.null,
        .integer(0), .integer(-1), .integer(.max), .integer(.min),
        .double(1.5), .double(-0.0), .double(.infinity), .double(.nan),
        .string(""), .string("Hello 🌍"), .string("a\0b"),
        .data(Data()), .data(Data([0, 1, 2, 255])),
        .path([]), .path(["a", "b/c", "d\\"]),
        .list([]), .list([.integer(-3), .string("x"), .null, .list([.double(2)])]),
        .map([:]), .map(["a": .path(["x"]), "b": .data(Data([1])), "c": .map(["d": .integer(300)])]),
        .list([.integer(.max), .integer(.min), .double(.infinity), .double(-.infinity), .double(-0.0), .double(0.1)]),
    ], Encoding.allCases)
    func roundTrip(value: Value, encoding: Encoding) throws {
        let storage = try SQLiteStorage(encoding: encoding.encoding, errorHandler: { Issue.record($0) })
        storage.accept(value, for: ["value"], at: time(1))
        let result = try #require(storage.value(for: ["value"]))
        if case .double(let double) = value, double.isNaN {
            #expect(result.doubleValue?.isNaN == true)
        } else {
            #expect(result == value)
            #expect(result.type == value.type)
        }
    }

    @Test("Timestamps are preserved exactly")
    func timestamps() throws {
        let storage = try makeStorage()
        let now = Date()
        storage.accept(.integer(1), for: ["a"], at: now)
        #expect(storage.sample(for: ["a"], beforeOrAt: now)?.timestamp == now)
        // Samples without a timestamp get the current time
        storage.accept(.integer(2), for: ["a"])
        #expect(storage.value(for: ["a"]) == .integer(2))
    }

    @Test("Same timestamp replaces the value")
    func replace() throws {
        let storage = try makeStorage()
        storage.accept(.integer(1), for: ["a"], at: time(1))
        storage.accept(.integer(2), for: ["a"], at: time(1))
        #expect(storage.samples(for: ["a"]) == [Sample(value: .integer(2), timestamp: time(1))])
    }

    @Test("Special characters in paths")
    func specialPaths() throws {
        let storage = try makeStorage()
        let paths: [Path] = [["a/b"], ["a", "b"], ["a\\"], ["a\\", "b"], ["a\\/"], [""], ["", ""], ["a0"], ["a", ""], ["ä", "🌍"]]
        for (index, path) in paths.enumerated() {
            storage.accept(.integer(index), for: path, at: time(1))
        }
        for (index, path) in paths.enumerated() {
            #expect(storage.value(for: path) == .integer(index), "\(path)")
            #expect(storage.tree(for: path, from: nil, to: nil, depth: 0, limitPerNode: nil).samples.count == 1)
        }
        let children = storage.childValues(of: ["a"])
        #expect(children == ["b": .integer(1), "": .integer(8)])
        let total = storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).totalNumberOfSamples
        #expect(total == paths.count)
    }

    @Test("Proxies store data below their path")
    func proxies() throws {
        let storage = try makeStorage()
        let app = storage.storage(at: ["app"])
        let nested = app.storage(at: ["a", "b"])
        #expect(nested.prefix == ["app", "a", "b"])
        nested.accept(.integer(1), for: [], at: time(1))
        nested.accept(.integer(2), for: ["c"], at: time(1))
        #expect(storage.value(for: ["app", "a", "b"]) == .integer(1))
        #expect(storage.value(for: ["app", "a", "b", "c"]) == .integer(2))
        #expect(app.value(for: ["a", "b", "c"]) == .integer(2))
        #expect(app.childValues(of: ["a", "b"]) == ["c": .integer(2)])

        // Deleting everything in a proxy keeps the other data
        storage.accept(.integer(3), for: ["other"], at: time(1))
        nested.delete(path: [], from: nil, to: nil, depth: nil)
        #expect(nested.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).isEmpty)
        #expect(storage.value(for: ["other"]) == .integer(3))
    }

    @Test("Ids form a tree")
    func idTable() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url)
            storage.accept(.integer(0), for: [], at: time(1))
            storage.accept(.integer(1), for: ["a/b", "c"], at: time(1))
            storage.accept(.integer(2), for: ["a/b", "d"], at: time(1))
        }
        let connection = try SQLiteConnection(path: url.path())
        let rows = try connection.prepare("SELECT id, parent, name FROM ids ORDER BY id").use { statement in
            var rows: [[String]] = []
            while try statement.step() {
                rows.append(["\(statement.int64(at: 0))", "\(statement.int64(at: 1))", statement.string(at: 2)])
            }
            return rows
        }
        #expect(rows == [["1", "0", "a/b"], ["2", "1", "c"], ["3", "1", "d"]])
        let rootValues = try connection.prepare(#"SELECT COUNT(*) FROM "values" WHERE id = 0"#).use { statement in
            try statement.step() ? statement.int(at: 0) : 0
        }
        #expect(rootValues == 1)
    }

    @Test("New ids are unique after reopening")
    func idsAfterReopen() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url)
            storage.accept(.integer(1), for: ["a", "b"], at: time(1))
            storage.accept(.integer(2), for: ["c"], at: time(1))
            storage.delete(path: [], from: nil, to: nil, depth: nil)
            storage.accept(.integer(3), for: ["a", "x"], at: time(1))
        }
        let storage = try SQLiteStorage(url: url, errorHandler: { Issue.record($0) })
        storage.accept(.integer(4), for: ["a", "y"], at: time(1))
        storage.accept(.integer(5), for: ["d", "e"], at: time(1))
        #expect(storage.childValues(of: ["a"]) == ["x": .integer(3), "y": .integer(4)])
        #expect(storage.value(for: ["d", "e"]) == .integer(5))
        #expect(storage.value(for: ["a", "b"]) == nil)
        #expect(storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).totalNumberOfSamples == 3)
    }

    private func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(filePath: url.path() + suffix))
        }
    }

    @Test("Data is persisted")
    func persistence() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url)
            storage.accept(testTree, for: ["root"])
        }
        let storage = try SQLiteStorage(url: url)
        let expected = InMemorySynchronousStorage()
        expected.accept(testTree, for: ["root"])
        let result = storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)
        #expect(result.isEqual(to: expected.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)))
    }

    @Test("Custom encodings are used for paths, lists and maps")
    func customEncoding() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        let values: [Value] = [.path(["a", "b"]), .list([.integer(1), .string("x")]), .map(["k": .double(2)]), .integer(3), .string("s"), .data(Data([1]))]
        do {
            let storage = try SQLiteStorage(url: url, encoding: PrefixedEncoding(), errorHandler: { Issue.record($0) })
            for (index, value) in values.enumerated() {
                storage.accept(value, for: ["\(index)"], at: time(1))
            }
            for (index, value) in values.enumerated() {
                #expect(storage.value(for: ["\(index)"]) == value)
            }
        }
        // Only the content of non-primitive values is stored with the custom encoding, without the top-level type
        #expect(try storedBlobs(in: url) == [
            PrefixedEncoding.prefix + Data(#"["a","b"]"#.utf8),
            PrefixedEncoding.prefix + Data(#"["integer",1,"string","x"]"#.utf8),
            PrefixedEncoding.prefix + Data(#"["k","double",2]"#.utf8),
        ])
    }

    @Test("Binary is the default encoding")
    func defaultEncoding() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url)
            storage.accept(.map(["a": .path(["x/y"]), "b": .double(.nan)]), for: ["a"], at: time(1))
        }
        let expected = try BinaryValueEncoding().encodeContent(of: .map(["a": .path(["x/y"]), "b": .double(.nan)]))
        #expect(try storedBlobs(in: url) == [expected])
    }

    @Test("Encoding errors are reported")
    func encodingErrors() throws {
        let errors = ErrorCollector()
        let storage = try SQLiteStorage(encoding: FailingEncoding(), errorHandler: { errors.append($0) })
        let tree = SampleTree(children: [
            "a": SampleTree(sample: Sample(value: .integer(1), timestamp: time(1))),
            "b": SampleTree(sample: Sample(value: .list([]), timestamp: time(1))),
        ])
        storage.accept(tree, for: [])
        #expect(errors.count == 1)
        // The write is rolled back entirely
        #expect(storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).isEmpty)
    }

    @Test("Decoded values must match the stored type")
    func decodedTypeMismatch() throws {
        let errors = ErrorCollector()
        let storage = try SQLiteStorage(encoding: WrongTypeEncoding(), errorHandler: { errors.append($0) })
        storage.accept(.list([]), for: ["a"], at: time(1))
        #expect(storage.value(for: ["a"]) == nil)
        #expect(errors.count == 1)
    }

    @Test("Values written with a different encoding are reported")
    func encodingMismatch() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url, encoding: JSONValueEncoding())
            storage.accept(.list([.integer(1)]), for: ["a"], at: time(1))
            storage.accept(.integer(2), for: ["b"], at: time(1))
        }
        let errors = ErrorCollector()
        let storage = try SQLiteStorage(url: url, encoding: BinaryValueEncoding(), errorHandler: { errors.append($0) })
        #expect(storage.value(for: ["a"]) == nil)
        #expect(errors.count == 1)
        // Primitive values don't depend on the encoding
        #expect(storage.value(for: ["b"]) == .integer(2))
    }

    /// Read the blobs of all paths, lists and maps from a database file, ordered by id
    private func storedBlobs(in url: URL) throws -> [Data] {
        let connection = try SQLiteConnection(path: url.path())
        return try connection.prepare(#"SELECT value FROM "values" WHERE type IN (5, 6, 7) ORDER BY id"#).use { statement in
            var blobs: [Data] = []
            while try statement.step() {
                blobs.append(statement.data(at: 0))
            }
            return blobs
        }
    }

    @Test("Usable as SOIL storage")
    func asyncAccess() async throws {
        let storage: any Storage = try makeStorage()
        await storage.accept(.integer(1), for: ["a"]).wait()
        #expect(await storage.currentValue(for: ["a"]) == .integer(1))
    }
}

/// The encodings to test
enum Encoding: CaseIterable {
    case json
    case compactJSON
    case binary

    var encoding: any ValueEncoding {
        switch self {
        case .json: JSONValueEncoding()
        case .compactJSON: CompactJSONValueEncoding()
        case .binary: BinaryValueEncoding()
        }
    }
}

/// Wraps the JSON encoding with a marker
@Suite("Batches and locking")
struct BatchTests {

    private let base = Date(timeIntervalSince1970: 1000)

    private func time(_ offset: Double) -> Timestamp {
        base.addingTimeInterval(offset)
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")
    }

    private func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(filePath: url.path() + suffix))
        }
    }

    private struct BatchError: Error {}

    @Test("Writes of a batch are visible within the batch and persisted")
    func batch() throws {
        let url = temporaryURL()
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url, errorHandler: { Issue.record($0) })
            let proxy = storage.storage(at: ["proxy"])
            let count = storage.batch {
                storage.accept(.integer(1), for: ["a", "b"], at: time(1))
                proxy.accept(.string("x"), for: ["c"], at: time(2))
                storage.accept(.integer(2), for: ["a", "b"], at: time(3))
                storage.delete(path: ["a", "b"], from: nil, to: time(1), depth: nil)
                // Reads of multiple nodes use the transaction of the batch
                #expect(storage.childValues(of: ["proxy"]) == ["c": .string("x")])
                return storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).totalNumberOfSamples
            }
            #expect(count == 2)
        }
        let storage = try SQLiteStorage(url: url, errorHandler: { Issue.record($0) })
        #expect(storage.samples(for: ["a", "b"]).map(\.value) == [.integer(2)])
        #expect(storage.value(for: ["proxy", "c"]) == .string("x"))
    }

    @Test("A failed write in a batch is rolled back alone")
    func failedWrite() throws {
        let errors = ErrorCollector()
        let storage = try SQLiteStorage(encoding: FailingEncoding(), errorHandler: { errors.append($0) })
        storage.batch {
            storage.accept(.integer(1), for: ["a"], at: time(1))
            // Fails after creating the node of the path
            storage.accept(.list([]), for: ["b", "c"], at: time(1))
            storage.accept(.integer(2), for: ["d"], at: time(1))
            #expect(storage.value(for: ["b", "c"]) == nil)
        }
        #expect(errors.count == 1)
        #expect(storage.childValues(of: []) == ["a": .integer(1), "d": .integer(2)])
        // The node of the failed write is removed
        #expect(storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).children.keys.sorted() == ["a", "d"])
    }

    @Test("Throwing from a batch rolls back all changes")
    func throwingBatch() throws {
        let storage = try SQLiteStorage(errorHandler: { Issue.record($0) })
        storage.accept(.integer(1), for: ["a"], at: time(1))
        #expect(throws: BatchError.self) {
            try storage.batch { () throws(BatchError) in
                storage.accept(.integer(2), for: ["a"], at: time(2))
                storage.accept(.integer(3), for: ["b", "c"], at: time(1))
                throw BatchError()
            }
        }
        #expect(storage.samples(for: ["a"]).map(\.value) == [.integer(1)])
        #expect(storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).children.keys.sorted() == ["a"])
        // The cached ids are still valid
        storage.accept(.integer(4), for: ["b", "d"], at: time(1))
        #expect(storage.childValues(of: ["b"]) == ["d": .integer(4)])
    }

    @Test("Nested batches are part of the outer batch")
    func nestedBatches() throws {
        let storage = try SQLiteStorage(errorHandler: { Issue.record($0) })
        #expect(throws: BatchError.self) {
            try storage.batch { () throws(BatchError) in
                storage.batch {
                    storage.accept(.integer(1), for: ["a"], at: time(1))
                }
                #expect(storage.value(for: ["a"]) == .integer(1))
                throw BatchError()
            }
        }
        #expect(storage.value(for: ["a"]) == nil)
        storage.batch {
            storage.batch {
                storage.accept(.integer(2), for: ["a"], at: time(1))
            }
        }
        #expect(storage.value(for: ["a"]) == .integer(2))
    }

    @Test("Batches wait for other threads")
    func concurrentBatches() async throws {
        let storage = try SQLiteStorage(errorHandler: { Issue.record($0) })
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<8 {
                group.addTask {
                    for index in 0..<50 {
                        storage.batch {
                            storage.accept(.integer(index), for: ["\(task)"], at: base.addingTimeInterval(Double(index)))
                            storage.accept(.integer(index), for: ["\(task)", "child"], at: base.addingTimeInterval(Double(index)))
                        }
                    }
                }
            }
        }
        #expect(storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil).totalNumberOfSamples == 8 * 50 * 2)
    }

    @Test("Exclusive locking prevents other connections", arguments: [SQLiteLockingMode.normal, .exclusive])
    func locking(mode: SQLiteLockingMode) throws {
        let url = temporaryURL()
        defer { removeDatabase(at: url) }
        do {
            let storage = try SQLiteStorage(url: url, lockingMode: mode, errorHandler: { Issue.record($0) })
            storage.accept(.integer(1), for: ["a"], at: time(1))
            switch mode {
            case .normal:
                let other = try SQLiteStorage(url: url)
                #expect(other.value(for: ["a"]) == .integer(1))
            case .exclusive:
                #expect(throws: SQLiteStorageError.self) {
                    try SQLiteStorage(url: url)
                }
            }
            #expect(storage.value(for: ["a"]) == .integer(1))
        }
        // The lock is released when the storage is released
        let storage = try SQLiteStorage(url: url, lockingMode: mode, errorHandler: { Issue.record($0) })
        #expect(storage.value(for: ["a"]) == .integer(1))
    }
}

private struct PrefixedEncoding: ValueEncoding {

    static let prefix = Data("custom".utf8)

    private let json = JSONValueEncoding()

    func encode(_ value: Value) throws -> Data {
        Self.prefix + (try json.encode(value))
    }

    func decode(_ data: Data) throws -> Value {
        try json.decode(withoutPrefix(data))
    }

    func encodeContent(of value: Value) throws -> Data {
        Self.prefix + (try json.encodeContent(of: value))
    }

    func decodeContent(_ data: Data, as type: ValueType) throws -> Value {
        try json.decodeContent(withoutPrefix(data), as: type)
    }

    private func withoutPrefix(_ data: Data) throws -> Data {
        guard data.starts(with: Self.prefix) else {
            throw SQLiteStorageError.invalidValue("Missing prefix")
        }
        return Data(data.dropFirst(Self.prefix.count))
    }
}

struct FailingEncoding: ValueEncoding {

    func encode(_ value: Value) throws -> Data {
        throw SQLiteStorageError.invalidValue("Encoding failed")
    }

    func decode(_ data: Data) throws -> Value {
        throw SQLiteStorageError.invalidValue("Decoding failed")
    }

    func encodeContent(of value: Value) throws -> Data {
        throw SQLiteStorageError.invalidValue("Encoding failed")
    }

    func decodeContent(_ data: Data, as type: ValueType) throws -> Value {
        throw SQLiteStorageError.invalidValue("Decoding failed")
    }
}

/// Decodes all values as `.null`
private struct WrongTypeEncoding: ValueEncoding {

    func encode(_ value: Value) throws -> Data {
        Data()
    }

    func decode(_ data: Data) throws -> Value {
        .null
    }

    func encodeContent(of value: Value) throws -> Data {
        Data()
    }

    func decodeContent(_ data: Data, as type: ValueType) throws -> Value {
        .null
    }
}

final class ErrorCollector: @unchecked Sendable {

    private let lock = NSLock()

    private var errors: [any Error] = []

    func append(_ error: any Error) {
        lock.withLock { errors.append(error) }
    }

    var count: Int {
        lock.withLock { errors.count }
    }
}
