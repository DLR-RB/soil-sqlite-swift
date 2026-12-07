# Design

This document describes the motivation and the design decisions behind SoilSQLite, the architecture of the package,
and notes on the implementation. See the [Readme](Readme.md) for usage.

## Motivation

Some SOIL clients require a `SynchronousStorage`:
a SOIL `Storage` with synchronous reads, which applies writes and deletes before returning.
SOIL only provides `InMemorySynchronousStorage`, which is intended for tests and prototypes.
SoilSQLite provides a persistent storage with the same semantics, with the following goals:

1. **Behave exactly like `InMemorySynchronousStorage`**, so that storages can be exchanged without changes to the code using them,
   and the in-memory storage can serve as the reference in tests.
2. **Keep performance high**, especially for the most common operations:
   reading the current value of a single path, and appending a new sample.
3. **Use native SQLite types** where possible, so that the data is usable with other tools.
4. **Store any SOIL data**, including arbitrary path components and the full history of values.

## Data model

SOIL data is a tree: each node is identified by a path (a list of string components), and holds a list of timestamped samples.
The storage has to answer queries for a sub-tree, a time interval, a maximum depth and a maximum number of samples per node.

### Paths: a tree of ids

Each node of the tree is a row in the `ids` table, which stores only the node's own path component and the id of its parent.
The root node has the implicit id `0`, and has no row.

```
ids                          path
id | parent | name
 1 |   0    | app          /app
 2 |   1    | Person       /app/Person
 3 |   2    | alice        /app/Person/alice
 4 |   3    | name         /app/Person/alice/name
```

**Alternative considered: full paths as strings.** An earlier version stored each path as a single string,
with components joined by `/` and escapes for `/` and `\` (e.g. `/app/a\/b`).
This allowed selecting a sub-tree with a range query on the path index (`path >= 'p/' AND path < 'p0'`),
but required careful escaping, longer index keys, and decoding of every path in query results.
The tree of ids is simpler: components are stored unmodified, so any UTF-8 string (including `/` and empty strings) is valid,
and there is nothing to escape or decode.

**Intermediate nodes are stored.** Every prefix of a path with values has a row, even if it has no values itself.
This matches the in-memory storage, where intermediate nodes exist and appear as (empty) children in query results.
It also keeps the tree closed: the parent of every row exists.

**Nodes are created lazily.** Writing a tree only creates nodes for sub-trees that contain samples,
so empty trees don't leave empty nodes behind.

### The id cache

The whole `ids` table is loaded into memory (as a tree of `IdNode` objects) when the database is opened.
Resolving a path, traversing a sub-tree, and applying depth limits then happen entirely in memory,
and SQLite is only queried for values. Without the cache, resolving a path of depth `n` would need `n` queries
(or a recursive common table expression), and reading a sub-tree would need a recursive query on every request.

The table is small compared to the values (one row per node, while each node can have many samples),
so the cache is cheap: one small object per node.
The tradeoff is that the database must not be modified by other connections while it is open, since the cache would become stale.

### Id allocation

New nodes get the next id after the largest id assigned so far, which is tracked in memory
and initialized with the largest id in the table when the database is opened.
Ids are assigned explicitly instead of relying on SQLite's `rowid` allocation,
so that a node's id is known before the insert, and no query is needed afterwards.

Ids are never reused while the database is open. After reopening, the ids of deleted nodes may be reused
if they were the largest ones, which is safe: nodes are only deleted when they have no values,
so no values can refer to a reused id.

### Values

```sql
CREATE TABLE "values" (
    id INTEGER NOT NULL,
    time REAL NOT NULL,
    type INTEGER NOT NULL,
    value,
    PRIMARY KEY (id, time)
) WITHOUT ROWID;
```

**Clustered by node and time.** As a `WITHOUT ROWID` table, the rows are stored in the order of the primary key `(id, time)`.
The history of a node is contiguous on disk, and every query (the current value, the samples in an interval,
the newest samples up to a limit) is a single index range scan, in either direction.

**One sample per timestamp.** The primary key implies that each node has at most one sample per timestamp.
Writing a sample with an existing timestamp replaces the old one (`INSERT OR REPLACE`).
The in-memory storage keeps both samples in this case, but a node having two different values at the same instant
is not meaningful, and allowing it would require an additional column (or a `rowid` table with a separate index),
which would make every row and every lookup more expensive.

**Timestamps relative to 2001.** `Date` stores its time as a `Double` relative to its reference date (2001-01-01),
so storing `timeIntervalSinceReferenceDate` as `REAL` preserves timestamps exactly.
Converting to Unix time (`timeIntervalSince1970`) adds an offset in floating point, which can change the last bits.
That would break a common pattern: reading a sample, and then querying the value at the sample's timestamp.
If the round trip moves the timestamp slightly forward, the inclusive bound no longer includes the sample.

**Native types and a type column.** Primitive values use the native SQLite type
(`.integer` as `INTEGER`, `.double` as `REAL`, `.string` as `TEXT`, `.data` as `BLOB`, `.null` as `NULL`).
The `value` column has no declared type, so SQLite stores each value with the type it was bound with.
SOIL has eight value types but SQLite only five storage classes, so the `type` column is needed to distinguish
e.g. `.data` from a `.list` stored as `BLOB`. It also restores `NaN`, which SQLite stores as `NULL`.
The type codes match those of SOIL's `BinaryValueEncoding`.

### Encodings for paths, lists and maps

Paths, lists and maps have no SQLite equivalent, and are encoded to `BLOB` using a `ValueEncoding` from SOIL core.
Since the type is already stored in the `type` column, the storage uses the content functions of the encoding,
which omit the top-level type tag (e.g. a list is stored as its elements, not as `[list, elements]`).
Nested values inside lists and maps are always tagged.

**Binary is the default**, because general purpose encoders are much slower.
Measured in a release build on one machine (rough numbers, for a list of ten mixed values):

| Operation | Binary | JSON (`JSONEncoder`) |
| --- | --- | --- |
| Encode | ~0.7 µs | ~16 µs |
| Decode | ~0.5 µs | ~13 µs |
| Storage write | ~2.8 µs | ~20 µs |

For comparison, writing an integer (without any encoding) took about 1.8 µs,
so the binary encoding adds little to the cost of SQLite itself.
These measurements were made with an earlier `Codable` based JSON encoding.
The current `JSONValueEncoding` of SOIL uses its own JSON writer and reader, so its numbers may differ.

**The protocol takes `Value`, not `Codable`.** An earlier version passed the unwrapped content (`Path`, `[Value]`, `[String: Value]`)
as a generic `Codable` value, which matched the API of `JSONEncoder`. This required runtime type checks
in the binary encoding, and allowed calls with unsupported types. Passing `Value` and the `ValueType` is type safe,
and lets each encoding decide how to represent the content.
Calling the encoding through `any ValueEncoding` showed no measurable overhead.

**The encoding is not stored in the database.** Storing an identifier would require an additional table or pragma,
and custom encodings would need stable identifiers. Instead, the encoding is documented as part of how a database is opened.
Opening a database with a different encoding causes decoding errors for paths, lists and maps,
which are reported to the error handler, while primitive values remain readable.

## Architecture

```
SQLiteStorage (public)     A SynchronousStorage with a path prefix, created by the user or by storage(at:)
        │  prefix + path
        ▼
