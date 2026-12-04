import Foundation

// A host's record types, declared from their Swift types: what `Value(encoding:)` makes of a value
// is a record named for its type, and the type's `init(from:)` says what fields it has.

extension Interpreter {
    /// Declares the Swift type `T` to scripts as the struct its values are when the host gives them
    /// (`Value(encoding:)`), so the checker knows each field and its type: `row.age` is an Int.
    /// The fields are those `T`'s `init(from:)` reads, with the types their values have in Swiit;
    /// a field of another such type declares that type too. Registering a type again is no change.
    ///
    /// The fields are read without a value of `T`: `init(from:)` is given a decoder that has every
    /// key, an empty list for each list, nil for each optional, zero, `false` or `"a"` for each
    /// number, Bool or string, and the first case of a `CaseIterable` enum. A type whose
    /// `init(from:)` rejects those, or that has a dictionary field, can't be declared this way, and
    /// this throws.
    @discardableResult
    public func register<T: Decodable>(record type: T.Type) throws -> TypeRef {
        try inCurrentTask {
            var declaring = RecordDeclaring(interpreter: self)
            guard case .named(let named) = try declaring.type(of: type) else {
                throw RecordDeclaring.Failure("\(type) isn't a record: its values aren't structs")
            }
            return named.reference
        }
    }
}

/// Declares the record types one registration reaches.
private struct RecordDeclaring {
    let interpreter: Interpreter
    /// The types being declared, by their Swift type: a field of one of these is of it, which is
    /// how a type that holds a list of itself is declared.
    var declaring: [ObjectIdentifier: TypeExpression] = [:]

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// What a value of the Swift type `type` is in Swiit, declaring it if it is a record.
    mutating func type(of type: Any.Type) throws -> TypeExpression {
        if let declared = declaring[ObjectIdentifier(type)] { return declared }
        if let optional = type as? any OptionalShape.Type {
            return .optional(try self.type(of: optional.wrappedType))
        }
        if let array = type as? any ArrayShape.Type {
            return .list(try self.type(of: array.elementType))
        }
        if type is any DictionaryShape.Type {
            throw Failure("Swiit can't declare a dictionary field yet: \(type)")
        }
        guard let decodable = type as? any Decodable.Type else {
            throw Failure("\(type) isn't Decodable, so its fields can't be read")
        }
        let log = FieldLog()
        let made = try standIn(for: decodable, log: log)
        guard let encodable = made as? any Encodable else {
            throw Failure("\(type) isn't Encodable, so it isn't a value the host gives")
        }
        let value = try Value(encoding: encodable)
        guard let record = value.record, let reference = record.typeRef else {
            return TypeChecker(interpreter: interpreter).type(of: value)
        }
        let declared = TypeExpression.named(reference)
        declaring[ObjectIdentifier(type)] = declared
        if interpreter.structType(named: reference.name) == nil {
            // What `init(from:)` reads, then what the value has that it doesn't (a field that
            // `encode(to:)` writes of its own accord).
            var properties: [PropertyDecl] = []
            for (key, fieldType) in log.fields {
                properties.append(
                    PropertyDecl(name: key, mutable: true, type: try self.type(of: fieldType))
                )
            }
            for field in record where !log.fields.contains(where: { $0.key == field.key }) {
                let fieldType = TypeChecker(interpreter: interpreter).type(of: field.value)
                properties.append(PropertyDecl(name: field.key, mutable: true, type: fieldType))
            }
            try interpreter.declare(record: reference, properties: properties)
        }
        return declared
    }
}

extension Interpreter {
    /// A record type a host declares: a struct of its fields, under the reference its values carry,
    /// bound among the host's globals.
    fileprivate func declare(record reference: TypeRef, properties: [PropertyDecl]) throws {
        reservedRefs[reference.name] = reference
        try declare(
            StructDecl(name: reference.name, properties: properties, methods: [], initializers: [])
        )
        // Declared in the innermost scope, as a program's struct is; a host's is global.
        let innermost = scopes.count - 1
        if innermost > 1, let binding = scopes[innermost].bindings[reference.name] {
            scopes[innermost].bindings[reference.name] = nil
            scopes[1].bindings[reference.name] = binding
        }
    }
}

