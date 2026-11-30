import Foundation

/**
 The access of other connections to the database file while it's opened by a storage.
 */
public enum SQLiteLockingMode: Sendable {

    /**
     Other connections (e.g. the `sqlite3` command line tool) can read the database while it's open.

     Each transaction acquires and releases a file lock, and uses shared memory to coordinate with other connections.
     */
    case normal

    /**
     The storage locks the database file while it's open, so that no other connection can read or write it.

     This avoids the cost of the file locks and the shared memory of each transaction,
     which makes reads about 35% and small writes about 20% faster.
     Opening the same file again (e.g. with a second storage, or another tool) fails with `SQLITE_BUSY` (code 5)
     until the storage is released.
     */
    case exclusive
}
