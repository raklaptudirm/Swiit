import Foundation
import Synchronization

/// A type a host offers scripts: its symbol and its members. Write it with ``BridgedType`` for a
/// Swift type, or by hand for a type a generator describes, and register it with
/// ``Interpreter/register(_:)-(ImplementedType)``.
public struct ImplementedType: Sendable {
    /// The type as a script sees it: its name, documentation, attributes, kind, reference and
    /// generic parameters, and the protocols its Swift type conforms to, of those Swiit knows
    /// (`Equatable`, `Hashable`, `Comparable`, `Sequence`). A host type is held by value under its
    /// Swift name, so its kind is a structure. `BridgedType` reads the conformances from the Swift
    /// type.
    public var symbol: Symbol.Nominal
    public var name: String {
        get { symbol.name }
        set {
            symbol.name = newValue
            symbol.typeRef = .native(newValue)
        }
    }
    public var genericParameters: [Symbol.GenericParameter] {
        get { symbol.genericParameters }
        set { symbol.genericParameters = newValue }
    }
    public var conformances: [TypeRef: [Symbol.GenericParameter]] {
        get { symbol.conformances }
        set { symbol.conformances = newValue }
    }
    public var members: [ImplementedSymbol]
    /// What a value of the type is: one of the core's kinds with storage of its own, or a Swift value
    /// held as it is. The kinds a program declares join these as the type record grows.
    var representation = Representation.held
    /// The members as the checker and the interpreter run them, from `members`, when the type is
    /// registered.
    var lowered: [BridgedMember] = []

    public init(name: String, members: [ImplementedSymbol] = []) {
        symbol = Symbol.Nominal(name: name, kind: .structure, typeRef: .native(name))
        self.members = members
    }

    /// A protocol of Swift's: the protocols it takes in, what it asks of the types that conform to
    /// it, as ``ImplementedSymbol/requirement(_:)`` and
    /// ``ImplementedSymbol/associatedType(_:summary:constraints:)`` write it, and what its
    /// extensions give them, as ``ImplementedSymbol/defaultImplementation(_:)`` does. `requirements` are what
    /// its where clauses ask of its associated types, by the name each constrains, as a function's
    /// where clause is written: `SubSequence.Element` equal to `Element`, `SubSequence` conforming
    /// to `BidirectionalCollection`. They are its ``genericParameters``.
    public init(
        protocol name: String,
        inheriting: [String] = [],
        requirements: [Symbol.GenericParameter] = [],
        members: [ImplementedSymbol]
    ) {
        symbol = Symbol.Nominal(
            name: name,
            kind: .protocol,
            typeRef: .native(name),
            conformances: Dictionary(uniqueKeysWithValues: inheriting.map { (.native($0), []) })
        )
        self.members = members
        genericParameters = requirements
    }
}

extension Value {
    /// The name a Swift type is registered under by default: its own, without its generic arguments.
    static func hostName(of type: Any.Type) -> String {
        String(String(describing: type).prefix { $0 != "<" })
    }

    /// A Swift value kept as it is, as a value of the registered host type `type`
    /// (`TypeRef(nativeType: "FileSize")`): what a member written for a Swift type gives back.
    /// It compares, hashes and sorts as the Swift value does, when its type can. A type Swiit has a
    /// form of its own for (a `String`, a `Character`) is made with its ``BridgedValue/value``
    /// instead: boxed, it would be apart from the values scripts make.
    public init<T>(boxing value: T, as type: TypeRef) {
        self = SwiftValue.make(value, as: type.name)
    }

    /// The Swift value this holds, which must be one of type `T`; else it throws the error a
    /// member's argument of the wrong type does. A type Swiit has a form of its own for is read
    /// with its ``BridgedValue`` initializer instead. It takes the value, so a body that is the last
    /// to hold one (`consume`) leaves nothing else holding the Swift value it unwraps.
    public consuming func unboxing<T>(_: T.Type = T.self) throws -> T {
        try SwiftValue.unbox(T.self, self)
    }
}

extension Interpreter {
    /// Makes a Swift value type one scripts of this interpreter can use: another interpreter has it
    /// only when the host registers it there, with members of its own. Registering a type again on
    /// the same interpreter adds the members it lacks. It gives the type's reference, which is `TypeRef(nativeType: name)`: the same promises hold
    /// of it, and of what they leave out.
    @discardableResult
    public func register<T>(_ builder: BridgedType<T>) -> TypeRef {
        register(builder.type)
    }

    /// Makes a Swift enum one scripts can name on its own (`Shade.dark`, `case .dark:`), as
    /// registering a function or a type that takes or gives one does. Use it for an enum that a
    /// host's declarations name (`declare(_:bodies:)`) and nothing registered has yet.
    public func register<E: BridgedValue & CaseIterable & Hashable & Sendable>(_: E.Type) {
        let enumeration = Value.EnumCase.Enumeration.of(E.self)
        inCurrentTask {
            scopes[1].bindings[enumeration.name] = Binding(
                value: .object(enumeration),
                mutable: false
            )
        }
    }

