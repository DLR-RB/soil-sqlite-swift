import Foundation
import Soil
import Testing
@testable import SoilSQLite

@Suite("SQLite file storage")
struct SQLiteFileStorageTests {

    private let base = Date(timeIntervalSince1970: 1000)

    /// The minimum file size used in the tests
    private let minimumSize = 16

    private let large = Data((0..<100).map { UInt8($0) })

    private let small = Data([1, 2, 3])

    private func time(_ offset: Double) -> Timestamp {
        base.addingTimeInterval(offset)
    }

    /// A temporary database file and file directory, which are removed when the test ends
    private final class Location {

        let url = FileManager.default.temporaryDirectory.appending(path: "soil-\(UUID().uuidString).sqlite")

        let directory = FileManager.default.temporaryDirectory.appending(path: "soil-files-\(UUID().uuidString)", directoryHint: .isDirectory)

        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).sorted()
        }

        deinit {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(filePath: url.path() + suffix))
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeStorage(at location: Location, fileTypes: FileValueTypes = .data, encoding: any ValueEncoding = BinaryValueEncoding(), errorHandler: (@Sendable (any Error) -> Void)? = { Issue.record($0) }) throws -> SQLiteFileStorage {
        try SQLiteFileStorage(url: location.url, directory: location.directory, fileTypes: fileTypes, minimumFileSize: minimumSize, encoding: encoding, errorHandler: errorHandler)
    }

    /// The codes in the `type` column, ordered by time
    private func storedTypes(in location: Location) throws -> [Int64] {
        let connection = try SQLiteConnection(path: location.url.path(percentEncoded: false))
        return try connection.prepare(#"SELECT type FROM "values" ORDER BY time"#).use { statement in
            var types: [Int64] = []
            while try statement.step() {
                types.append(statement.int64(at: 0))
            }
            return types
        }
    }

    /// Large and small values of all types which can be stored in files
    private var largeAndSmallValues: [(large: Value, small: Value)] {
        let longText = String(repeating: "äb/", count: 20)
        return [
            (.data(large), .data(small)),
            (.string(longText), .string("x")),
            (.path(Path(repeating: longText, count: 2)), .path(["a"])),
            (.list((0..<50).map { .integer($0) }), .list([.integer(1)])),
            (.map(["key": .string(longText)]), .map([:])),
        ]
    }

    @Test("Large data is stored in files")
    func largeData() throws {
        let location = Location()
        let storage = try makeStorage(at: location)
        storage.accept(.data(large), for: ["large"], at: time(1))
        storage.accept(.data(small), for: ["small"], at: time(1))
        storage.accept(.string(String(repeating: "x", count: 100)), for: ["string"], at: time(1))
        #expect(location.files.count == 1)
        #expect(storage.value(for: ["large"]) == .data(large))
        #expect(storage.value(for: ["small"]) == .data(small))
        #expect(storage.childValues(of: []).count == 3)
    }

    @Test("Selected types are stored in files", arguments: [false, true])
    func selectedTypes(json: Bool) throws {
        let location = Location()
        let encoding: any ValueEncoding = json ? JSONValueEncoding() : BinaryValueEncoding()
        let storage = try makeStorage(at: location, fileTypes: .all, encoding: encoding)
        for (index, pair) in largeAndSmallValues.enumerated() {
            storage.accept(pair.large, for: ["large", "\(index)"], at: time(Double(index)))
            storage.accept(pair.small, for: ["small", "\(index)"], at: time(Double(index) + 0.5))
        }
        #expect(location.files.count == largeAndSmallValues.count)
        for (index, pair) in largeAndSmallValues.enumerated() {
            #expect(storage.value(for: ["large", "\(index)"]) == pair.large)
            #expect(storage.value(for: ["small", "\(index)"]) == pair.small)
        }
        // Large values use the type code plus 100, small values the plain type code
        #expect(try storedTypes(in: location) == [104, 4, 103, 3, 105, 5, 106, 6, 107, 7])
    }

    @Test("Types which are not selected are stored in the database")
    func unselectedTypes() throws {
        let location = Location()
        let storage = try makeStorage(at: location)
        for (index, pair) in largeAndSmallValues.enumerated() {
            storage.accept(pair.large, for: ["\(index)"], at: time(Double(index)))
        }
        // Only the data is stored in a file
        #expect(location.files.count == 1)
        #expect(try storedTypes(in: location) == [104, 3, 5, 6, 7])
        for (index, pair) in largeAndSmallValues.enumerated() {
            #expect(storage.value(for: ["\(index)"]) == pair.large)
        }
    }

    @Test("Values in files remain readable after changing the selected types")
    func changedTypes() throws {
        let location = Location()
        let text = Value.string(String(repeating: "x", count: 100))
        do {
            let storage = try makeStorage(at: location, fileTypes: [.data, .string])
            storage.accept(text, for: ["a"], at: time(1))
            storage.accept(text, for: ["b"], at: time(2))
            #expect(location.files.count == 2)
        }
        let storage = try makeStorage(at: location, fileTypes: [])
        #expect(storage.value(for: ["a"]) == text)
        // Replacing a value removes its file, even if the type is no longer selected
        storage.accept(text, for: ["a"], at: time(1))
        #expect(location.files.count == 1)
        #expect(storage.value(for: ["a"]) == text)
        storage.delete(path: ["b"], from: nil, to: nil, depth: nil)
        #expect(location.files.isEmpty)
        #expect(try storedTypes(in: location) == [3])
    }

    @Test("Same results as InMemorySynchronousStorage", arguments: [
        (nil, nil, nil, nil),
        (nil, 3.5, nil, 2),
        (1.0, 4.0, 1, nil),
        (4.0, 1.0, nil, 2),
        (nil, nil, nil, 2),
    ] as [(Double?, Double?, Int?, Int?)])
    func sameResults(start: Double?, end: Double?, depth: Int?, limit: Int?) throws {
        let location = Location()
        let storage = try makeStorage(at: location).storage(at: ["proxy"])
        let reference = InMemorySynchronousStorage()
        let tree = SampleTree(
            samples: (1...5).map { Sample(value: .data(Data(repeating: UInt8($0), count: $0 * 10)), timestamp: time(Double($0))) },
            children: ["a": SampleTree(samples: [
                Sample(value: .data(large), timestamp: time(2)),
                Sample(value: .integer(1), timestamp: time(3)),
            ])]
        )
        storage.accept(tree, for: [])
        reference.accept(tree, for: [])
        let start = start.map(time)
        let end = end.map(time)
        let result = storage.tree(for: [], from: start, to: end, depth: depth, limitPerNode: limit)
        let expected = reference.tree(for: [], from: start, to: end, depth: depth, limitPerNode: limit)
        #expect(result.isEqual(to: expected), "\(result)\n!=\n\(expected)")

        storage.delete(path: [], from: start, to: end, depth: depth, limitPerNode: limit)
        reference.delete(path: [], from: start, to: end, depth: depth, limitPerNode: limit)
        let remaining = storage.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)
        #expect(remaining.isEqual(to: reference.tree(for: [], from: nil, to: nil, depth: nil, limitPerNode: nil)))
        // Only the files of remaining values are kept
        #expect(location.files.count == largeValues(in: remaining))
    }

    /// Count the data values which are stored in files
    private func largeValues(in tree: SampleTree) -> Int {
        let count = tree.samples.count { sample in
            guard case .data(let data) = sample.value else {
                return false
            }
            return data.count >= minimumSize
        }
        return tree.children.values.reduce(count) { $0 + largeValues(in: $1) }
    }

    @Test("Replaced values remove their files")
    func replace() throws {
        let location = Location()
        let storage = try makeStorage(at: location)
        storage.accept(.data(large), for: ["a"], at: time(1))
        let first = location.files
        storage.accept(.data(large + large), for: ["a"], at: time(1))
        #expect(location.files.count == 1)
        #expect(location.files != first)
        storage.accept(.integer(1), for: ["a"], at: time(1))
        #expect(location.files.isEmpty)
        #expect(storage.samples(for: ["a"]).map(\.value) == [.integer(1)])
    }

    @Test("Deleting values removes their files")
    func delete() throws {
        let location = Location()
        let storage = try makeStorage(at: location)
        storage.accept(.data(large), for: ["a", "b"], at: time(1))
        storage.accept(.data(large), for: ["a", "b"], at: time(2))
        storage.accept(.data(large), for: ["a"], at: time(1))
        #expect(location.files.count == 3)
        storage.delete(path: ["a", "b"], from: nil, to: time(1), depth: nil)
        #expect(location.files.count == 2)
        storage.delete(path: [], from: nil, to: nil, depth: nil)
        #expect(location.files.isEmpty)
    }

    @Test("Rolled back batches remove new files and keep deleted files")
    func throwingBatch() throws {
        struct BatchError: Error {}
        let location = Location()
        let storage = try makeStorage(at: location)
        storage.accept(.data(large), for: ["a"], at: time(1))
        let files = location.files
        #expect(throws: BatchError.self) {
            try storage.batch { () throws(BatchError) in
                storage.accept(.data(large), for: ["b"], at: time(1))
                storage.delete(path: ["a"], from: nil, to: nil, depth: nil)
                #expect(location.files.count == 2)
                #expect(storage.value(for: ["b"]) == .data(large))
                throw BatchError()
            }
        }
        #expect(location.files == files)
        #expect(storage.value(for: ["a"]) == .data(large))
        #expect(storage.value(for: ["b"]) == nil)
    }

    @Test("A failed write in a batch removes only its own files")
    func failedWrite() throws {
        let location = Location()
        let errors = ErrorCollector()
        let storage = try makeStorage(at: location, encoding: FailingEncoding(), errorHandler: { errors.append($0) })
        storage.batch {
            storage.accept(.data(large), for: ["a"], at: time(1))
            // The file is written before the list fails to encode
            storage.accept(SampleTree(samples: [
                Sample(value: .data(large), timestamp: time(1)),
                Sample(value: .list([]), timestamp: time(2)),
            ]), for: ["b"])
            #expect(location.files.count == 1)
        }
        #expect(errors.count == 1)
        #expect(location.files.count == 1)
        #expect(storage.value(for: ["a"]) == .data(large))
    }

    @Test("Files are persisted")
    func persistence() throws {
        let location = Location()
        do {
            let storage = try makeStorage(at: location)
            storage.accept(.data(large), for: ["a"], at: time(1))
        }
        let storage = try makeStorage(at: location)
        #expect(storage.value(for: ["a"]) == .data(large))
    }

    @Test("Unreferenced files are removed")
    func unreferencedFiles() throws {
        let location = Location()
        let storage = try makeStorage(at: location)
        storage.accept(.data(large), for: ["a"], at: time(1))
        let files = location.files
        try Data().write(to: location.directory.appending(path: "orphan"))
        #expect(location.files.count == 2)
        #expect(storage.removeUnreferencedFiles() == 1)
        #expect(location.files == files)
        #expect(storage.value(for: ["a"]) == .data(large))
    }

    @Test("Missing files are reported")
    func missingFile() throws {
        let location = Location()
        let errors = ErrorCollector()
        let storage = try makeStorage(at: location, errorHandler: { errors.append($0) })
        storage.accept(.data(large), for: ["a"], at: time(1))
        try FileManager.default.removeItem(at: location.directory.appending(path: location.files[0]))
        #expect(storage.value(for: ["a"]) == nil)
        #expect(errors.count == 1)
    }

    @Test("SQLiteStorage reports values stored in files")
    func withoutDirectory() throws {
        let location = Location()
        do {
            let storage = try makeStorage(at: location)
            storage.accept(.data(large), for: ["a"], at: time(1))
        }
        let errors = ErrorCollector()
        let storage = try SQLiteStorage(url: location.url, errorHandler: { errors.append($0) })
        #expect(storage.value(for: ["a"]) == nil)
        #expect(errors.count == 1)
    }
}