SQLiteDatabase (internal)       Lock, id cache, prepared statements, transactions, query logic
        │
        ▼
SQLiteConnection,               Thin wrappers around the SQLite C API
SQLiteStatement (internal)
```

| File | Content |
| --- | --- |
| `SQLiteStorage.swift` | The public storage, which adds its prefix to all paths and forwards to the database |
| `SQLiteFileStorage.swift` | The public storage which stores large values in files |
| `FileValueTypes.swift` | The option set of the value types stored in files |
| `ExternalFiles.swift` | The directory of the files, and the files created and removed in the current transaction |
| `SQLiteDatabase.swift` | The schema, the id cache, reading, writing and deleting, and the prepared statements |
| `SQLiteConnection.swift` | The connection and statement wrappers, and `SQLiteStorageError` |
| `StoredType.swift` | The type codes of the `type` column, and binding and reading values |
| `SQLiteLockingMode.swift` | The option to lock the database file exclusively |

### Proxies

`SQLiteStorage` is a lightweight view: a reference to the shared `SQLiteDatabase`, and a path prefix.
`storage(at:)` returns a new view with a longer prefix. All operations prepend the prefix and call the database,
so a proxy behaves exactly like a separate storage, including deletes of its whole content (`delete(path: [])`).
The node of the prefix itself is kept when its content is deleted, just like the target node of any delete.

Since all views share one database, they share the lock, the id cache, the encoding and the error handler,
and writes through different proxies are serialized.

### Concurrency

`SynchronousStorage` requires synchronous functions, so the database uses a lock instead of an actor.
All access to the connection, the statements and the id cache happens within `synchronized(_:)` or `batch(_:)`.
The lock is recursive (`NSRecursiveLock`), so that the operations within a batch can acquire it again.
The SQLite connection is opened with `SQLITE_OPEN_NOMUTEX`, since SQLite's own locking would be redundant.

The error handler is called after the lock is released, so that it can access the storage without a deadlock.
Within a batch, the lock is still held by the batch, so the handler can only access the storage from the same thread.

### Transactions and error handling

Each `accept` and `delete` runs in a single transaction. If any step fails, the transaction is rolled back,
and the error is passed to the error handler. Since the id cache may contain nodes created or removed in the failed transaction,
it is reloaded from the database after a rollback. Rollbacks are rare, so reloading the cache is preferable
to tracking changes for an undo.

Reads of a single node don't use explicit transactions, reads of multiple nodes use a read transaction.
A failed read returns an empty tree and reports the error.

### Batches

Committing a transaction writes the modified pages to the WAL, which is most of the cost of a small write
(a single sample takes about 17 µs, mostly in `pwrite`). `batch(_:)` runs a closure in a single transaction,
so that many writes share one commit.

Operations within a batch use savepoints (`SAVEPOINT`, `RELEASE`, `ROLLBACK TO`) instead of transactions,
so they keep their semantics: a failed operation is rolled back alone, and the batch continues.
The alternative of rolling back the whole batch on any failure would make the result of an operation
depend on whether it runs in a batch, and the failure would only be visible to the error handler,
since the `SynchronousStorage` functions can't throw.

If the closure throws, the whole batch is rolled back, and the error is rethrown (with typed throws, so that
batches of non-throwing operations don't need `try`). Errors when beginning or committing the batch are
reported to the error handler: if the transaction can't be started, the operations run without a batch,
and if it can't be committed, all changes are rolled back. Nested batches are part of the outermost batch.

The lock is held for the whole batch, so that other threads can't observe or interleave with its uncommitted changes.

## Implementation notes

### Query semantics

The storage follows the interval rules of SOIL's `Provider` and the behaviour of `InMemorySynchronousStorage`:

| Request | Selected samples | Order |
| --- | --- | --- |
| no start, no end | all | descending |
| no start, end `e` | `time <= e` | descending |
| start `s`, no end | `time > s` | ascending |
| `s < e` | `s < time <= e` | ascending |
| `s >= e` | `e <= time < s` | descending |

Missing bounds are bound as `-infinity` and `+infinity`, so three prepared statements cover all cases
(ascending and descending with `(lower, upper]`, and descending with `[lower, upper)`).
The limit per node is applied while stepping through the rows, instead of with `LIMIT ?`.
Binding a value to a `LIMIT` parameter expires the statement, so SQLite would compile it again on every use,
which tripled the time of a query. Since the rows are read lazily in index order, stopping early is just as fast.

A tree request resolves the node in the id cache, and then walks the cached sub-tree up to the requested depth,
running one sample query per node. Each query is an index seek, so `limitPerNode: 1` (the current value of every node)
stays fast even for long histories. Nodes without samples in the interval are still included as empty children,
like in the in-memory storage.
Requests for more than one node run in a single read transaction, since acquiring the read lock for every query
took about half of the time of each query.

### Deleting

Deleting values runs one `DELETE` per node in the sub-tree (up to the requested depth), using the same interval rules.
With a `limitPerNode`, the same samples as for a read with the same parameters are deleted:
the times of the first samples of each node are selected with the sample query (without decoding the values),
and then deleted one by one with `(id, time)`. A limit of `0` deletes nothing.
Afterwards, descendants of the target node that no longer contain any values are removed from the `ids` table and the cache:

- The target node itself is never removed, like in the in-memory storage.
- Nodes are removed bottom-up, if they have no values and no remaining children.
- Nodes below the deleted depth were not modified, so they and their ancestors are kept.
- With `depth: 0`, or if no values were deleted, no nodes are removed.

### Writing

`accept(_:for:)` walks the tree, and creates the nodes of sub-trees with samples on demand.
All samples of a node are inserted with one prepared statement, and samples without a timestamp get the current time.

### Statements

All statements are prepared once when the database is opened, with `SQLITE_PREPARE_PERSISTENT`,
and reused for every operation. `SQLiteStatement.use(_:)` resets the statement and clears its bindings afterwards.

Text and blobs are bound with an explicit length and `SQLITE_TRANSIENT`, so strings may contain `\0`.
Empty strings and empty data need special handling, since binding a `nil` pointer would store `NULL`.

### Large values in files

SQLite stores large blobs in chains of overflow pages, which makes them slower to read and write than files
(above about 100 kB, according to SQLite's own measurements), and grows the database and the WAL.
`SQLiteFileStorage` uses the same database, with an additional `ExternalFiles` object:
values of the selected `fileTypes` (only `.data` by default) with at least `minimumFileSize` bytes are written to a file,
and the row stores the type code plus `100` (e.g. `104` for `.data`, `103` for `.string`) and the file name as `TEXT`.
The file contains the bytes the `value` column would contain: the data, the UTF-8 of a string,
or the encoded content of a path, list or map. Reading a row with a code of at least `100` reads the file and decodes it as the base type.

**The selection only applies to writes.** Each row records whether its value is in a file, and of which type,
so the selected types and the minimum size don't need to be stored in the database, and can change between openings.
Values already in files stay readable, and the lookup of a replaced file runs for all types,
since an older value at the same id and time may have been stored with a different selection.
The selection is an option set of the types which can be large (`FileValueTypes`), instead of a `Set<ValueType>`,
so that it can't contain types like `.integer`, and checking it is a bit test.

**Sizes.** The size of a string is checked with `utf8.count` before copying it.
Paths, lists and maps are encoded first, and the encoded content is bound directly if it's too small for a file,
so no value is encoded twice. Each file costs a file system call when written and read,
which is why the threshold is high: below it, the fixed cost per file dominates, and reading histories gets slower.

**Files are never modified.** Each value gets a new file with a UUID as its name, instead of a name derived from id and time.
Overwriting the file of a replaced value would change the data of the committed row before the new row is committed,
so a rollback would leave the old row with the new data.

**Files follow the transactions.** Files are changed outside of SQLite, so the changes are tracked until the transaction ends:

| Event | New files | Files of replaced or deleted values |
| --- | --- | --- |
| Write or delete | Written immediately | Remembered |
| Commit | Kept | Deleted |
| Rollback | Deleted | Kept |
| Rollback to savepoint (in a batch) | Deleted, if created after the savepoint | Kept, if removed after the savepoint |

`INSERT OR REPLACE` doesn't report the replaced row, so each write first selects the file name of an existing row
with the same id and time (an index seek). Deletes select the file names of the deleted range before deleting.
These queries are only run by `SQLiteFileStorage`, so `SQLiteStorage` has no additional cost.
Reading files is also kept out of the function that decodes a row of `SQLiteStorage`:
handling both in one function made range reads about 11% slower (about 12 ns per row), presumably because it was no longer inlined.

**Unreferenced files.** If the process ends between writing a file and committing, or between committing and deleting a file,
a file remains without a row. This wastes space, but never leaves a row without its file.
`removeUnreferencedFiles()` compares the directory with the file names in the database (keeping files of a batch in progress).
It's not run automatically, since it scans the whole `values` table.

Files are not synced to disk explicitly, which matches `synchronous = NORMAL`: a power loss can lose recent writes.

### Configuration

The database uses `journal_mode = WAL` and `synchronous = NORMAL`. With WAL, frequent small transactions
(e.g. one per property change) are much faster, and `NORMAL` is safe: a power loss can lose the most recent transactions,
but doesn't corrupt the database.

With `SQLiteLockingMode.exclusive`, the connection also sets `locking_mode = EXCLUSIVE` before enabling WAL.
The first read then acquires a lock on the file, which is kept until the connection is closed,
and the WAL index is kept in heap memory instead of a shared memory file.
This removes the `fcntl` locks and the shared memory accesses of each transaction:
current value reads took 2.1 µs instead of 3.2 µs, and single writes 13 µs instead of 17 µs.
Other connections can't read the file while it's open, so it's an option instead of the default.
Since the storage reads the schema version and the ids when it's opened,
a second connection fails immediately with `SQLITE_BUSY`, instead of on a later operation.

The schema version is stored in `PRAGMA user_version`. A new database gets the current version,
and a database with an unknown version is rejected with `SQLiteStorageError.unsupportedSchemaVersion`.

### Testing

The tests use `InMemorySynchronousStorage` as the reference: the same data is written to both storages,
and the results of reads and deletes are compared for many combinations of intervals, depths and limits,
through a nested proxy, with unrelated data outside of the proxy.
Further tests cover all value types and encodings, special path components, persistence across reopening,
the content of the `ids` table, id allocation after deletes, encoding errors and rollbacks, batches (including failed writes,
throwing closures, nesting and concurrent batches), and both locking modes.

## Future work

- Detect a mismatched encoding when opening a database, e.g. by storing an identifier of the encoding.
- Optionally limit the memory of the id cache for very large trees, e.g. by loading sub-trees on demand.
