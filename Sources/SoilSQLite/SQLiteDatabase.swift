import Foundation
import Soil

/**
 The shared database behind one or more ``SQLiteStorage`` instances.

 The data is stored in two tables:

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

 The `ids` table forms a tree, where each node stores only its own path component, so components can contain any characters.
 The full table is loaded into memory when the database is opened,
 so that resolving paths and traversing sub-trees requires no queries.
 New nodes are assigned the next unused id, which is tracked in memory.

 If a directory for files is configured, large values of the selected types are written to files,
 and the rows store the type code plus ``StoredType/fileOffset`` and the name of the file as `TEXT`.
 See ``ExternalFiles`` for the handling of files in transactions.

 The database is not thread-safe. All access must happen within ``synchronized(_:)`` or ``batch(_:)``.
 */
final class SQLiteDatabase: @unchecked Sendable {

    /// The current version of the database schema, stored in `PRAGMA user_version`
    private static let schemaVersion = 1

    /// The lock to synchronize access to the connection, the statements and the cached ids.
    /// It's recursive, so that the operations of a ``batch(_:)`` can acquire it again.
    private let lock = NSRecursiveLock()

    /// Indicates that a ``batch(_:)`` is in progress, so that operations use savepoints instead of transactions
    private var isInBatch = false

    /// The connection to the database file
    private let connection: SQLiteConnection

    /// The prepared statements, which are reused for all operations
    private let statements: Statements

    /// The root node of the cached id tree
    private var root: IdNode

    /// The largest id assigned to a node
    private var largestId: Int64

    /// The closure called with errors of operations performed in ``synchronized(_:)``
    private let errorHandler: (@Sendable (any Error) -> Void)?

    /// The encoding of values without a native SQLite type
    private let encoding: any ValueEncoding

    /// The files of large values, or `nil`, if all values are stored in the database
    private let files: ExternalFiles?

    /**
     Open or create a database, and load the cached ids.
     - Parameter path: The path of the database file, or `:memory:` for an in-memory database
     - Parameter encoding: The encoding of paths, lists and maps
     - Parameter lockingMode: The access of other connections to the database
     - Parameter files: The files of large values, or `nil` to store all values in the database
     - Parameter errorHandler: A closure called when an operation in ``synchronized(_:)`` or ``batch(_:)`` fails
     - Throws: ``SQLiteStorageError``, if the database can't be opened, or has an incompatible schema
     */
    init(path: String, encoding: any ValueEncoding, lockingMode: SQLiteLockingMode, files: ExternalFiles? = nil, errorHandler: (@Sendable (any Error) -> Void)?) throws {
        let connection = try SQLiteConnection(path: path)
        try Self.configure(connection, lockingMode: lockingMode)
        let statements = try Statements(connection: connection)
        (root, largestId) = try Self.loadIds(using: statements)
        self.connection = connection
        self.statements = statements
        self.encoding = encoding
        self.files = files
        self.errorHandler = errorHandler
    }

