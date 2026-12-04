import Foundation

extension ImplementedType {
    /// What a value of a type is, which decides how the interpreter stores it. It is the source of
    /// truth: `Value.Storage` is how a value of such a type is encoded, and this file says how, in both
    /// directions. A type's representation says which storage its values have, and a value's storage
    /// says which representation its type has.
    enum Representation: CaseIterable, Sendable, Equatable {
        /// The kinds the interpreter stores itself, for speed. Each is otherwise an ordinary Swift
        /// type: it has a name, bridged members, conformances and extensions like any other.
        case bool, int, double, string, list, dictionary
        /// A Swift value kept as it is under its Swift name.
        case held
        /// Stored properties in declaration order, held by value: a struct a program declares.
        case record
        /// One of an enum's cases, with the values of its payload: an enum a program declares or a
        /// host offers.
        case enumeration
        /// An instance of a class a program declares, shared by every variable that holds it.
        case reference
        /// What a protocol asks of the types that conform: nothing is stored, as no value is of a
        /// protocol.
        case requirements

        /// Swift's name for the type, for the kinds the interpreter stores itself: `Array` for a list.
        var name: String? {
            switch self {
            case .bool: "Bool"
            case .int: "Int"
            case .double: "Double"
            case .string: "String"
            case .list: "Array"
            case .dictionary: "Dictionary"
            case .held, .record, .enumeration, .reference, .requirements: nil
            }
        }

        /// The representation of the type Swift calls `name`, if the interpreter stores its values.
        init?(named name: String) {
            guard let found = Self.allCases.first(where: { $0.name == name }) else { return nil }
            self = found
        }

        /// The type, generic over what it holds as Swift declares it, for the kinds the interpreter
        /// stores itself.
        var type: TypeExpression? {
            switch self {
            case .bool: .bool
            case .int: .int
            case .double: .double
            case .string: .string
            case .list: .list(.parameter("Element"))
            case .dictionary: .dictionary(.parameter("Key"), .parameter("Value"))
            case .held, .record, .enumeration, .reference, .requirements: nil
            }
        }

        /// The representation of a type, if the interpreter stores its values.
        init?(_ type: TypeExpression) {
            switch type {
            case .bool: self = .bool
            case .int: self = .int
            case .double: self = .double
            case .string: self = .string
            case _ where type.arrayElement != nil: self = .list
            case _ where type.dictionaryTypes != nil: self = .dictionary
            default: return nil
            }
        }

        /// The representation of the type a value with this storage is of, if the storage is one of
        /// the encodings of a representation known so far. A tuple, a function and nothing have none
        /// yet.
        init?(encoding storage: Value.Storage) {
            switch storage {
            case .bool: self = .bool
            case .int: self = .int
            case .double: self = .double
            case .string: self = .string
            case .list: self = .list
            case .dictionary: self = .dictionary
            case .object(let object) where object is SwiftValue: self = .held
            case .structure: self = .record
            case .enumValue: self = .enumeration
            case .object(let object) where object is ClassInstance: self = .reference
            default: return nil
            }
        }

        /// Whether a value stored as `storage` is one a type with this representation can have.
        func encodes(_ storage: Value.Storage) -> Bool {
            Representation(encoding: storage) == self
        }
    }
}

extension Value {
    /// The representation of the type this is a value of, if its storage is one the interpreter
    /// knows the type of.
    var representation: ImplementedType.Representation? {
        ImplementedType.Representation(encoding: storage)
    }
}
