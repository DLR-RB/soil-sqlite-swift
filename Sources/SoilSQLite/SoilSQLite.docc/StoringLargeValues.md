# Storing Large Values in Files

Keep the database small and fast by storing large values as separate files.

## Overview

SQLite handles large blobs less efficiently than the file system.
``SQLiteFileStorage`` works like ``SQLiteStorage``, but stores values with at least
``SQLiteFileStorage/minimumFileSize`` bytes (100 kB by default) as separate files in a directory,
and only keeps the file name in the database:

```swift
let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL)
storage.accept(.data(image), for: ["camera", "image"])  // Stored in a file
storage.accept(.integer(1), for: ["camera", "count"])   // Stored in the database
```

### Selecting the types

By default, only `.data` values are stored in files. Other types can be selected with ``FileValueTypes``:

```swift
let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL, fileTypes: [.data, .string])
```

Strings are stored as UTF-8, and paths, lists and maps with the encoding of the storage
(their size is the size of the encoded content).
The selected types and the minimum size only apply to new values, so they can be changed when opening the storage again.

Each value read from a file needs a file to be opened, so a low minimum size makes reading many values
(e.g. a history) much slower.
Large lists and maps are usually better stored as a sub-tree, with one path per element,
so that elements can be read and changed separately.

### Files and transactions

Files follow the transactions of the database: they are deleted when a write is rolled back,
or when their value is replaced or deleted.
Files may remain if the process ends during a write.
They can be removed with ``SQLiteFileStorage/removeUnreferencedFiles()``,
which deletes all files in the directory that are not referenced by the database.

> Important: The directory belongs to the storage, and other files in it are deleted by
> ``SQLiteFileStorage/removeUnreferencedFiles()``.
> The database and the directory must be used together:
> Opening the database with ``SQLiteStorage`` reports an error for each value stored in a file.