    /**
     Configure the connection, and create the schema if the database is new.
     - Parameter connection: The newly opened connection
     - Parameter lockingMode: The access of other connections to the database
     - Throws: ``SQLiteStorageError/unsupportedSchemaVersion(_:)``, if the database uses an unknown schema,
       or ``SQLiteStorageError/sqlite(code:message:)``, if the database is locked by another connection
     */
    private static func configure(_ connection: SQLiteConnection, lockingMode: SQLiteLockingMode) throws {
        if lockingMode == .exclusive {
            // Must be set before WAL is used, so that no shared memory for the WAL index is needed.
            // The lock is acquired by the first read below, and kept until the connection is closed.
            try connection.execute("PRAGMA locking_mode = EXCLUSIVE;")
        }
        // WAL is much faster for frequent small transactions, and `NORMAL` is safe with WAL
        try connection.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA temp_store = MEMORY;
            """)
        // A new database has version 0
        let version = try connection.prepare("PRAGMA user_version").use { statement in
            try statement.step() ? statement.int(at: 0) : 0
        }
        guard version != schemaVersion else {
            return
        }
        guard version == 0 else {
            throw SQLiteStorageError.unsupportedSchemaVersion(version)
        }
        try connection.execute("""
            BEGIN;
            CREATE TABLE ids (
                id INTEGER PRIMARY KEY,
                parent INTEGER NOT NULL,
                name TEXT NOT NULL,
                UNIQUE (parent, name)
            );
            CREATE TABLE "values" (
                id INTEGER NOT NULL,
                time REAL NOT NULL,
                type INTEGER NOT NULL,
                value,
                PRIMARY KEY (id, time)
            ) WITHOUT ROWID;
            PRAGMA user_version = \(schemaVersion);
            COMMIT;
            """)
    }

    /**
     Load the full id table into a tree.
     - Parameter statements: The prepared statements of the database
     - Returns: The root node (id 0) and the largest id in the table
     - Throws: ``SQLiteStorageError``, if the table can't be read, or a node refers to a missing parent
     */
    private static func loadIds(using statements: Statements) throws -> (root: IdNode, largestId: Int64) {
        let root = IdNode(id: 0)
        var nodes: [Int64: IdNode] = [0: root]
        var links: [(id: Int64, parent: Int64, name: PathComponent)] = []
        var largestId: Int64 = 0
        try statements.selectIds.use { statement in
            while try statement.step() {
                let id = statement.int64(at: 0)
                nodes[id] = IdNode(id: id)
                links.append((id, statement.int64(at: 1), statement.string(at: 2)))
                largestId = max(largestId, id)
            }
        }
        // Link after loading all nodes, so that the order of the rows doesn't matter
        for link in links {
            guard let parent = nodes[link.parent] else {
                throw SQLiteStorageError.invalidValue("Node \(link.id) refers to missing parent \(link.parent)")
            }
            parent.children[link.name] = nodes[link.id]
        }
        return (root, largestId)
    }

    // MARK: Synchronization

    /**
     Perform an operation while holding the lock.

     Errors are reported after releasing the lock, so that the error handler can access the storage.
     Within a ``batch(_:)``, the lock is still held by the batch, so the handler can only access the storage from the same thread.
     - Parameter operation: The operation to perform, which receives the database
     - Returns: The result of the operation, or `nil`, if an error occurred
     */
    @discardableResult
    func synchronized<T>(_ operation: (SQLiteDatabase) throws -> T) -> T? {
        let result = lock.withLock { Result { try operation(self) } }
        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            errorHandler?(error)
            return nil
        }
    }

    /**
     Run an operation in a transaction, which is rolled back if an error occurs.

     After a rollback, the cached ids are reloaded from the database,
     since the operation may have added nodes that no longer exist.
     - Parameter body: The operation to perform in the transaction
     - Throws: The error thrown by `body`, or ``SQLiteStorageError``, if the transaction can't be started or committed
     */
    private func transaction(_ body: () throws -> Void) throws {
        guard !isInBatch else {
            // Within a batch, a savepoint allows rolling back only the failed operation
            try savepoint(body)
            return
        }
        try statements.begin.use { try $0.step() }
        do {
            try body()
            try statements.commit.use { try $0.step() }
        } catch {
            rollback()
            throw error
        }
        files?.commit()
    }

    /**
     Run an operation in a savepoint within the transaction of a batch.

     If an error occurs, only the changes of the operation are rolled back, and the batch continues.
     - Parameter body: The operation to perform
     - Throws: The error thrown by `body`, or ``SQLiteStorageError``, if the savepoint can't be created or released
     */
    private func savepoint(_ body: () throws -> Void) throws {
        try statements.savepoint.use { try $0.step() }
        let mark = files?.mark
        do {
            try body()
            try statements.releaseSavepoint.use { try $0.step() }
        } catch {
            // Rolling back to a savepoint keeps it on the stack, so it must be released afterwards
            _ = try? statements.rollbackToSavepoint.use { try $0.step() }
            _ = try? statements.releaseSavepoint.use { try $0.step() }
            if let mark {
                files?.rollback(to: mark)
            }
            reloadIds()
            throw error
        }
    }

    /// Roll back the current transaction, delete the files it created, and reload the cached ids, which may contain rolled back changes
    private func rollback() {
        _ = try? statements.rollback.use { try $0.step() }
        files?.rollback()
        reloadIds()
    }

    /// Replace the cached ids with the content of the `ids` table
    private func reloadIds() {
        if let (root, largestId) = try? Self.loadIds(using: statements) {
            self.root = root
            self.largestId = largestId
        }
    }

    /**
     Perform multiple operations in a single transaction.

     Each transaction writes at least one page to the database file when it's committed,
     which is most of the cost of a small write. A batch commits all of its writes at once.

     Operations within the batch still behave as if they were performed separately:
     A failed operation is rolled back alone (using a savepoint) and reported to the error handler,
     and reads observe all previous writes of the batch.
     Batches can be nested, in which case the inner batch is part of the outer one.

     The lock is held for the whole batch, so other threads have to wait until it completes.
     - Parameter body: The operations to perform
     - Returns: The result of `body`
     - Throws: The error thrown by `body`, in which case all changes of the batch are rolled back.
       Errors when starting or committing the transaction are reported to the error handler.
       If the transaction can't be started, the operations are performed without a batch.
       If it can't be committed, all changes of the batch are rolled back.
     */
    func batch<T, E: Error>(_ body: () throws(E) -> T) throws(E) -> T {
        var failure: (any Error)?
        // Report errors after releasing the lock (the `defer` statements run in reverse order)
        defer {
            if let failure {
                errorHandler?(failure)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard !isInBatch else {
            return try body()
        }
        do {
            try statements.begin.use { try $0.step() }
        } catch {
            failure = error
            return try body()
        }
        isInBatch = true
        let result: T
        do {
            result = try body()
        } catch {
            isInBatch = false
            rollback()
            throw error
        }
        isInBatch = false
        do {
            try statements.commit.use { try $0.step() }
            files?.commit()
        } catch {
            failure = error
            rollback()
        }
        return result
    }

    /**
     Run multiple reads in a single transaction.

     Each statement outside of a transaction acquires and releases the read lock of the database,
     which is a large part of the cost of a query. A transaction acquires the lock only once.
     - Parameter body: The reads to perform in the transaction
     - Returns: The result of `body`
     - Throws: The error thrown by `body`, or ``SQLiteStorageError``, if the transaction can't be started or ended
     */
    private func readTransaction<T>(_ body: () throws -> T) throws -> T {
        guard !isInBatch else {
            // Already within the transaction of the batch
            return try body()
        }
        try statements.begin.use { try $0.step() }
        do {
            let result = try body()
            try statements.commit.use { try $0.step() }
            return result
        } catch {
            // Nothing was modified, so the cached ids don't need to be reloaded
            _ = try? statements.rollback.use { try $0.step() }
            throw error
        }
    }

    // MARK: Ids

    /**
     Get the node of a path, if it exists.
     - Parameter path: The absolute path of the node
     - Returns: The cached node, or `nil`, if the path has no node
     */
    private func node(for path: Path) -> IdNode? {
        var current = root
        for component in path {
            guard let child = current.children[component] else {
                return nil
            }
            current = child
        }
        return current
    }

    /**
     Get the child of a node, and create it if needed.

     New nodes are inserted into the `ids` table, so this must be called within a ``transaction(_:)``.
     - Parameter name: The path component of the child
     - Parameter parent: The node to get the child of
     - Returns: The existing or newly created child
     */
    private func child(named name: PathComponent, of parent: IdNode) throws -> IdNode {
        if let child = parent.children[name] {
            return child
        }
        let id = largestId + 1
        try statements.insertId.use { statement in
            try statement.bind(id, at: 1)
            try statement.bind(parent.id, at: 2)
            try statement.bind(name, at: 3)
            try statement.step()
        }
        largestId = id
        let child = IdNode(id: id)
        parent.children[name] = child
        return child
    }

    // MARK: Reading

    /**
     Read the samples of a path and its descendants.
     - Parameter path: The absolute path of the tree
     - Parameter start: The exclusive start of the time interval, or `nil` for no lower bound
     - Parameter end: The inclusive end of the time interval, or `nil` for no upper bound
     - Parameter depth: The number of levels below `path` to include, or `nil` for the full tree
     - Parameter limit: The maximum number of samples per node, or `nil` for no limit
     - Returns: The samples, or an empty tree if the path doesn't exist
     - Note: See ``TimeBounds`` for the handling of reversed intervals.
     */
    func tree(for path: Path, from start: Timestamp?, to end: Timestamp?, depth: Int?, limit: Int?) throws -> SampleTree {
        guard let node = node(for: path) else {
            return SampleTree()
        }
        let query = SampleQuery(start: start, end: end, limit: limit, encoding: encoding, files: files, statements: statements)
        // A single node needs only one query, which runs in an implicit transaction
        guard depth.map({ $0 > 0 }) ?? true, !node.children.isEmpty else {
            return try tree(of: node, depth: depth, query: query)
        }
        return try readTransaction {
            try tree(of: node, depth: depth, query: query)
        }
    }

    /**
     Recursively read the samples of a node and its children, up to the given depth.
     - Parameter node: The node to read the samples of
     - Parameter depth: The number of levels below `node` to include, or `nil` for the full tree
     - Parameter query: The query to select the samples of each node
     - Returns: The samples of the node and its descendants
     */
    private func tree(of node: IdNode, depth: Int?, query: SampleQuery) throws -> SampleTree {
        let samples = try query.samples(for: node.id)
        if let depth, depth <= 0 {
            return SampleTree(samples: samples)
        }
        let childDepth = depth.map { $0 - 1 }
        let children = try node.children.mapValues { try tree(of: $0, depth: childDepth, query: query) }
        return SampleTree(samples: samples, children: children)
    }

    // MARK: Writing

    /**
     Save a tree of samples in a single transaction.

     Samples with the same path and timestamp as an existing sample replace it.
     - Parameter tree: The samples to save
     - Parameter path: The absolute path of the tree
     */
    func accept(_ tree: SampleTree, for path: Path) throws {
        try transaction {
            // The nodes along the path are only created if the tree contains samples
            try save(tree) {
                try path.reduce(root) { try child(named: $1, of: $0) }
            }
        }
    }

    /**
     Save a tree at a node.
     - Parameter tree: The tree to save
     - Parameter resolve: Get the node of the tree. It's only called if the tree contains samples, so that no empty nodes are created.
     */
    private func save(_ tree: SampleTree, at resolve: () throws -> IdNode) throws {
        // Resolve the node lazily and at most once, either for the samples or the first child with samples
        var resolved: IdNode?
        func node() throws -> IdNode {
            if let resolved {
                return resolved
            }
            let node = try resolve()
            resolved = node
            return node
        }
        let samples = tree.samples
        if !samples.isEmpty {
            let id = try node().id
            try statements.insertValue.use { statement in
                for sample in samples {
                    let time = sample.time.timeIntervalSinceReferenceDate
                    try statement.bind(id, at: 1)
                    try statement.bind(time, at: 2)
                    if let files {
                        try bind(sample.value, replacing: time, of: id, to: statement, files: files)
                    } else {
                        try statement.bind(StoredType(sample.value).rawValue, at: 3)
                        try statement.bind(sample.value, at: 4, encoding: encoding)
                    }
                    try statement.step()
                    // All parameters are rebound, so the bindings don't need to be cleared
                    statement.reset()
                }
            }
        }
        for (name, child) in tree.children {
            try save(child) { try self.child(named: name, of: node()) }
        }
    }

    /**
     Bind the type and value of a sample, and write large values of the selected types to a file.

     The file of a replaced value is removed when the transaction is committed.
     - Parameter value: The value of the sample
     - Parameter time: The timestamp of the sample, to find a replaced value
     - Parameter id: The id of the node
     - Parameter statement: The insert statement, with the type at index 3 and the value at index 4
     - Parameter files: The files of large values
     */
    private func bind(_ value: Value, replacing time: Double, of id: Int64, to statement: SQLiteStatement, files: ExternalFiles) throws {
        // `INSERT OR REPLACE` doesn't report the replaced row, so its file is selected before.
        // This is needed for all types, since the value may have been stored with other selected types.
        try statements.selectFile.use { select in
            try select.bind(id, at: 1)
            try select.bind(time, at: 2)
            if try select.step() {
                files.remove(select.string(at: 0))
            }
        }
        let type = StoredType(value)
        // Types which can't be stored in files have no option, and the empty set is always contained
        let option = FileValueTypes(type)
        guard !option.isEmpty, files.types.contains(option) else {
            try statement.bind(type.rawValue, at: 3)
            try statement.bind(value, at: 4, encoding: encoding)
            return
        }
        let content: Data
        switch value {
        case .data(let data):
            content = data
        case .string(let string):
            // Check the size first, so that small strings aren't copied
            guard string.utf8.count >= files.minimumSize else {
                try statement.bind(type.rawValue, at: 3)
                try statement.bind(string, at: 4)
                return
            }
            content = Data(string.utf8)
        default:
            // The size is only known after encoding, so the encoded content is bound directly if it's small
            content = try encoding.encodeContent(of: value)
        }
        guard content.count >= files.minimumSize else {
            try statement.bind(type.rawValue, at: 3)
            try statement.bind(content, at: 4)
            return
        }
        try statement.bind(type.fileCode, at: 3)
        try statement.bind(try files.write(content), at: 4)
    }

    // MARK: Deleting

    /**
     Delete the samples of a path and its descendants in a single transaction.

     Descendants of `path` which no longer contain any samples are removed from the `ids` table.
     - Parameter path: The absolute path of the tree
     - Parameter start: The exclusive start of the time interval, or `nil` for no lower bound
     - Parameter end: The inclusive end of the time interval, or `nil` for no upper bound
     - Parameter depth: The number of levels below `path` to include, or `nil` for the full tree
     - Parameter limit: The maximum number of samples to delete per node, in the sort order of reads, or `nil` to delete all samples in the interval
     - Note: See ``TimeBounds`` for the handling of reversed intervals, and ``SampleQuery`` for the sort order.
     */
    func delete(path: Path, from start: Timestamp?, to end: Timestamp?, depth: Int?, limit: Int?) throws {
        guard let node = node(for: path) else {
            return
        }
        // A limit of zero deletes no samples
        if let limit, limit <= 0 {
            return
        }
        try transaction {
            var changes = 0
            if limit != nil {
                // Delete exactly the samples that a read with the same parameters would return
                let query = SampleQuery(start: start, end: end, limit: limit, encoding: encoding, files: files, statements: statements)
                try deleteValues(of: node, depth: depth, query: query, changes: &changes)
            } else {
                let bounds = TimeBounds(start: start, end: end)
                let statement = bounds.isReversed ? statements.deleteValuesReversed : statements.deleteValues
                try deleteValues(of: node, depth: depth, bounds: bounds, using: statement, changes: &changes)
            }
            // Nodes only become empty when values are deleted, and only children are removed
            guard changes > 0, depth.map({ $0 > 0 }) ?? true else {
                return
            }
            try removeEmptyChildren(of: node, depth: depth)
        }
    }

    /**
     Recursively delete the samples of a node and its children, up to the given depth.
     - Parameter node: The node to delete the samples of
     - Parameter depth: The number of levels below `node` to include, or `nil` for the full tree
     - Parameter bounds: The time interval of the samples to delete
     - Parameter statement: The delete statement matching the direction of `bounds`
     - Parameter changes: Incremented by the number of deleted samples
     */
    private func deleteValues(of node: IdNode, depth: Int?, bounds: TimeBounds, using statement: SQLiteStatement, changes: inout Int) throws {
        if let files {
            // The files are removed when the transaction is committed
            let select = bounds.isReversed ? statements.selectFilesReversed : statements.selectFiles
            try select.use { select in
                try select.bind(node.id, at: 1)
                try select.bind(bounds.lower, at: 2)
                try select.bind(bounds.upper, at: 3)
                while try select.step() {
                    files.remove(select.string(at: 0))
                }
            }
        }
        try statement.use { statement in
            try statement.bind(node.id, at: 1)
            try statement.bind(bounds.lower, at: 2)
            try statement.bind(bounds.upper, at: 3)
            try statement.step()
        }
        changes += connection.changes
        if let depth, depth <= 0 {
            return
        }
        let childDepth = depth.map { $0 - 1 }
        for child in node.children.values {
            try deleteValues(of: child, depth: childDepth, bounds: bounds, using: statement, changes: &changes)
        }
    }

    /**
     Recursively delete the first samples of a node and its children (in the sort order of the query), up to the given depth.
     - Parameter node: The node to delete the samples of
     - Parameter depth: The number of levels below `node` to include, or `nil` for the full tree
     - Parameter query: The query selecting the samples to delete for each node
     - Parameter changes: Incremented by the number of deleted samples
     */
    private func deleteValues(of node: IdNode, depth: Int?, query: SampleQuery, changes: inout Int) throws {
        // Select the times first, since rows shouldn't be deleted while the select statement is stepping through them
        for time in try query.times(for: node.id) {
            if let files {
                // The file is removed when the transaction is committed
                try statements.selectFile.use { select in
                    try select.bind(node.id, at: 1)
                    try select.bind(time, at: 2)
                    if try select.step() {
                        files.remove(select.string(at: 0))
                    }
                }
            }
            try statements.deleteValue.use { statement in
                try statement.bind(node.id, at: 1)
                try statement.bind(time, at: 2)
                try statement.step()
            }
            changes += connection.changes
        }
        if let depth, depth <= 0 {
            return
        }
        let childDepth = depth.map { $0 - 1 }
        for child in node.children.values {
            try deleteValues(of: child, depth: childDepth, query: query, changes: &changes)
        }
    }

    /**
     Remove all descendants of a node that don't contain any values in their sub-tree.

     The node itself is kept, which mirrors the behaviour of `InMemorySynchronousStorage`.
     Nodes below the deleted range were not modified, so they (and their ancestors) are kept.
     - Parameter node: The node to remove the empty descendants of
     - Parameter depth: The number of levels below `node` where values were deleted, or `nil` for the full tree
     */
    private func removeEmptyChildren(of node: IdNode, depth: Int?) throws {
        let childDepth = depth.map { $0 - 1 }
        for (name, child) in node.children {
            // Process the children first, so that a node whose children were all removed can be removed as well
            if childDepth.map({ $0 > 0 }) ?? true {
                try removeEmptyChildren(of: child, depth: childDepth)
            }
            guard child.children.isEmpty, try !hasValues(child) else {
                continue
            }
            try statements.deleteId.use { statement in
                try statement.bind(child.id, at: 1)
                try statement.step()
            }
            node.children[name] = nil
        }
    }

    /**
     Check if a node has any samples, ignoring its children.
     - Parameter node: The node to check
     - Returns: `true`, if the node has at least one sample
     */
    private func hasValues(_ node: IdNode) throws -> Bool {
        try statements.hasValues.use { statement in
            try statement.bind(node.id, at: 1)
            return try statement.step() && statement.int64(at: 0) != 0
        }
    }

    // MARK: Files

    /**
     Delete all files in the file directory which are not referenced by the database.

     Unreferenced files remain if the process ends during a write or delete,
     or if a file can't be deleted. Files of the current batch are kept.
     - Returns: The number of deleted files, or `0`, if no file directory is configured
     */
    func removeUnreferencedFiles() throws -> Int {
        guard let files else {
            return 0
        }
        var referenced: Set<String> = []
        try statements.selectAllFiles.use { statement in
            while try statement.step() {
                referenced.insert(statement.string(at: 0))
            }
        }
        return try files.removeFiles(except: referenced)
    }
}

// MARK: - Id tree

/// A cached node of the `ids` table
private final class IdNode {

    /// The id of the node in the `ids` table
    let id: Int64

    /// The child nodes, keyed by their path component
    var children: [PathComponent: IdNode] = [:]

    /**
     Create a node without children.
     - Parameter id: The id of the node in the `ids` table
     */
    init(id: Int64) {
        self.id = id
    }
}

// MARK: - Statements

/**
 The prepared statements used by the database.

 The parameters are numbered explicitly (`?1`, `?2`, ...) to match the indices used for binding.
 Time intervals are passed as `?2` (lower bound) and `?3` (upper bound), see ``TimeBounds``.
 */
private struct Statements {

    // Transactions
    let begin: SQLiteStatement
    let commit: SQLiteStatement
    let rollback: SQLiteStatement

    // Savepoints for the operations within a batch
    let savepoint: SQLiteStatement
    let releaseSavepoint: SQLiteStatement
    let rollbackToSavepoint: SQLiteStatement

    /// Select all rows of the `ids` table
    let selectIds: SQLiteStatement

    /// Insert a node with id, parent id and name
    let insertId: SQLiteStatement

    /// Delete a node by id
    let deleteId: SQLiteStatement

    /// Check if a node has any values
    let hasValues: SQLiteStatement

    /// Select samples in an interval `(lower, upper]`, ascending
    let selectAscending: SQLiteStatement

    /// Select samples in an interval `(lower, upper]`, descending
    let selectDescending: SQLiteStatement

    /// Select samples in an interval `[lower, upper)`, descending
    let selectReversed: SQLiteStatement

    /// Insert a sample, replacing an existing sample with the same id and time
    let insertValue: SQLiteStatement

    /// Delete a single value with id and time
    let deleteValue: SQLiteStatement

    /// Delete values in an interval `(lower, upper]`
    let deleteValues: SQLiteStatement

    /// Delete values in an interval `[lower, upper)`
    let deleteValuesReversed: SQLiteStatement

    /// Select the file name of a value with id and time, if it's stored in a file
    let selectFile: SQLiteStatement

    /// Select the file names of values in an interval `(lower, upper]`
    let selectFiles: SQLiteStatement

    /// Select the file names of values in an interval `[lower, upper)`
    let selectFilesReversed: SQLiteStatement

    /// Select the file names of all values stored in files
    let selectAllFiles: SQLiteStatement

    /**
     Prepare all statements.
     - Parameter connection: The connection to prepare the statements on. The schema must already exist.
     */
    init(connection: SQLiteConnection) throws {
        begin = try connection.prepare("BEGIN")
        commit = try connection.prepare("COMMIT")
        rollback = try connection.prepare("ROLLBACK")

        savepoint = try connection.prepare("SAVEPOINT operation")
        releaseSavepoint = try connection.prepare("RELEASE operation")
        rollbackToSavepoint = try connection.prepare("ROLLBACK TO operation")

        selectIds = try connection.prepare("SELECT id, parent, name FROM ids")
        insertId = try connection.prepare("INSERT INTO ids (id, parent, name) VALUES (?1, ?2, ?3)")
        deleteId = try connection.prepare("DELETE FROM ids WHERE id = ?1")

        hasValues = try connection.prepare(#"SELECT EXISTS (SELECT 1 FROM "values" WHERE id = ?1)"#)

        let select = #"SELECT time, type, value FROM "values" WHERE id = ?1"#
        // No `LIMIT ?`: Binding a limit expires the statement, so it would be compiled again on every use.
        // The limit is applied while stepping instead, which is just as fast, since the rows are read in index order.
        selectAscending = try connection.prepare("\(select) AND time > ?2 AND time <= ?3 ORDER BY time ASC")
        selectDescending = try connection.prepare("\(select) AND time > ?2 AND time <= ?3 ORDER BY time DESC")
        selectReversed = try connection.prepare("\(select) AND time >= ?2 AND time < ?3 ORDER BY time DESC")

        insertValue = try connection.prepare(#"INSERT OR REPLACE INTO "values" (id, time, type, value) VALUES (?1, ?2, ?3, ?4)"#)

        let delete = #"DELETE FROM "values" WHERE id = ?1"#
        deleteValue = try connection.prepare("\(delete) AND time = ?2")
        deleteValues = try connection.prepare("\(delete) AND time > ?2 AND time <= ?3")
        deleteValuesReversed = try connection.prepare("\(delete) AND time >= ?2 AND time < ?3")

        let fileOffset = StoredType.fileOffset
        let selectFileValues = #"SELECT value FROM "values" WHERE id = ?1 AND type >= "# + "\(fileOffset)"
        selectFile = try connection.prepare("\(selectFileValues) AND time = ?2")
        selectFiles = try connection.prepare("\(selectFileValues) AND time > ?2 AND time <= ?3")
        selectFilesReversed = try connection.prepare("\(selectFileValues) AND time >= ?2 AND time < ?3")
        selectAllFiles = try connection.prepare(#"SELECT value FROM "values" WHERE type >= "# + "\(fileOffset)")
    }
}

// MARK: - Intervals

/**
 The bounds of a time interval, following the SOIL rules.

 `start` is exclusive and `end` is inclusive, unless `start > end`,
 in which case `end` is the inclusive lower bound and `start` the exclusive upper bound.
 Missing bounds are replaced by infinity, so that the same statements can be used for all intervals.
 */
private struct TimeBounds {

    /// The lower bound in seconds since the reference date (exclusive, unless reversed)
    let lower: Double

    /// The upper bound in seconds since the reference date (inclusive, unless reversed)
    let upper: Double

    /// Indicates that `start > end`, so that `lower` is inclusive and `upper` is exclusive
    let isReversed: Bool

    /**
     Determine the bounds of an interval.
     - Parameter start: The start of the interval, or `nil` for no bound
     - Parameter end: The end of the interval, or `nil` for no bound
     */
    init(start: Timestamp?, end: Timestamp?) {
        let start = start?.timeIntervalSinceReferenceDate
        let end = end?.timeIntervalSinceReferenceDate
        if let start, let end, start > end {
            lower = end
            upper = start
            isReversed = true
        } else {
            lower = start ?? -.infinity
            upper = end ?? .infinity
            isReversed = false
        }
    }
}

/**
 The selection of samples for each node of a tree request.

 The ordering determines which samples are returned when a limit is applied:
 - No start given, or a reversed interval: the most recent samples, in descending order
 - Otherwise: the oldest samples, in ascending order
 */
private struct SampleQuery {

    /// The select statement matching the interval
    let statement: SQLiteStatement

    /// The time interval of the samples
    let bounds: TimeBounds

    /// The maximum number of samples per node
    let limit: Int

    /// The encoding of values without a native SQLite type
    let encoding: any ValueEncoding

    /// The files of large values, if configured
    let files: ExternalFiles?

    /**
     Create a query for a time interval.
     - Parameter start: The start of the interval, or `nil` for no bound
     - Parameter end: The end of the interval, or `nil` for no bound
     - Parameter limit: The maximum number of samples per node, or `nil` for no limit. Negative values are treated as `0`.
     - Parameter encoding: The encoding of values without a native SQLite type
     - Parameter files: The files of large values, if configured
     - Parameter statements: The statements to select the matching query from
     */
    init(start: Timestamp?, end: Timestamp?, limit: Int?, encoding: any ValueEncoding, files: ExternalFiles?, statements: Statements) {
        self.encoding = encoding
        self.files = files
        bounds = TimeBounds(start: start, end: end)
        self.limit = limit.map { max(0, $0) } ?? .max
        if bounds.isReversed {
            statement = statements.selectReversed
        } else if start == nil {
            // No start given: descending
            statement = statements.selectDescending
        } else {
            statement = statements.selectAscending
        }
    }

    /**
     Read the matching samples of a single node.
     - Parameter id: The id of the node
     - Returns: The samples in the order of the query
     */
    func samples(for id: Int64) throws -> [Sample] {
        guard limit > 0 else {
            return []
        }
        return try statement.use { statement in
            try statement.bind(id, at: 1)
            try statement.bind(bounds.lower, at: 2)
            try statement.bind(bounds.upper, at: 3)
            var samples: [Sample] = []
            // The remaining rows are discarded when the statement is reset
            while samples.count < limit, try statement.step() {
                let time = Date(timeIntervalSinceReferenceDate: statement.double(at: 0))
                let value = if let files {
                    try statement.value(type: 1, value: 2, encoding: encoding, files: files)
                } else {
                    try statement.value(type: 1, value: 2, encoding: encoding)
                }
                samples.append(Sample(value: value, timestamp: time))
            }
            return samples
        }
    }

    /**
     Read the times of the matching samples of a single node, without decoding the values.
     - Parameter id: The id of the node
     - Returns: The times of the samples in seconds since the reference date, in the order of the query
     */
    func times(for id: Int64) throws -> [Double] {
        guard limit > 0 else {
            return []
        }
        return try statement.use { statement in
            try statement.bind(id, at: 1)
            try statement.bind(bounds.lower, at: 2)
            try statement.bind(bounds.upper, at: 3)
            var times: [Double] = []
            while times.count < limit, try statement.step() {
                times.append(statement.double(at: 0))
            }
            return times
        }
    }
}
