import Foundation
import Soil

/**
 A persistent synchronous storage based on SQLite, which stores large values in separate files.

 The storage behaves like ``SQLiteStorage``, but values of the ``fileTypes`` (only `.data` by default)
 with at least ``minimumFileSize`` bytes are written to files in a directory, and the database only stores the name of the file.
 This keeps the database small and fast for large values (e.g. images or recordings),
 which SQLite handles less efficiently than the file system.
 All other values are stored in the database.

 ```swift
 let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL)
 storage.accept(.data(image), for: ["camera", "image"]) // Stored in a file
 storage.accept(.integer(1), for: ["camera", "count"])  // Stored in the database
 ```

 Strings are stored as UTF-8, and paths, lists and maps with the `encoding` of the storage.
 The size of a path, list or map is the size of its encoded content.
 The ``fileTypes`` and the ``minimumFileSize`` only apply to new values,
 so they can be changed when the storage is opened again, and existing values in files remain readable.

 - Note: Reading a value from a file takes longer than reading it from the database, since the file has to be opened.
   A low ``minimumFileSize`` can make reads of many values (e.g. the history of a path) much slower.

 Files are only created and deleted as part of the transactions of the database:
 Each value gets a new file, which is deleted again if the write is rolled back,
 and the files of replaced or deleted values are deleted when the transaction is committed.
 If the process ends during a transaction, or a file can't be deleted, unreferenced files remain in the directory,
 which can be removed with ``removeUnreferencedFiles()``.

 - Note: The directory belongs to the storage. Other files in the directory are deleted by ``removeUnreferencedFiles()``.
 - Note: The database and the directory must be used together. Opening the database with ``SQLiteStorage``
   reports an error for each value stored in a file.
 - Note: See ``SQLiteStorage`` for the handling of errors, batches, proxies and concurrent access.
 */
public final class SQLiteFileStorage: SynchronousStorage, Sendable {

    /// The default minimum size of values stored in files.
    /// Above about 100 kB, reading blobs from files is faster than reading them from SQLite.
    public static let defaultMinimumFileSize = 100_000

    /// The default types stored in files
    public static let defaultFileTypes: FileValueTypes = .data

    /// The database shared by the storage and all its proxies
    private let database: SQLiteDatabase

    /// The path in the database where the data of this storage is located
    public let prefix: Path

    /// The directory containing the files of large values
    public let directory: URL

    /// The value types that are stored in files, if they have at least ``minimumFileSize`` bytes
    public let fileTypes: FileValueTypes

    /// The minimum size in bytes of values that are stored in files
    public let minimumFileSize: Int

    /**
     Open or create a database file, and a directory for large values.
     - Parameter url: The url of the database file.
     - Parameter directory: The directory for the files of large values, which is created if needed.
     - Parameter fileTypes: The value types that are stored in files, if they are large enough.
       Changing the types only affects new values.
     - Parameter minimumFileSize: The minimum size in bytes of values that are stored in files.
       Changing the size only affects new values.
     - Parameter encoding: The encoding of paths, lists and maps. The same encoding must be used every time the database is opened.
     - Parameter lockingMode: The access of other connections to the database file while it's open.
     - Parameter errorHandler: A closure called when an operation fails.
     - Throws: ``SQLiteStorageError``, if the database can't be opened, is locked by another connection, or has an incompatible schema,
       or an error of `FileManager`, if the directory can't be created.
     */
    public convenience init(
        url: URL,
        directory: URL,
        fileTypes: FileValueTypes = defaultFileTypes,
        minimumFileSize: Int = defaultMinimumFileSize,
        encoding: any ValueEncoding = BinaryValueEncoding(),
        lockingMode: SQLiteLockingMode = .normal,
        errorHandler: (@Sendable (any Error) -> Void)? = nil
    ) throws {
        try self.init(path: url.path(percentEncoded: false), directory: directory, fileTypes: fileTypes, minimumFileSize: minimumFileSize, encoding: encoding, lockingMode: lockingMode, errorHandler: errorHandler)
    }

    /**
     Open or create a database, and a directory for large values.
     - Parameter path: The path of the database file, or `:memory:` for a temporary in-memory database.
     - Parameter directory: The directory for the files of large values, which is created if needed.
     - Parameter fileTypes: The value types that are stored in files, if they are large enough.
       Changing the types only affects new values.
     - Parameter minimumFileSize: The minimum size in bytes of values that are stored in files.
       Changing the size only affects new values.
     - Parameter encoding: The encoding of paths, lists and maps. The same encoding must be used every time the database is opened.
     - Parameter lockingMode: The access of other connections to the database file while it's open. Has no effect for in-memory databases.
     - Parameter errorHandler: A closure called when an operation fails.
     - Throws: ``SQLiteStorageError``, if the database can't be opened, is locked by another connection, or has an incompatible schema,
       or an error of `FileManager`, if the directory can't be created.
     */
    public convenience init(
        path: String = ":memory:",
        directory: URL,
        fileTypes: FileValueTypes = defaultFileTypes,
        minimumFileSize: Int = defaultMinimumFileSize,
        encoding: any ValueEncoding = BinaryValueEncoding(),
        lockingMode: SQLiteLockingMode = .normal,
        errorHandler: (@Sendable (any Error) -> Void)? = nil
    ) throws {
        let files = try ExternalFiles(directory: directory, types: fileTypes, minimumSize: minimumFileSize)
        let database = try SQLiteDatabase(path: path, encoding: encoding, lockingMode: lockingMode, files: files, errorHandler: errorHandler)
        self.init(database: database, prefix: [], directory: directory, fileTypes: fileTypes, minimumFileSize: minimumFileSize)
    }

