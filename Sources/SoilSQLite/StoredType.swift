import Foundation
import Soil

/**
 The type codes stored in the `type` column of the `values` table.

 The type is needed to distinguish values sharing an SQLite storage class
 (e.g. `.data` and `.list` are both stored as `BLOB`), and to restore `NaN`, which SQLite stores as `NULL`.

 Values stored in files (by ``SQLiteFileStorage``) use the code of their type plus ``fileOffset``,
 and store the name of the file as `TEXT` (e.g. `104` for `.data` in a file).

 - Warning: The raw values are persisted in the database, so they must never change.
 */
enum StoredType: Int64 {
    case null = 0
    case integer = 1
    case double = 2
    case string = 3
    case data = 4
    case path = 5
    case list = 6
    case map = 7

    /// The offset added to the type code of values stored in files
    static let fileOffset: Int64 = 100

    /// The type code of a value of this type stored in a file
    var fileCode: Int64 {
        rawValue + Self.fileOffset
    }

    /**
     Get the stored type of a value.
     - Parameter value: The value to get the type of
     */
    init(_ value: Value) {
        switch value {
        case .null: self = .null
        case .integer: self = .integer
        case .double: self = .double
        case .string: self = .string
        case .data: self = .data
        case .path: self = .path
        case .list: self = .list
        case .map: self = .map
        }
    }

    /// The SOIL value type corresponding to the stored type
    var valueType: ValueType {
        switch self {
        case .null: .null
        case .integer: .integer
        case .double: .double
        case .string: .string
        case .data: .data
        case .path: .path
        case .list: .list
        case .map: .map
        }
    }
}

extension SQLiteStatement {

    /**
     Bind a value using the native SQLite type where possible.

     | Value | SQLite |
     | --- | --- |
     | `.null` | `NULL` |
     | `.integer` | `INTEGER` |
     | `.double` | `REAL` |
     | `.string` | `TEXT` |
     | `.data` | `BLOB` |
     | `.path`, `.list`, `.map` | `BLOB` (converted with the `encoding`) |

     - Parameter value: The value to bind
     - Parameter index: The index of the parameter, starting at 1
     - Parameter encoding: The encoding of paths, lists and maps
     */
    func bind(_ value: Value, at index: Int32, encoding: any ValueEncoding) throws {
        switch value {
        case .null: try bindNull(at: index)
        case .integer(let value): try bind(Int64(value), at: index)
        case .double(let value): try bind(value, at: index)
        case .string(let value): try bind(value, at: index)
        case .data(let value): try bind(value, at: index)
        // The type is stored in a separate column, so only the content is encoded
        case .path, .list, .map: try bind(encoding.encodeContent(of: value), at: index)
        }
    }

    /**
     Read a value stored with ``bind(_:at:encoding:)`` from the current row.
     - Parameter typeIndex: The index of the column containing the ``StoredType``
     - Parameter index: The index of the column containing the value
     - Parameter encoding: The encoding used to store paths, lists and maps
     - Throws: ``SQLiteStorageError/invalidValue(_:)``, if the type is unknown or the value can't be decoded,
       or if the value is stored in a file (see ``value(type:value:encoding:files:)``)
     */
    func value(type typeIndex: Int32, value index: Int32, encoding: any ValueEncoding) throws -> Value {
        guard let type = StoredType(rawValue: int64(at: typeIndex)) else {
            throw unknownType(int64(at: typeIndex))
        }
        switch type {
        case .null: return .null
        case .integer: return .integer(int(at: index))
        // SQLite converts NaN to NULL
        case .double: return .double(isNull(at: index) ? .nan : double(at: index))
        case .string: return .string(string(at: index))
        case .data: return .data(data(at: index))
        case .path, .list, .map:
            return try decodeContent(data(at: index), as: type, encoding: encoding)
        }
    }

    /**
     Get the error for an unknown type code.
     - Parameter code: The code in the `type` column
     */
    private func unknownType(_ code: Int64) -> SQLiteStorageError {
        guard code >= StoredType.fileOffset else {
            return .invalidValue("Unknown type \(code)")
        }
        return .invalidValue("Value stored in a file, but no file directory is configured")
    }

    /**
     Decode the content of a path, list or map.
     - Parameter data: The content encoded with `encoding`
     - Parameter type: The stored type, which must be `.path`, `.list` or `.map`
     - Parameter encoding: The encoding used to store paths, lists and maps
     - Throws: ``SQLiteStorageError/invalidValue(_:)``, if the decoded value has a different type, or errors of the encoding
     */
    private func decodeContent(_ data: Data, as type: StoredType, encoding: any ValueEncoding) throws -> Value {
        let value = try encoding.decodeContent(data, as: type.valueType)
        guard value.type == type.valueType else {
            throw SQLiteStorageError.invalidValue("Decoded \(value.type) for a stored \(type.valueType)")
        }
        return value
    }

    /**
     Read a value stored with ``bind(_:at:encoding:)`` or in a file from the current row.

     Values in files are handled separately, so that ``value(type:value:encoding:)``
     stays small enough to be inlined into the loops of storages without files.
     - Parameter typeIndex: The index of the column containing the ``StoredType``
     - Parameter index: The index of the column containing the value, or the name of the file
     - Parameter encoding: The encoding used to store paths, lists and maps
     - Parameter files: The files of large values
     - Throws: ``SQLiteStorageError/invalidValue(_:)``, if the type is unknown or the value can't be decoded,
       or an error of `Data(contentsOf:)`, if the file of a value can't be read
     */
    func value(type typeIndex: Int32, value index: Int32, encoding: any ValueEncoding, files: ExternalFiles) throws -> Value {
        let code = int64(at: typeIndex)
        guard code >= StoredType.fileOffset else {
            return try value(type: typeIndex, value: index, encoding: encoding)
        }
        // Files are read independent of the selected types, which only apply to new values
        guard let type = StoredType(rawValue: code - StoredType.fileOffset) else {
            throw SQLiteStorageError.invalidValue("Unknown type \(code)")
        }
        let content = try files.read(string(at: index))
        switch type {
        case .data: return .data(content)
        case .string: return .string(String(decoding: content, as: UTF8.self))
        case .path, .list, .map: return try decodeContent(content, as: type, encoding: encoding)
        case .null, .integer, .double:
            throw SQLiteStorageError.invalidValue("Type \(type.valueType) can't be stored in a file")
        }
    }
}
