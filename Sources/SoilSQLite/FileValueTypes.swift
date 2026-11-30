import Foundation
import Soil

/**
 The value types which ``SQLiteFileStorage`` stores in files, if they are large enough.

 Only types which can be large are available. The selection only applies to new values:
 Values already stored in files remain readable, even if their type is no longer selected.

 ```swift
 let storage = try SQLiteFileStorage(url: databaseURL, directory: filesURL, fileTypes: [.data, .string])
 ```
 */
public struct FileValueTypes: OptionSet, Sendable, Hashable {

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Binary data, stored unmodified
    public static let data = FileValueTypes(rawValue: 1 << 0)

    /// Strings, stored as UTF-8
    public static let string = FileValueTypes(rawValue: 1 << 1)

    /// Paths, stored with the encoding of the storage
    public static let path = FileValueTypes(rawValue: 1 << 2)

    /// Lists, stored with the encoding of the storage
    public static let list = FileValueTypes(rawValue: 1 << 3)

    /// Maps, stored with the encoding of the storage
    public static let map = FileValueTypes(rawValue: 1 << 4)

    /// All types which can be stored in files
    public static let all: FileValueTypes = [.data, .string, .path, .list, .map]

    /**
     Get the option of a stored type.
     - Parameter type: The stored type of a value
     - Returns: The option, or an empty set for types which are never stored in files
     */
    init(_ type: StoredType) {
        switch type {
        case .null, .integer, .double: self = []
        case .string: self = .string
        case .data: self = .data
        case .path: self = .path
        case .list: self = .list
        case .map: self = .map
        }
    }
}
