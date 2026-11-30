import Foundation

/**
 The files of large values, which are stored outside of the database.

 Each value is written to a new file with a unique name, which is stored in the `values` table instead of the data.
 Files are never modified, so a file always matches the committed row that refers to it.

 Files are created and removed outside of the SQLite transactions, so the changes are tracked until the transaction ends:
 - New files are written immediately, and deleted again if the transaction is rolled back.
 - Files of replaced or deleted values are only deleted when the transaction is committed.

 If the process ends before a transaction is completed, unreferenced files may remain,
 which can be removed with ``SQLiteDatabase/removeUnreferencedFiles()``.

 The files are not thread-safe. All access must be synchronized by the database.
 */
final class ExternalFiles {

    /**
     A position in the pending changes, used to roll back the changes of a savepoint.
     */
    struct Mark {

        /// The number of created files when the mark was taken
        fileprivate let created: Int

        /// The number of removed files when the mark was taken
        fileprivate let removed: Int
    }

    /// The directory containing the files
    let directory: URL

    /// The value types that are stored in files, if they are large enough
    let types: FileValueTypes

    /// The minimum size in bytes of values that are stored in files
    let minimumSize: Int

    /// The files written in the current transaction, which are deleted if it's rolled back
    private var created: [String] = []

    /// The files of values replaced or deleted in the current transaction, which are deleted when it's committed
    private var removed: [String] = []

    /**
     Use a directory for the files, and create it if needed.
     - Parameter directory: The directory containing the files
     - Parameter types: The value types that are stored in files, if they are large enough
     - Parameter minimumSize: The minimum size in bytes of values that are stored in files
     - Throws: An error of `FileManager`, if the directory can't be created
     */
    init(directory: URL, types: FileValueTypes, minimumSize: Int) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        self.types = types
        self.minimumSize = minimumSize
    }

    /// The url of a file
    private func url(of name: String) -> URL {
        directory.appending(path: name, directoryHint: .notDirectory)
    }

    // MARK: Files

    /**
     Write data to a new file.

     The file is deleted again if the current transaction is rolled back.
     - Parameter data: The data to write
     - Returns: The name of the new file
     - Throws: An error of `Data.write(to:options:)`, if the file can't be written
     */
    func write(_ data: Data) throws -> String {
        let name = UUID().uuidString
        try data.write(to: url(of: name), options: .withoutOverwriting)
        created.append(name)
        return name
    }

    /**
     Read the data of a file.
     - Parameter name: The name of the file
     - Returns: The content of the file
     - Throws: An error of `Data(contentsOf:)`, if the file can't be read
     */
    func read(_ name: String) throws -> Data {
        try Data(contentsOf: url(of: name))
    }

    /**
     Delete a file when the current transaction is committed.
     - Parameter name: The name of the file, which is no longer referenced by the database
     */
    func remove(_ name: String) {
        removed.append(name)
    }

    /**
     Delete files immediately, ignoring errors.

     Files that can't be deleted remain unreferenced, and can be removed with ``SQLiteDatabase/removeUnreferencedFiles()``.
     */
    private func delete<S: Sequence<String>>(_ names: S) {
        for name in names {
            try? FileManager.default.removeItem(at: url(of: name))
        }
    }

    // MARK: Transactions

    /// The current position in the pending changes, to roll back to with ``rollback(to:)``
    var mark: Mark {
        Mark(created: created.count, removed: removed.count)
    }

    /// Delete the files of all values replaced or deleted in the committed transaction
    func commit() {
        delete(removed)
        created.removeAll()
        removed.removeAll()
    }

    /// Delete the files written in the rolled back transaction, and keep the files of replaced or deleted values
    func rollback() {
        delete(created)
        created.removeAll()
        removed.removeAll()
    }

    /**
     Undo the changes after a mark, when a savepoint is rolled back.
     - Parameter mark: The mark taken when the savepoint was created
     */
    func rollback(to mark: Mark) {
        delete(created[mark.created...])
        created.removeSubrange(mark.created...)
        removed.removeSubrange(mark.removed...)
    }

    // MARK: Cleanup

    /**
     Delete all files in the directory that are not referenced, and not part of the current transaction.
     - Parameter referenced: The names of the files referenced by the database
     - Returns: The number of deleted files
     - Throws: An error of `FileManager`, if the content of the directory can't be listed
     */
    func removeFiles(except referenced: Set<String>) throws -> Int {
        // Files of the current transaction are still needed, if it is committed or rolled back
        let pending = referenced.union(created).union(removed)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        let unreferenced = names.filter { !pending.contains($0) }
        delete(unreferenced)
        return unreferenced.count
    }
}
