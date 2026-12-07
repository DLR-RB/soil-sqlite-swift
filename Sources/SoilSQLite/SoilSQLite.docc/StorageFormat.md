# Storage Format

Read the database with other tools, and choose an encoding for paths, lists and maps.

## Overview

The database contains two tables: `ids` maps the nodes of the tree to integer ids,
and `values` contains the samples of each node.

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

The samples are clustered by id and time, so that the history of a path is stored contiguously,
and the most recent value is found with a single index seek.
Each path can only have one sample per timestamp: writing a sample with the same timestamp replaces the existing one.

The `type` column uses the codes `0` (null), `1` (integer), `2` (double), `3` (string), `4` (data),
`5` (path), `6` (list) and `7` (map).

Timestamps are relative to the reference date of `Date` (2001-01-01), not the Unix epoch, so that they are preserved exactly.
To convert them in SQL, add `978307200`:

```sql
SELECT datetime(time + 978307200, 'unixepoch'), type, value FROM "values" WHERE id = 3;
```

### Encodings

Primitive values are stored with their native SQLite type (`INTEGER`, `REAL`, `TEXT`, `BLOB`, `NULL`).
Paths, lists and maps have no SQLite equivalent, and are stored as `BLOB` using a `ValueEncoding` from SOIL:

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

> Important: The encoding is not stored in the database. A database must always be opened with the same encoding,
> otherwise paths, lists and maps can't be decoded. Primitive values are not affected.

### Concurrent access

The ids are cached in memory, so the database file must not be modified by other connections while it is open.
Reading the file with other tools is fine, unless the storage uses ``SQLiteLockingMode/exclusive``.
