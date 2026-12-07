import Foundation
import Soil

/**
 A persistent synchronous storage based on SQLite.

 Each path is mapped to an integer id in the `ids` table, which stores the path component and the id of the parent node.
 The samples are stored in the `values` table, clustered by id and time,
 so that the history of a path is stored contiguously, and the most recent value is found with a single index seek.
 Values use the native SQLite types (`NULL`, `INTEGER`, `REAL`, `TEXT`, `BLOB`) where possible,
 while paths, lists and maps are converted with a ``ValueEncoding`` (``BinaryValueEncoding`` by default).
 Timestamps are stored relative to the reference date of `Date`, which preserves them exactly.
 See ``SQLiteDatabase`` for the full schema.

 A storage can provide a proxy for a sub-path with ``storage(at:)``,
 which behaves like a separate storage, but keeps all data below the sub-path of the same database:

 ```swift
 let storage = try SQLiteStorage(url: url)
 let app = storage.storage(at: ["app"])
 app.accept(.integer(1), for: ["a"]) // Stored at ["app", "a"]
 ```

 - Note: Each path can only have one sample per timestamp. A sample with the same timestamp replaces the previous one.
 Each write is a separate transaction. Use ``batch(_:)`` to combine many writes into a single transaction, which is much faster:

 ```swift
 storage.batch {
     storage.accept(.string("Alice"), for: ["person", "name"])
     storage.accept(.integer(30), for: ["person", "age"])
 }
 ```

 - Note: The `SynchronousStorage` functions can't throw. Errors are reported to the `errorHandler`, and a failed write is rolled back entirely.
 - Note: The ids are cached in memory, so the database file must not be modified by other connections while it is open.
   Use ``SQLiteLockingMode/exclusive`` to prevent other connections from accessing the file.
 */
public final class SQLiteStorage: SynchronousStorage, Sendable {

    /// The database shared by the storage and all its proxies
    private let database: SQLiteDatabase

    /// The path in the database where the data of this storage is located
    public let prefix: Path

    /**
     Open or create a database file.
     - Parameter url: The url of the database file.
     - Parameter encoding: The encoding of paths, lists and maps. The same encoding must be used every time the database is opened.
     - Parameter lockingMode: The access of other connections to the database file while it's open.
     - Parameter errorHandler: A closure called when an operation fails.
     - Throws: ``SQLiteStorageError``, if the database can't be opened, is locked by another connection, or has an incompatible schema.
     */
    public convenience init(url: URL, encoding: any ValueEncoding = BinaryValueEncoding(), lockingMode: SQLiteLockingMode = .normal, errorHandler: (@Sendable (any Error) -> Void)? = nil) throws {
        try self.init(path: url.path(percentEncoded: false), encoding: encoding, lockingMode: lockingMode, errorHandler: errorHandler)
    }

    /**
     Open or create a database.
     - Parameter path: The path of the database file, or `:memory:` for a temporary in-memory database.
     - Parameter encoding: The encoding of paths, lists and maps. The same encoding must be used every time the database is opened.
     - Parameter lockingMode: The access of other connections to the database file while it's open. Has no effect for in-memory databases.
     - Parameter errorHandler: A closure called when an operation fails.
     - Throws: ``SQLiteStorageError``, if the database can't be opened, is locked by another connection, or has an incompatible schema.
     */
    public convenience init(path: String = ":memory:", encoding: any ValueEncoding = BinaryValueEncoding(), lockingMode: SQLiteLockingMode = .normal, errorHandler: (@Sendable (any Error) -> Void)? = nil) throws {
        let database = try SQLiteDatabase(path: path, encoding: encoding, lockingMode: lockingMode, errorHandler: errorHandler)
        self.init(database: database, prefix: [])
    }

    /**
     Create a storage for a sub-path of a database.
     - Parameter database: The database to store the data in
     - Parameter prefix: The absolute path in the database where the data of the storage is located
     */
    private init(database: SQLiteDatabase, prefix: Path) {
        self.database = database
        self.prefix = prefix
    }

    /**
     Get a storage which keeps all data below a sub-path of this storage.

     The returned storage shares the database (including encoding and error handler) with this storage.
     - Parameter path: The path relative to this storage
     - Returns: A storage where all paths are relative to `path`
     */
    public func storage(at path: Path) -> SQLiteStorage {
        SQLiteStorage(database: database, prefix: prefix + path)
    }

    // MARK: Batches

    /**
     Perform multiple operations in a single transaction.

     Every write of a storage is a separate transaction, which writes at least one page to the database file.
     Combining writes into a batch makes them much faster, e.g. when setting multiple related values:

     ```swift
     storage.batch {
         storage.accept(.string("Alice"), for: ["person", "name"])
         storage.accept(.integer(30), for: ["person", "age"])
     }
     ```

     The operations behave as if they were performed separately:
     Reads observe all previous writes of the batch, and a failed write is rolled back alone and reported to the error handler.
     The batch applies to all proxies of the same database, and batches can be nested.

     All operations of the batch must be performed on the calling thread.
     Other threads wait until the batch is completed, so the error handler must not wait for other threads that access the storage.
     - Parameter body: The operations to perform
     - Returns: The result of `body`
     - Throws: The error thrown by `body`, in which case all changes of the batch are rolled back.
       Errors when committing the batch are reported to the error handler, and roll back all changes of the batch.
     */
    @discardableResult
    public func batch<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        try database.batch(body)
    }

    // MARK: Provider

    /**
     Get the samples of a path and its descendants.

     `start` is exclusive and `end` is inclusive. If `start > end`, the interval is reversed,
     so that `end` is the inclusive lower bound and `start` the exclusive upper bound.
     If a limit is given, the oldest samples are returned, unless only an `end` is given or the interval is reversed,
     in which case the most recent samples are returned.
     - Parameter path: The path relative to ``prefix``
     - Parameter start: The start of the time interval, or `nil` for no bound
     - Parameter end: The end of the time interval, or `nil` for no bound
     - Parameter depth: The number of levels below `path` to include, or `nil` for the full tree
     - Parameter limitPerNode: The maximum number of samples per node, or `nil` for no limit
     - Returns: The samples, or an empty tree if the path doesn't exist or an error occurred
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

     The tree is written in a single transaction, which is rolled back entirely if an error occurs.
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
     Delete the samples of a path and its descendants.

     The time interval, sort order and limit follow the same rules as ``tree(for:from:to:depth:limitPerNode:)``,
     so that a limit deletes exactly the samples of each node which a read with the same parameters returns.
     Descendants of `path` which no longer contain any samples are removed.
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
