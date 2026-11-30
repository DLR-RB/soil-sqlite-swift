import Foundation
import Soil
import SoilSQLite

/*
 I/O benchmarks of SQLiteStorage with a few realistic scenarios.

 Run in release mode, debug builds are much slower:

     swift run -c release SoilSQLiteBenchmarks            # Full size
     swift run -c release SoilSQLiteBenchmarks --quick    # A tenth of the data, for a quick check

 All scenarios use a database file in a temporary directory, which is removed afterwards.
 */

let arguments = CommandLine.arguments
let scale = arguments.contains("--quick") ? 0.1 : 1.0

/// Scale a count for quick runs
func scaled(_ count: Int) -> Int {
    max(1, Int(Double(count) * scale))
}

// MARK: Measurement

extension Duration {

    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }
}

/// Format a duration in seconds with a suitable unit
func format(_ seconds: Double) -> String {
    switch seconds {
    case ..<1e-6: String(format: "%.0f ns", seconds * 1e9)
    case ..<1e-3: String(format: "%.1f µs", seconds * 1e6)
    case ..<1: String(format: "%.1f ms", seconds * 1e3)
    default: String(format: "%.2f s", seconds)
    }
}

func format(bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

func format(count: Int) -> String {
    count.formatted(.number)
}

/// Print the header of a scenario
func scenario(_ title: String, _ description: String) {
    print("\n## \(title)\n")
    print(description)
    print("")
    print("| Operation | Count | Total | Per operation | Throughput |")
    print("| --- | ---: | ---: | ---: | ---: |")
}

/**
 Measure an operation and print a table row.
 - Parameter name: The name of the operation
 - Parameter count: The number of operations performed by `body`, to compute the time per operation
 - Parameter unit: The unit of the throughput
 */
@discardableResult
func measure<T>(_ name: String, count: Int, unit: String = "ops", _ body: () throws -> T) rethrows -> T {
    var result: T?
    let duration = try ContinuousClock().measure {
        result = try body()
    }.seconds
    let throughput = Double(count) / duration
    print("| \(name) | \(format(count: count)) | \(format(duration)) | \(format(duration / Double(count))) | \(format(count: Int(throughput))) \(unit)/s |")
    return result!
}

/// Print a note below a table
func note(_ text: String) {
    print("\n> \(text)")
}

// MARK: Database files

let directory = FileManager.default.temporaryDirectory.appending(path: "SoilSQLiteBenchmarks-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }

/// The errors reported by all storages, which invalidate the results
nonisolated(unsafe) var errorCount = 0

func openStorage(_ name: String, lockingMode: SQLiteLockingMode = .normal) throws -> SQLiteStorage {
    try SQLiteStorage(url: directory.appending(path: "\(name).sqlite"), lockingMode: lockingMode, errorHandler: { error in
        print("Error: \(error)")
        errorCount += 1
    })
}

/// The size of a database, including the write-ahead log
func fileSize(of name: String) -> Int {
    ["", "-wal", "-shm"].reduce(0) { total, suffix in
        let url = directory.appending(path: "\(name).sqlite\(suffix)")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int) ?? 0
        return total + size
    }
}

/// A fixed start time, so that all runs use the same timestamps
let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

/// A deterministic random number generator, so that all runs access the same paths
struct SplitMix64: RandomNumberGenerator {

    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

var random = SplitMix64(state: 42)

print("# SoilSQLite benchmarks")
print("")
#if DEBUG
print("> Warning: This is a debug build. Use `swift run -c release SoilSQLiteBenchmarks` for meaningful results.")
print("")
#endif
print("Scale: \(scale == 1 ? "full" : "quick (\(scale)x)")")

// MARK: - Scenario 1: Sensor logging

/*
 A data logger with a few sensors, each recording one value per second.
 The live data arrives one sample at a time, while historic data is imported in batches.
 */

let sensorCount = 10
let sensorDays = 1.0
let samplesPerSensor = scaled(Int(sensorDays * 86_400))
let sensors: [Path] = (0..<sensorCount).map { ["sensors", "sensor\($0)", "temperature"] }

scenario("Sensor logging", """
    \(sensorCount) sensors record one `.double` per second, for \(format(count: samplesPerSensor)) samples per sensor \
    (\(format(count: sensorCount * samplesPerSensor)) in total).
    The history is imported in batches of one hour per sensor, followed by live writes of single samples (one transaction each).
    """)

let sensorStorage = try openStorage("sensors")

measure("Import history (batches of 3600 samples)", count: sensorCount * samplesPerSensor, unit: "samples") {
    for batchStart in stride(from: 0, to: samplesPerSensor, by: 3600) {
        for path in sensors {
            let samples = (batchStart..<min(batchStart + 3600, samplesPerSensor)).map { second in
                Sample(value: .double(20 + Double.random(in: -5...5, using: &random)), timestamp: start.addingTimeInterval(Double(second)))
            }
            sensorStorage.accept(samples, for: path)
        }
    }
}

let liveWrites = scaled(20_000)
measure("Live writes (single sample)", count: liveWrites, unit: "samples") {
    for index in 0..<liveWrites {
        let time = start.addingTimeInterval(Double(samplesPerSensor + index / sensorCount))
        sensorStorage.accept(.double(21.5), for: sensors[index % sensorCount], at: time)
    }
}

let liveTreeWrites = scaled(5_000)
measure("Live writes (all sensors in one tree)", count: liveTreeWrites, unit: "trees") {
    for index in 0..<liveTreeWrites {
        let time = start.addingTimeInterval(Double(samplesPerSensor + liveWrites / sensorCount + index))
        let children = Dictionary(uniqueKeysWithValues: (0..<sensorCount).map { sensor in
            ("sensor\(sensor)", ImmutableSampleTree(children: ["temperature": ImmutableSampleTree(sample: Sample(value: .double(22), timestamp: time))]) as any SampleTree)
        })
        sensorStorage.accept(ImmutableSampleTree(children: children), for: ["sensors"])
    }
}

let sensorEnd = start.addingTimeInterval(Double(samplesPerSensor + liveWrites / sensorCount + liveTreeWrites))
print("\nDatabase size: \(format(bytes: fileSize(of: "sensors")))")

// MARK: - Scenario 2: Reading sensor data

scenario("Reading sensor data", """
    Typical queries of a dashboard or chart on the sensor database above.
    """)

let pointReads = scaled(100_000)
measure("Current value", count: pointReads, unit: "reads") {
    for index in 0..<pointReads {
        _ = sensorStorage.value(for: sensors[index % sensorCount])
    }
}

measure("Value at a random time in the past", count: pointReads, unit: "reads") {
    for index in 0..<pointReads {
        let time = start.addingTimeInterval(Double.random(in: 0..<Double(samplesPerSensor), using: &random))
        _ = sensorStorage.value(for: sensors[index % sensorCount], beforeOrAt: time)
    }
}

let dashboardReads = scaled(10_000)
measure("Current values of all sensors (one tree query)", count: dashboardReads, unit: "queries") {
    for _ in 0..<dashboardReads {
        _ = sensorStorage.tree(for: ["sensors"], from: nil, to: .current(), depth: nil, limitPerNode: 1)
    }
}

let rangeReads = scaled(1_000)
let recentCount = measure("Last 60 samples of a sensor", count: rangeReads, unit: "queries") {
    var count = 0
    for index in 0..<rangeReads {
        count += sensorStorage.tree(for: sensors[index % sensorCount], from: nil, to: sensorEnd, depth: 0, limitPerNode: 60).samples.count
    }
    return count
}

let hourCount = measure("One hour of a sensor (3600 samples)", count: rangeReads, unit: "queries") {
    var count = 0
    for index in 0..<rangeReads {
        let from = start.addingTimeInterval(Double.random(in: 0..<Double(max(1, samplesPerSensor - 3600)), using: &random))
        count += sensorStorage.samples(for: sensors[index % sensorCount], after: from, upTo: from.addingTimeInterval(3600)).count
    }
    return count
}

let fullReads = scaled(20)
let fullCount = measure("Full history of a sensor", count: fullReads, unit: "queries") {
    var count = 0
    for index in 0..<fullReads {
        count += sensorStorage.samples(for: sensors[index % sensorCount]).count
    }
    return count
}

note("Returned \(format(count: recentCount / rangeReads)), \(format(count: hourCount / rangeReads)) and \(format(count: fullCount / fullReads)) samples per range query.")

// MARK: - Scenario 3: Retention

scenario("Retention", """
    Deleting old data from the sensor database, e.g. to keep only the most recent hours.
    """)

let deleteSteps = 12
let deleteInterval = Double(samplesPerSensor) / 2 / Double(deleteSteps)
measure("Delete oldest samples of all sensors (\(deleteSteps) steps, half of the history)", count: deleteSteps, unit: "deletes") {
    for step in 0..<deleteSteps {
        // Delete everything before the cutoff (`end` is inclusive)
        let cutoff = start.addingTimeInterval(Double(step + 1) * deleteInterval)
        sensorStorage.delete(path: ["sensors"], from: nil, to: cutoff, depth: nil)
    }
}

measure("Delete a sensor completely", count: 1, unit: "deletes") {
    sensorStorage.delete(path: ["sensors", "sensor0"], from: nil, to: nil, depth: nil)
}

print("\nDatabase size after deleting: \(format(bytes: fileSize(of: "sensors"))) (SQLite reuses free pages, but doesn't shrink the file without `VACUUM`)")

// MARK: - Scenario 4: App data

let notes = String(repeating: "Some notes about the contact. ", count: 5)

/// The path of a contact
func contactPath(_ index: Int) -> Path {
    ["contacts", "contact\(index)"]
}

/// The properties of a contact, each stored at a separate path below the contact
func contactProperties(_ index: Int) -> [(name: PathComponent, value: Value)] {
    [
        ("name", .string("Contact \(index)")),
        ("email", .string("contact\(index)@example.com")),
        ("age", .integer(20 + index % 60)),
        ("isFavorite", .integer(index % 10 == 0 ? 1 : 0)),
        ("notes", .string(notes)),
    ]
}

/// Write the properties of a contact, each in a separate transaction (unless called within a batch)
func createContact(_ index: Int, properties: Int = 5, in storage: some SynchronousStorage) {
    let path = contactPath(index)
    for property in contactProperties(index).prefix(properties) {
        storage.accept(property.value, for: path + [property.name])
    }
}

/// Read the current values of all contacts
func allContacts(in storage: some SynchronousStorage) -> [PathComponent: any SampleTree] {
    storage.tree(for: ["contacts"], from: nil, to: .current(), depth: 2, limitPerNode: 1).children
}

/// Run the app scenario with a storage, to compare it with the in-memory storage.
@MainActor
func runAppScenario(storage: some SynchronousStorage) {
    let contactCount = scaled(5_000)

    measure("Create contacts (5 properties)", count: contactCount, unit: "contacts") {
        for index in 0..<contactCount {
            createContact(index, in: storage)
        }
    }

    measure("Add 3 friends to each contact", count: contactCount, unit: "updates") {
        for index in 0..<contactCount {
            let friends = (1...3).map { Value.string("contact\((index + $0 * 97) % contactCount)") }
            storage.accept(.list(friends), for: contactPath(index) + ["friends"])
        }
    }

    let reads = scaled(100_000)
    measure("Read a property", count: reads, unit: "reads") {
        var total = 0
        for index in 0..<reads {
            total += storage.value(for: contactPath(index % contactCount) + ["age"])?.integerValue ?? 0
        }
        return total
    }

    let updates = scaled(20_000)
    measure("Update a property", count: updates, unit: "writes") {
        for index in 0..<updates {
            storage.accept(.integer(index), for: contactPath(Int.random(in: 0..<contactCount, using: &random)) + ["age"])
        }
    }

    let listQueries = scaled(50)
    measure("List all contacts", count: listQueries, unit: "queries") {
        (0..<listQueries).map { _ in allContacts(in: storage).count }
    }

    measure("Filter contacts by a property", count: listQueries, unit: "queries") {
        (0..<listQueries).map { _ in
            allContacts(in: storage).values.count { $0.children["isFavorite"]?.samples.first?.value == .integer(1) }
        }
    }

    measure("Display a list (3 properties per contact)", count: listQueries * contactCount, unit: "rows") {
        var length = 0
        for _ in 0..<listQueries {
            for index in 0..<contactCount {
                let path = contactPath(index)
                length += storage.value(for: path + ["name"])?.stringValue?.count ?? 0
                length += storage.value(for: path + ["email"])?.stringValue?.count ?? 0
                length += storage.value(for: path + ["friends"])?.listValue?.count ?? 0
            }
        }
        return length
    }

    let deletes = scaled(500)
    measure("Delete contacts (remove all data)", count: deletes, unit: "deletes") {
        for index in 0..<deletes {
            storage.delete(path: contactPath(index), from: nil, to: nil, depth: nil)
        }
    }
}

let appDescription = """
    An app with \(format(count: scaled(5_000))) contacts, each with five properties and a list of friends, \
    stored at separate paths. Every property access reads from the storage, and every change is a separate transaction.
    """

scenario("App data (SQLite)", appDescription)
try runAppScenario(storage: openStorage("contacts"))
print("\nDatabase size: \(format(bytes: fileSize(of: "contacts")))")

scenario("App data (InMemorySynchronousStorage, for comparison)", appDescription)
runAppScenario(storage: InMemorySynchronousStorage())

// MARK: - Scenario 5: Opening a database

scenario("Opening a database", """
    Opening the databases above again, e.g. when an app starts.
    Opening loads the full `ids` table into memory, so the time depends on the number of nodes, not on the number of samples.
    """)

let opens = 10
try measure("Open sensor database", count: opens, unit: "opens") {
    for _ in 0..<opens {
        _ = try openStorage("sensors")
    }
}

try measure("Open contacts database", count: opens, unit: "opens") {
    for _ in 0..<opens {
        _ = try openStorage("contacts")
    }
}

let firstScreen = try measure("Open contacts and show the first 50", count: 1, unit: "launches") {
    let contacts = allContacts(in: try openStorage("contacts"))
    return contacts.keys.sorted().prefix(50).map { contacts[$0]?.children["name"]?.samples.first?.value }
}

// MARK: - Scenario 6: Batches and locking mode

scenario("Batches and locking mode", """
    The effect of combining writes with `batch(_:)`, and of `SQLiteLockingMode.exclusive`, \
    which prevents other connections from accessing the database file while it's open.
    Each row uses a new database.
    """)

func runBatchScenario(lockingMode: SQLiteLockingMode) throws {
    let mode = lockingMode == .normal ? "normal" : "exclusive"
    let storage = try openStorage("batches-\(mode)", lockingMode: lockingMode)
    let writes = scaled(20_000)
    measure("Single writes (\(mode))", count: writes, unit: "samples") {
        for index in 0..<writes {
            storage.accept(.integer(index), for: ["sensor\(index % 10)"], at: start.addingTimeInterval(Double(index)))
        }
    }

    measure("Single writes in batches of 100 (\(mode))", count: writes, unit: "samples") {
        for batchStart in stride(from: 0, to: writes, by: 100) {
            storage.batch {
                for index in batchStart..<min(batchStart + 100, writes) {
                    storage.accept(.integer(index), for: ["batched\(index % 10)"], at: start.addingTimeInterval(Double(index)))
                }
            }
        }
    }

    let reads = scaled(100_000)
    measure("Current value (\(mode))", count: reads, unit: "reads") {
        for index in 0..<reads {
            _ = storage.value(for: ["sensor\(index % 10)"])
        }
    }

    let contactCount = scaled(5_000)
    let separate = try openStorage("contacts-separate-\(mode)", lockingMode: lockingMode)
    measure("Create contacts, separate writes (\(mode))", count: contactCount, unit: "contacts") {
        for index in 0..<contactCount {
            createContact(index, properties: 3, in: separate)
        }
    }

    let batched = try openStorage("contacts-batched-\(mode)", lockingMode: lockingMode)
    measure("Create contacts, one batch each (\(mode))", count: contactCount, unit: "contacts") {
        for index in 0..<contactCount {
            batched.batch {
                createContact(index, properties: 3, in: batched)
            }
        }
    }

    let imported = try openStorage("contacts-import-\(mode)", lockingMode: lockingMode)
    measure("Create contacts, batches of 100 (\(mode))", count: contactCount, unit: "contacts") {
        for batchStart in stride(from: 0, to: contactCount, by: 100) {
            imported.batch {
                for index in batchStart..<min(batchStart + 100, contactCount) {
                    createContact(index, properties: 3, in: imported)
                }
            }
        }
    }
}

try runBatchScenario(lockingMode: .normal)
try runBatchScenario(lockingMode: .exclusive)

// MARK: - Summary

print("")
if errorCount > 0 {
    print("> \(errorCount) errors occurred, the results are not valid.")
}
_ = firstScreen