    @discardableResult
    public func register(_ type: ImplementedType) -> TypeRef {
        if type.symbol.kind == .protocol {
            inCurrentTask {
                bridgedProtocols[type.name] = type.lowering()
                scopes[0].bindings[type.name] = Binding(
                    value: .object(NativeTypeName(type.name)),
                    mutable: false
                )
            }
            return .native(type.name)
        }
        var lowered = type.lowering()
        // A sequence has what a list has, over its items: `sorted`, `map`, `max`, `joined`
        // (`Output`'s lines).
        if type.conformance(named: "Sequence") != nil, let element = type.associatedTypes["Element"]
        {
            lowered = lowered.adding(
                itemMembers(
                    of: element.byText,
                    excluding: Set(type.members.map(\.name))
                )
            )
        }
        inCurrentTask {
            Bridge.register([lowered], in: &bridged)
            // The Swift enums its members take or give, as a function's are.
            for enumeration in type.members.flatMap(\.enums) {
                scopes[1].bindings[enumeration.name] = Binding(
                    value: .object(enumeration),
                    mutable: false
                )
            }
            scopes[0].bindings[type.name] = Binding(
                value: .object(NativeTypeName(type.name)),
                mutable: false
            )
        }
        return .native(type.name)
    }
}

extension Interpreter {
    /// A list's members, which read their receiver without changing it, made members of a sequence:
    /// they take its items as the list they work on.
    func itemMembers(of element: TypeExpression, excluding own: Set<String>) -> [BridgedMember] {
        guard let array = bridged["Array"] else { return [] }
        let checker = TypeChecker(interpreter: self)
        let bindings = ["Element": element]
        return array.lowered
            .filter {
                !$0.isStatic && !$0.isMutating && ($0.kind == .method || $0.kind == .property)
                    && !own.contains($0.name)
            }
            .map { member in
                let call = member.call
                return BridgedMember(
                    kind: member.kind,
                    name: member.name,
                    isStatic: false,
                    parameters: member.parameters.map {
                        var made = $0
                        made.type = checker.substitute($0.type, bindings, unbound: .kept)
                        return made
                    },
                    returns: checker.substitute(member.returns, bindings, unbound: .kept),
                    generics: member.generics,
                    isThrowing: member.isThrowing,
                    isRethrowing: member.isRethrowing,
                    isMutating: false,
                    attributes: member.attributes,
                    summary: member.summary,
                    origin: member.origin,
                    typeName: "Array",
                    call: { receiver, arguments in
                        guard let items = Interpreter.items(of: receiver) else {
                            return try call(receiver, arguments)
                        }
                        return try call(.list(Array(IteratorSequence(items))), arguments)
                    },
                    parameterDocs: member.parameterDocs,
                    effect: member.effect,
                    typedThrows: member.typedThrows
                )
            }
    }
}

/// A `Sendable` type becomes one a script can hold and a host function can take and give by
/// saying so: `extension URL: BridgedValue {}`. It is held as it is, under its Swift name.
extension BridgedValue where Self: Sendable {
    public init(_ swiitValue: Value) throws { self = try SwiftValue.unbox(Self.self, swiitValue) }
    public var value: Value { SwiftValue.make(self, as: Self.registeredName) }
    public static var typeExpression: TypeExpression { .named(.native(registeredName)) }

    /// The name `implementation` gives the type, which a value of it is held under. It is worked
    /// out once for each type: a value is boxed on every call that gives one back, and the name
    /// takes reflection to make.
    static var registeredName: String {
        let key = ObjectIdentifier(Self.self)
        if let known = registeredNames.withLock({ $0[key] }) { return known }
        let name = implementation.name
        registeredNames.withLock { $0[key] = name }
        return name
    }
}

/// The names of the host types held as they are, by the Swift type (`BridgedValue.registeredName`).
private let registeredNames = Mutex<[ObjectIdentifier: String]>([:])

/// The Swift collections a script holds as they are, which the bridge gives members to.
extension Set: BridgedValue where Element: Hashable {
    public static var typeExpression: TypeExpression { .named(.set, [.any]) }
    public init(_ swiitValue: Value) throws { self = try SwiftValue.unbox(Self.self, swiitValue) }
    public var value: Value { SwiftValue.make(self, as: "Set") }
}

/// Any sequence a script holds, read one item at a time so a range of a billion is never a list: a
/// list's items, a set's, a range of Ints, a host type's text. A value that isn't one is an error.
/// A script's own iterators, which can throw, are read by the interpreter's `for`.
extension AnySequence: BridgedValue where Element == Value {
    public static var typeExpression: TypeExpression { .named(.sequence, [.any]) }
    public init(_ swiitValue: Value) throws {
        guard let items = Interpreter.items(of: swiitValue) else {
            throw SwiitError("expected a sequence, not \(swiitValue.bridgeTypeName)")
        }
        self.init { items }
    }
    public var value: Value { .list(Array(self)) }
}

extension ArraySlice: BridgedValue {
    public static var typeExpression: TypeExpression { .named(.arraySlice, [.any]) }
    public init(_ swiitValue: Value) throws { self = try SwiftValue.unbox(Self.self, swiitValue) }
    public var value: Value { SwiftValue.make(self, as: "ArraySlice") }
}
