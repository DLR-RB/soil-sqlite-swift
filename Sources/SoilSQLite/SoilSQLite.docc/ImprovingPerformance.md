# Improving Performance

Combine writes into batches, and lock the database file for exclusive access.

## Overview

Reads of single values and appends of new samples are fast by default.
Applications writing many samples can be made much faster with batches,
and applications which don't need other connections to the database can lock the file.

### Batches

Each write is a separate transaction, which writes at least one page to the database file when it's committed.
Combining writes with ``SQLiteStorage/batch(_:)`` commits them in a single transaction:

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

Batches apply to all proxies of the database, and can be nested.
All operations of a batch must be performed on the calling thread, and other threads wait until the batch is completed.

### Locking mode

By default, other connections (e.g. the `sqlite3` command line tool) can read the database while it's open.
If that's not needed, the storage can lock the file exclusively with ``SQLiteLockingMode/exclusive``,
which makes reads about 35% and small writes about 20% faster:

```swift
let storage = try SQLiteStorage(url: databaseURL, lockingMode: .exclusive)
```

While the storage exists, any other attempt to open the file (including a second storage) fails with
``SQLiteStorageError/sqlite(code:message:)`` and code `5` (`SQLITE_BUSY`).
The lock is released when the storage and all its proxies are released.

### Encodings

Paths, lists and maps are encoded with a `ValueEncoding` from SOIL.
The default `BinaryValueEncoding` is the fastest and smallest; see <doc:StorageFormat> for the alternatives.

### Benchmarks

The package contains a benchmark target, which measures realistic scenarios
(sensor logging, history queries, retention, app data, and opening a database) on a database file:

```bash
swift run -c release SoilSQLiteBenchmarks           # Full size, about 30 seconds
swift run -c release SoilSQLiteBenchmarks --quick   # A tenth of the data
```
