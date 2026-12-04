import Foundation

// A value from any Encodable Swift value.

extension Value {
    /// Any `Encodable` as a value: a struct, a list, a string. A struct is of a host type named for
    /// its Swift type, or of `type` if one is given, with every field, a nil optional too. Scripts
    /// can read its fields once the host declares the type (`Interpreter.register(record:)`).
    public init(encoding value: some Encodable, as type: TypeRef? = nil) throws {
        self = try ValueEncoder().encode(value)
        if let type, var record = record {
            record.typeRef = type
            self = Value(record: record)
        }
    }
}