// MARK: Reading what a type's `init(from:)` asks for

/// The fields a type's `init(from:)` reads, in the order it reads them, with their types.
private final class FieldLog {
    var fields: [(key: String, type: Any.Type)] = []

    func record(_ key: String, _ type: Any.Type) {
        if !fields.contains(where: { $0.key == key }) { fields.append((key, type)) }
    }
}

/// A value of `type`, made by its `init(from:)` from what a decoder that has everything gives, or
/// its first case.
private func standIn(for type: any Decodable.Type, log: FieldLog?) throws -> Any {
    if let cases = type as? any CaseIterable.Type, let first = firstCase(of: cases) {
        return first
    }
    return try type.init(from: StandInDecoder(log: log))
}

private func firstCase<C: CaseIterable>(of type: C.Type) -> Any? { type.allCases.first }

/// A plain value of a leaf type: zero, false, a one-letter string. Nil for any other type.
private func plainValue(of type: Any.Type) -> Any? {
    switch type {
    case is Bool.Type: return false
    case is String.Type: return "a"
    case let integer as any BinaryInteger.Type: return zero(integer)
    case let float as any BinaryFloatingPoint.Type: return zero(float)
    default: return nil
    }
}

private func zero<N: Numeric>(_: N.Type) -> N { 0 }

private func standIn<T: Decodable>(_ type: T.Type) throws -> T {
    if let plain = plainValue(of: type) as? T { return plain }
    guard let made = try standIn(for: type, log: nil) as? T else {
        throw RecordDeclaring.Failure("can't make a \(type) to read its fields")
    }
    return made
}

/// The decoder: every key is there and holds a value, every list is empty.
private struct StandInDecoder: Decoder {
    /// Where the fields of the outermost keyed container are written down.
    let log: FieldLog?
    var codingPath: [any CodingKey] = []
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(Keyed<Key>(log: log, codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedDecodingContainer { Unkeyed(codingPath: codingPath) }

    func singleValueContainer() -> any SingleValueDecodingContainer {
        Single(codingPath: codingPath)
    }

    struct Keyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let log: FieldLog?
        let codingPath: [any CodingKey]
        var allKeys: [Key] { [] }

        func contains(_: Key) -> Bool { true }
        func decodeNil(forKey _: Key) -> Bool { false }

        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            log?.record(key.stringValue, type)
            return try standIn(type)
        }

        func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
            log?.record(key.stringValue, T?.self)
            return nil
        }

