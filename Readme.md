# SoilSQLite

[![Tests](https://github.com/DLR-RB/soil-sqlite-swift/actions/workflows/tests.yml/badge.svg)](https://github.com/DLR-RB/soil-sqlite-swift/actions/workflows/tests.yml)
[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FDLR-RB%2Fsoil-sqlite-swift%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/DLR-RB/soil-sqlite-swift)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FDLR-RB%2Fsoil-sqlite-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/DLR-RB/soil-sqlite-swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE.txt)

A persistent [SOIL](https://github.com/DLR-RB/soil-core-swift) storage based on SQLite,
with optional persistence of large data in separate files.

The API documentation is available on the [Swift Package Index](https://swiftpackageindex.com/DLR-RB/soil-sqlite-swift/documentation/soilsqlite).

`SQLiteStorage` conforms to `SynchronousStorage` from SOIL, so it can replace `InMemorySynchronousStorage` without other changes.
Since a `SynchronousStorage` is also a SOIL `Storage`, the database can be shared with all other SOIL components.

```swift
import Soil
import SoilSQLite

let storage = try SQLiteStorage(url: databaseURL)

storage.accept(.integer(42), for: ["sensor", "value"])
let value = storage.value(for: ["sensor", "value"]) // .integer(42)
```

## Features

- The full history of every path, with timestamps preserved exactly
- Native SQLite types for primitive values (`INTEGER`, `REAL`, `TEXT`, `BLOB`, `NULL`)
- Arbitrary path components, including `/`, empty strings and any other UTF-8 text
- Proxy storages for sub-paths, sharing a single database
- Pluggable encodings for paths, lists and maps (compact binary by default)
- Synchronous reads and writes, as required by `SynchronousStorage`
- No dependencies besides SOIL and the system SQLite library

## Installation

Add the package to the dependencies of your `Package.swift`, and add the product to your target:

```swift
.package(url: "https://github.com/DLR-RB/soil-sqlite-swift.git", from: "1.0.0"),
```

```swift
.product(name: "SoilSQLite", package: "soil-sqlite-swift")
```

The package requires Swift 6.2 or later, and supports macOS 14, iOS 17, tvOS 17, watchOS 10, Linux and Windows.
On Apple platforms it uses the system `SQLite3` module. On other platforms it bundles SQLite through [swift-toolchain-sqlite](https://github.com/swiftlang/swift-toolchain-sqlite).

## Usage

### Opening a database

```swift
// A database file, created if it doesn't exist
let storage = try SQLiteStorage(url: databaseURL)

// A temporary in-memory database, e.g. for tests
let temporary = try SQLiteStorage()
```

The storage can be used directly, like any other SOIL storage:

```swift
storage.accept(.integer(42), for: ["sensor", "value"])
let value = storage.value(for: ["sensor", "value"])           // .integer(42)
let history = storage.samples(for: ["sensor", "value"])        // All samples, oldest first
storage.delete(path: ["sensor"], from: nil, to: nil, depth: nil)
```

### Errors

The functions of `SynchronousStorage` can't throw, so errors are passed to an optional error handler.
A failed write is rolled back completely, and a failed read returns an empty tree.

```swift
let storage = try SQLiteStorage(url: databaseURL, errorHandler: { error in
    logger.error("Database error: \(error)")
})
```

The error handler is called outside of the internal lock, so it can safely access the storage.
Within a batch (see below), the lock is held by the batch, so the handler can only access the storage from the same thread.

### Batches

Each write is a separate transaction, which writes at least one page to the database file when it's committed.
Combining writes with `batch(_:)` commits them in a single transaction, which is much faster:

```swift
storage.batch {
    storage.accept(.string("Alice"), for: ["person", "name"])
    storage.accept(.integer(30), for: ["person", "age"])
}
```

| Writes | Separate | In a batch |
| --- | ---: | ---: |
| Single samples, 100 per batch | 18 µs | 3.3 µs |
| A record with 3 properties, one batch per record | 129 µs | 65 µs |
| A record with 3 properties, 100 records per batch | 129 µs | 13 µs |

Within a batch, operations behave as if they were performed separately: reads observe all previous writes,
and a failed write is rolled back alone and reported to the error handler.
If the closure throws, all changes of the batch are rolled back, and the error is rethrown.
Batches apply to all proxies of the database, can be nested, and block other threads until they complete.

### Locking mode

By default, other connections (e.g. the `sqlite3` command line tool) can read the database while it's open.
If that's not needed, the storage can lock the file exclusively, which makes reads about 35% and small writes about 20% faster:

```swift
let storage = try SQLiteStorage(url: databaseURL, lockingMode: .exclusive)
```

While the storage exists, any other attempt to open the file (including a second `SQLiteStorage`) fails with
`SQLiteStorageError.sqlite(code: 5, ...)` (`SQLITE_BUSY`). The lock is released when the storage and all its proxies are released.

### Proxies for sub-paths

A proxy behaves exactly like a separate storage, but keeps all of its data below a path of the same database:

```swift
let storage = try SQLiteStorage(url: databaseURL)
let settings = storage.storage(at: ["settings"])

settings.accept(.string("dark"), for: ["theme"])        // Stored at ["settings", "theme"]
storage.value(for: ["settings", "theme"])               // .string("dark")
```

Proxies can be nested, and share the connection, encoding and error handler of the original storage.
This allows splitting a database between independent parts of an application, e.g. one storage per module.

### Large values in files

`SQLiteFileStorage` works like `SQLiteStorage`, but stores large values with at least `minimumFileSize` bytes
(100 kB by default) as separate files in a directory, and only keeps the file name in the database:

```swift
let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL)
storage.accept(.data(image), for: ["camera", "image"])   // Stored in a file
storage.accept(.integer(1), for: ["camera", "count"])    // Stored in the database
```

By default, only `.data` values are stored in files. Other types can be selected with `fileTypes`:

```swift
let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL, fileTypes: [.data, .string])
```

Strings are stored as UTF-8, and paths, lists and maps with the encoding of the storage (their size is the size of the encoded content).
The selected types and the minimum size only apply to new values, so they can be changed when opening the storage again.
Each value read from a file needs a file to be opened, so a low `minimumFileSize` makes reading many values (e.g. a history) much slower.
Large lists and maps are usually better stored as a sub-tree, with one path per element, so that elements can be read and changed separately.

Files follow the transactions of the database: they are deleted when a write is rolled back,
or when their value is replaced or deleted. Files may remain if the process ends during a write,
and can be removed with `storage.removeUnreferencedFiles()`, which deletes all files in the directory not referenced by the database.
The database and the directory belong together: opening the database with `SQLiteStorage` reports an error for each value stored in a file.

### Encodings

Primitive values are stored with their native SQLite type. Paths, lists and maps have no SQLite equivalent,
and are stored as `BLOB` using a `ValueEncoding` from SOIL:

| Encoding | Description |
| --- | --- |
| `BinaryValueEncoding` | Compact binary format, fastest and smallest (default) |
| `JSONValueEncoding` | JSON with type names, e.g. `["integer",1,"string","x"]`, readable by other tools |
| `CompactJSONValueEncoding` | JSON with numeric type codes, e.g. `[1,1,3,"x"]` |

```swift
let storage = try SQLiteStorage(url: databaseURL, encoding: JSONValueEncoding())
```

Custom encodings conform to `ValueEncoding`. The storage only uses the content functions
(`encodeContent(of:)` and `decodeContent(_:as:)`), since the value type is stored in a separate column.

> The encoding is not stored in the database. A database must always be opened with the same encoding,
> otherwise paths, lists and maps can't be decoded. Primitive values are not affected.

## Storage format

The database contains two tables:

```sql
CREATE TABLE ids (
    id INTEGER PRIMARY KEY,  -- The id of the node (the root node has the implicit id 0)
    parent INTEGER NOT NULL, -- The id of the parent node
    name TEXT NOT NULL,      -- The path component of the node
    UNIQUE (parent, name)
);

CREATE TABLE "values" (
    id INTEGER NOT NULL,     -- The id of the node
    time REAL NOT NULL,      -- Seconds since 2001-01-01 00:00:00 UTC
    type INTEGER NOT NULL,   -- The SOIL value type
    value,                   -- The value, using the native SQLite type where possible
    PRIMARY KEY (id, time)
) WITHOUT ROWID;
```

The `type` column uses the codes `0` (null), `1` (integer), `2` (double), `3` (string), `4` (data), `5` (path), `6` (list) and `7` (map).

Timestamps are relative to the reference date of `Date` (2001-01-01), not the Unix epoch, so that they are preserved exactly.
To convert them in SQL, add `978307200`:

```sql
SELECT datetime(time + 978307200, 'unixepoch'), type, value FROM "values" WHERE id = 3;
```

See [Design.md](Design.md) for the motivation behind the format, the architecture, and implementation notes.

## Limitations

- **One sample per timestamp:** Writing a sample with the same timestamp as an existing one for the same path replaces it.
- **Exclusive access:** The ids are cached in memory, so the database file must not be modified by other connections while it is open.
  Reading the file with other tools is fine, unless the storage uses `SQLiteLockingMode.exclusive`.
- **Memory:** The id cache contains one small object for each node of the tree.
- **Platforms:** On Linux and Windows, the bundled SQLite is compiled into the package, which adds to build time and binary size.

## Testing

```bash
swift test
```

The tests compare all read and delete operations with `InMemorySynchronousStorage` from SOIL,
including intervals in both directions, depth and count limits, and access through proxies.

## Benchmarks

The `SoilSQLiteBenchmarks` target measures realistic scenarios (sensor logging, history queries, retention, app data,
and opening a database) on a database file, and prints the results as Markdown tables:

```bash
swift run -c release SoilSQLiteBenchmarks           # Full size, about 30 seconds
swift run -c release SoilSQLiteBenchmarks --quick   # A tenth of the data
```


## Copyright and license

### Copyright

SOIL Core Implementation in Swift (soil-core-swift)

Copyright 2026 DLR - Deutsches Zentrum für Luft- und Raumfahrt e.V.

This product was developed at DLR - GSOC (German Space Operations Center at the German Aerospace Center DLR, https://www.dlr.de/).

### License

This repository is provided under the [MIT license](LICENSE.txt).

## Contributing

Contributions to this project are welcome.
You may open issues, fix or expand documentation, provide new functionality or create more and better tests.
If you have a minor contribution you can open a pull request right away.
For any major contribution please open an issue first or discuss with the repository maintainer.
Please also note that you need to fill out and sign a [contributor license agreement](SOIL%20Individual%20Contributor%20Agreement.pdf).

