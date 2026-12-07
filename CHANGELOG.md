# CHANGELOG

## 1.0.0

The first release of the SQLite storage for SOIL.

- `SQLiteStorage`, a persistent `SynchronousStorage` which can replace `InMemorySynchronousStorage`
- `SQLiteFileStorage`, which stores large values in separate files, with configurable value types and minimum size
- The full history of every path, with timestamps preserved exactly
- Native SQLite types for primitive values, and configurable encodings for paths, lists and maps
- Proxy storages for sub-paths, sharing a single database
- Batches to combine writes into a single transaction
- Optional exclusive locking of the database file
- Benchmarks for realistic scenarios
- DocC documentation, including articles on performance, large values and the storage format

Requires SOIL 1.0.0. Supports macOS 14+, iOS 17+, tvOS 17+, watchOS 10+, Linux and Windows (Swift 6.2+).