        func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try leaf(type, key) }
        func decode(_ type: String.Type, forKey key: Key) throws -> String { try leaf(type, key) }
        func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try leaf(type, key) }
        func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try leaf(type, key) }
        func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try leaf(type, key) }
        func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try leaf(type, key) }
        func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try leaf(type, key) }
        func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try leaf(type, key) }
        func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try leaf(type, key) }
        func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try leaf(type, key) }
        func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try leaf(type, key) }
        func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try leaf(type, key) }
        func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try leaf(type, key) }
        func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try leaf(type, key) }

        func decodeIfPresent(_: Bool.Type, forKey key: Key) -> Bool? { none(key) }
        func decodeIfPresent(_: String.Type, forKey key: Key) -> String? { none(key) }
        func decodeIfPresent(_: Double.Type, forKey key: Key) -> Double? { none(key) }
        func decodeIfPresent(_: Float.Type, forKey key: Key) -> Float? { none(key) }
        func decodeIfPresent(_: Int.Type, forKey key: Key) -> Int? { none(key) }
        func decodeIfPresent(_: Int8.Type, forKey key: Key) -> Int8? { none(key) }
        func decodeIfPresent(_: Int16.Type, forKey key: Key) -> Int16? { none(key) }
        func decodeIfPresent(_: Int32.Type, forKey key: Key) -> Int32? { none(key) }
        func decodeIfPresent(_: Int64.Type, forKey key: Key) -> Int64? { none(key) }
        func decodeIfPresent(_: UInt.Type, forKey key: Key) -> UInt? { none(key) }
        func decodeIfPresent(_: UInt8.Type, forKey key: Key) -> UInt8? { none(key) }
        func decodeIfPresent(_: UInt16.Type, forKey key: Key) -> UInt16? { none(key) }
        func decodeIfPresent(_: UInt32.Type, forKey key: Key) -> UInt32? { none(key) }
        func decodeIfPresent(_: UInt64.Type, forKey key: Key) -> UInt64? { none(key) }

        private func leaf<T: Decodable>(_ type: T.Type, _ key: Key) throws -> T {
            try decode(type, forKey: key)
        }

        private func none<T: Decodable>(_ key: Key) -> T? {
            decodeIfPresent(T.self, forKey: key)
        }

        func nestedContainer<NestedKey: CodingKey>(
            keyedBy _: NestedKey.Type,
            forKey key: Key
        ) -> KeyedDecodingContainer<NestedKey> {
            KeyedDecodingContainer(Keyed<NestedKey>(log: nil, codingPath: codingPath + [key]))
        }

        func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedDecodingContainer {
            Unkeyed(codingPath: codingPath + [key])
        }

        func superDecoder() -> any Decoder { StandInDecoder(log: nil, codingPath: codingPath) }

        func superDecoder(forKey key: Key) -> any Decoder {
            StandInDecoder(log: nil, codingPath: codingPath + [key])
        }
    }

    /// A list with nothing in it.
    struct Unkeyed: UnkeyedDecodingContainer {
        let codingPath: [any CodingKey]
        var count: Int? { 0 }
        var isAtEnd: Bool { true }
        var currentIndex: Int { 0 }

        private func end<T>() throws -> T {
            throw DecodingError.valueNotFound(
                T.self,
                .init(codingPath: codingPath, debugDescription: "a stand-in list is empty")
            )
        }

        mutating func decodeNil() throws -> Bool { try end() }
        mutating func decode<T: Decodable>(_: T.Type) throws -> T { try end() }

        mutating func nestedContainer<NestedKey: CodingKey>(
            keyedBy _: NestedKey.Type
        ) throws -> KeyedDecodingContainer<NestedKey> { try end() }

        mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer { try end() }
        mutating func superDecoder() throws -> any Decoder { try end() }
    }

    /// One value, which is there.
    struct Single: SingleValueDecodingContainer {
        let codingPath: [any CodingKey]

        func decodeNil() -> Bool { false }
        func decode<T: Decodable>(_ type: T.Type) throws -> T { try standIn(type) }
        func decode(_ type: Bool.Type) throws -> Bool { try standIn(type) }
        func decode(_ type: String.Type) throws -> String { try standIn(type) }
        func decode(_ type: Double.Type) throws -> Double { try standIn(type) }
        func decode(_ type: Float.Type) throws -> Float { try standIn(type) }
        func decode(_ type: Int.Type) throws -> Int { try standIn(type) }
        func decode(_ type: Int8.Type) throws -> Int8 { try standIn(type) }
        func decode(_ type: Int16.Type) throws -> Int16 { try standIn(type) }
        func decode(_ type: Int32.Type) throws -> Int32 { try standIn(type) }
        func decode(_ type: Int64.Type) throws -> Int64 { try standIn(type) }
        func decode(_ type: UInt.Type) throws -> UInt { try standIn(type) }
        func decode(_ type: UInt8.Type) throws -> UInt8 { try standIn(type) }
        func decode(_ type: UInt16.Type) throws -> UInt16 { try standIn(type) }
        func decode(_ type: UInt32.Type) throws -> UInt32 { try standIn(type) }
        func decode(_ type: UInt64.Type) throws -> UInt64 { try standIn(type) }
    }
}

// MARK: The shapes of Swift's generic containers

/// An optional, read for the type it wraps.
private protocol OptionalShape { static var wrappedType: Any.Type { get } }
extension Optional: OptionalShape { fileprivate static var wrappedType: Any.Type { Wrapped.self } }

/// A list, read for its elements' type.
private protocol ArrayShape { static var elementType: Any.Type { get } }
extension Array: ArrayShape { fileprivate static var elementType: Any.Type { Element.self } }

/// A dictionary, which a field can't be declared as yet.
private protocol DictionaryShape {}
extension Dictionary: DictionaryShape {}
