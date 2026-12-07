# ``SoilSQLite``

Persist SOIL data in an SQLite database, with optional storage of large values in separate files.

## Overview

``SQLiteStorage`` is a persistent `SynchronousStorage` for [SOIL](https://github.com/DLR-RB/soil-core-swift).
It can replace `InMemorySynchronousStorage` without other changes,
and since a `SynchronousStorage` is also a SOIL `Storage`, the database can be shared with all other SOIL components.

```swift
import Soil
import SoilSQLite

let storage = try SQLiteStorage(url: databaseURL)

storage.accept(.integer(42), for: ["sensor", "value"])
let value = storage.value(for: ["sensor", "value"])     // .integer(42)
let history = storage.samples(for: ["sensor", "value"])  // All samples, oldest first
```

The storage keeps the full history of every path, with timestamps preserved exactly.
Primitive values are stored with their native SQLite type, so the data is readable with other tools,
and path components can be any UTF-8 text, including `/` and empty strings.

``SQLiteFileStorage`` works the same way, but stores large values (e.g. images or recordings) as separate files in a directory,
and only keeps the file name in the database.

### Errors

The functions of `SynchronousStorage` can't throw, so errors are passed to an optional error handler.
A failed write is rolled back completely, and a failed read returns an empty tree.

```swift
let storage = try SQLiteStorage(url: databaseURL, errorHandler: { error in
    logger.error("Database error: \(error)")
})
```

The error handler is called outside of the internal lock, so it can safely access the storage.
Within a batch, the lock is held by the batch, so the handler can only access the storage from the same thread.

### Proxies for sub-paths

A proxy behaves exactly like a separate storage, but keeps all of its data below a path of the same database:

```swift
let settings = storage.storage(at: ["settings"])

settings.accept(.string("dark"), for: ["theme"])  // Stored at ["settings", "theme"]
storage.value(for: ["settings", "theme"])         // .string("dark")
```

Proxies can be nested, and share the connection, encoding and error handler of the original storage.
This allows splitting a database between independent parts of an application, e.g. one storage per module.

### Platforms

On Apple platforms, the package uses the system `SQLite3` module.
On Linux and Windows, it bundles SQLite through [swift-toolchain-sqlite](https://github.com/swiftlang/swift-toolchain-sqlite).

## Topics

### Essentials

- <doc:ImprovingPerformance>
- <doc:StoringLargeValues>
- <doc:StorageFormat>

### Storages

- ``SQLiteStorage``
- ``SQLiteFileStorage``

### Configuration

- ``SQLiteLockingMode``
- ``FileValueTypes``

### Errors

- ``SQLiteStorageError``