    /**
     Create a storage for a sub-path of a database.
     - Parameter database: The database to store the data in
     - Parameter prefix: The absolute path in the database where the data of the storage is located
     - Parameter directory: The directory containing the files of large values
     - Parameter fileTypes: The value types that are stored in files
     - Parameter minimumFileSize: The minimum size in bytes of values that are stored in files
     */
    private init(
        database: SQLiteDatabase,
        prefix: Path,
        directory: URL,
        fileTypes: FileValueTypes,
        minimumFileSize: Int
    ) {
        self.database = database
        self.prefix = prefix
        self.directory = directory
        self.fileTypes = fileTypes
        self.minimumFileSize = minimumFileSize
    }

    /**
     Get a storage which keeps all data below a sub-path of this storage.

     The returned storage shares the database and the files (including encoding, file types and error handler) with this storage.
     - Parameter path: The path relative to this storage
     - Returns: A storage where all paths are relative to `path`
     */
    public func storage(at path: Path) -> SQLiteFileStorage {
        SQLiteFileStorage(
            database: database,
            prefix: prefix + path,
            directory: directory,
            fileTypes: fileTypes,
            minimumFileSize: minimumFileSize)
    }

    // MARK: Batches

    /**
     Perform multiple operations in a single transaction.

     See ``SQLiteStorage/batch(_:)`` for details.
     Files of the batch are written immediately, and deleted if the batch is rolled back.
     Files of replaced or deleted values are deleted when the batch is committed.
     - Parameter body: The operations to perform
     - Returns: The result of `body`
     - Throws: The error thrown by `body`, in which case all changes of the batch are rolled back.
       Errors when committing the batch are reported to the error handler, and roll back all changes of the batch.
     */
    @discardableResult
    public func batch<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        try database.batch(body)
    }

    // MARK: Files

    /**
     Delete all files in the directory which are not referenced by the database.

     Unreferenced files remain if the process ends while a write or delete is in progress, or if a file can't be deleted.
     Since all files in the directory are checked, this can take a while for large databases,
     so it should be called occasionally, e.g. after opening the storage.
     Files of a batch in progress are kept.
     - Returns: The number of deleted files
     */
    @discardableResult
    public func removeUnreferencedFiles() -> Int {
        database.synchronized { try $0.removeUnreferencedFiles() } ?? 0
    }

    // MARK: Provider

    /**
     Get the samples of a path and its descendants.

     See ``SQLiteStorage/tree(for:from:to:depth:limitPerNode:)`` for the interval rules.
     Values stored in files are read when the tree is requested.
     - Parameter path: The path relative to ``prefix``
     - Parameter start: The start of the time interval, or `nil` for no bound
     - Parameter end: The end of the time interval, or `nil` for no bound
     - Parameter depth: The number of levels below `path` to include, or `nil` for the full tree
     - Parameter limitPerNode: The maximum number of samples per node, or `nil` for no limit
     - Returns: The samples, or an empty tree if the path doesn't exist or an error occurred (including missing files)
     */
    public func tree(for path: Path, from start: Timestamp?, to end: Timestamp?, depth: Int?, limitPerNode: Int?) -> SampleTree {
        let result = database.synchronized {
            try $0.tree(for: prefix + path, from: start, to: end, depth: depth, limit: limitPerNode)
        }
        return result ?? SampleTree()
    }

    // MARK: Receiver

    /**
     Save a tree of samples.

     The tree is written in a single transaction, which is rolled back entirely (including new files) if an error occurs.
     Samples with the same path and timestamp as an existing sample replace it.
     - Parameter tree: The samples to save
     - Parameter path: The path of the tree relative to ``prefix``
     - Returns: A completed request, since the samples are written synchronously
     */
    @discardableResult
    public func accept(_ tree: SampleTree, for path: Path) -> any Request {
        database.synchronized {
            try $0.accept(tree, for: prefix + path)
        }
        return CompletedRequest()
    }

    // MARK: Storage

    /**
     Delete the samples of a path and its descendants, including their files.

     See ``SQLiteStorage/delete(path:from:to:depth:limitPerNode:)`` for details.
     - Parameter path: The path relative to ``prefix``
     - Parameter start: The start of the time interval, or `nil` for no bound
     - Parameter end: The end of the time interval, or `nil` for no bound
     - Parameter depth: The number of levels below `path` to include, or `nil` for the full tree
     - Parameter limitPerNode: The maximum number of samples to delete per node, in the sort order of reads, or `nil` to delete all samples in the interval
     - Returns: A completed request, since the samples are deleted synchronously
     */
    @discardableResult
    public func delete(path: Path, from start: Timestamp?, to end: Timestamp?, depth: Int?, limitPerNode: Int?) -> any Request {
        database.synchronized {
            try $0.delete(path: prefix + path, from: start, to: end, depth: depth, limit: limitPerNode)
        }
        return CompletedRequest()
    }
}
