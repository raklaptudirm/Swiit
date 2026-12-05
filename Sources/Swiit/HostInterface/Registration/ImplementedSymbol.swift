import Foundation

/// A function or a member of a type (see `BridgedType`) that a host offers scripts: what a script sees,
/// as a `Symbol` (its name, summary, signature and attributes), and the Swift that runs when it is used.
///
/// The article "What a Swift body can rely on" (`NativeBodies`) says what a body may assume and what it
/// must do.
///
/// The symbol and the body always agree. The functions here are the only way to make one, and each
/// makes a symbol and a body that fit each other: a static method has no receiver, and a
/// settable property has a setter.
public struct ImplementedSymbol: Sendable {
    /// The symbol a script sees.
    public let symbol: Symbol
    var body: Body
    /// The enums its parameters and result use, which registering it makes known to scripts.
    var enums: [Value.EnumCase.Enumeration] = []

    /// What runs. A body is called with its arguments in declared order, defaults filled in; an
    /// instance member's also with the receiver, which scripts do not see as a parameter.
    enum Body: Sendable {
        /// A function that takes what a call bound by parameter name.
        case function(@Sendable (_ arguments: [Value]) throws -> Value)
        case method(@Sendable (_ receiver: Value, _ arguments: [Value]) throws -> Value)
        /// A method that changes its receiver, like `append`: it changes the receiver in place and
        /// gives its result.
        case mutatingMethod(
            @Sendable (_ receiver: inout Value, _ arguments: [Value]) throws -> Value
        )
        case staticMethod(@Sendable (_ arguments: [Value]) throws -> Value)
        case property(get: @Sendable (_ receiver: Value) throws -> Value)
        /// A setter gives the receiver as it is now, which is how a value type changes.
        case settableProperty(
            get: @Sendable (_ receiver: Value) throws -> Value,
            set: @Sendable (_ receiver: Value, _ newValue: Value) throws -> Value
        )
        case staticProperty(get: @Sendable () throws -> Value)
        /// What makes a value of the type; for an initializer that can fail, nothing is a failure.
        case initializer(@Sendable (_ arguments: [Value]) throws -> Value)
        /// An associated type, which names a type and runs nothing.
        case associatedType
        /// What a protocol asks of the types that conform to it. Nothing of the protocol's runs: a
        /// call reaches the member of the value it is made on.
        case requirement
        /// What a protocol's extension gives the types that conform to it, as the default for a
        /// requirement or as a member of its own. It runs no more than a requirement does: a call
        /// reaches the member of the value it is made on, which Swift's types have.
        case defaultImplementation
    }

    init(_ symbol: Symbol, body: Body) {
        var symbol = symbol
        symbol.isBuiltin = true
        self.symbol = symbol
        self.body = body
    }

    /// A summary as a symbol keeps it: none when empty.
    private static func summary(_ text: String) -> String? { text.isEmpty ? nil : text }

    var name: String { symbol.name }
    var summary: String { symbol.summary ?? "" }

    /// What a function is, for one made as a function; nil for a member.
    var function: (signature: Symbol.Signature, call: @Sendable ([Value]) throws -> Value)? {
        guard case .function(let function) = symbol, case .function(let call) = body else {
            return nil
        }
        return (function.signature, call)
    }
}

// MARK: Functions

extension ImplementedSymbol {
    /// A function whose shape may be known only at run time: it is checked like any function the
    /// script declares. `body` is called with its arguments in declared order, defaults filled in.
    public static func function(
        name: String,
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: TypeExpression = .void,
        isThrowing: Bool = false,
        generics: [Symbol.GenericParameter] = [],
        attributes: [Symbol.Attribute] = [],
        body: @escaping @Sendable ([Value]) throws -> Value
    ) -> ImplementedSymbol {
        function(
            name: name,
            summary: summary,
            attributes: attributes,
            signature: Symbol.Signature(
                parameters: parameters,
                returns: returns,
                isThrowing: isThrowing,
                generics: generics
            ),
            body: body
        )
    }

    /// A function, from its whole signature: what says that it rethrows, or throws a type, or is
    /// `async`. `body` is called with its arguments in declared order, defaults filled in.
    public static func function(
        name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        body: @escaping @Sendable ([Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .function(
                Symbol.Function(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    signature: signature
                )
            ),
            body: .function(body)
        )
    }

    /// A function that changes some of its arguments in place, as Swift's `inout` does: the
    /// parameters marked `isInout` in its signature. `body` gets all the arguments in declared
    /// order, and what it leaves in the `inout` ones is put back in the variables the call passed
    /// (`swap(&a, &b)`).
    public static func function(
        name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        updating body: @escaping @Sendable (_ arguments: inout [Value]) throws -> Value
    ) -> ImplementedSymbol {
        let changed = signature.parameters.indices.filter { signature.parameters[$0].isInout }
        return function(
            name: name,
            summary: summary,
            attributes: attributes,
            signature: signature,
            body: { arguments in
                var values = arguments
                let result = try body(&values)
                Interpreter.running?.task.inoutOutputs = changed.map { values[$0] }
                return result
            }
        )
    }

    /// A function whose result is a Swift type:
    /// `ImplementedSymbol.function(name: "size", returns: Int.self) { _ in 3 }`.
    public static func function<T: BridgedValue>(
        name: String,
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: T.Type,
        isThrowing: Bool = false,
        generics: [Symbol.GenericParameter] = [],
        attributes: [Symbol.Attribute] = [],
        body: @escaping @Sendable ([Value]) throws -> Value
    ) -> ImplementedSymbol {
        function(
            name: name,
            summary: summary,
            parameters: parameters,
            returns: TypeExpression(returns),
            isThrowing: isThrowing,
            generics: generics,
            attributes: attributes,
            body: body
        )
    }
}

// MARK: Typed functions

extension ImplementedSymbol {
    /// The parameters a Swift closure's argument types make, labeled as `labels` says (`nil` or
    /// missing for none).
    static func parameters<each Argument: BridgedValue>(
        _: repeat (each Argument).Type,
        labels: [String?]
    ) -> [Symbol.Parameter] {
        var made: [Symbol.Parameter] = []
        func add<A: BridgedValue>(_: A.Type) {
            let label = labels.indices.contains(made.count) ? labels[made.count] : nil
            made.append(
                Symbol.Parameter(label: label, name: label ?? "argument\(made.count)", type: A.self)
            )
        }
        repeat add((each Argument).self)
        return made
    }

    /// The Swift enums the types name, which a script learns by registering what takes or gives
    /// them.
    static func enums<each Argument: BridgedValue>(
        _: repeat (each Argument).Type
    ) -> [Value.EnumCase.Enumeration] {
        var found: [Value.EnumCase.Enumeration] = []
        func add<A: BridgedValue>(_: A.Type) { found += A.swiitEnums }
        repeat add((each Argument).self)
        return found
    }

    /// A Swift closure as a function scripts can call. Its parameters and result convert as
    /// `BridgedValue` says, and a script sees an ordinary function: `labels` are its argument
    /// labels (`nil` or missing for none), and a wrong argument is the usual type error.
    public static func function<each Argument: BridgedValue, Result: BridgedValue>(
        _ name: String,
        summary: String = "",
        labels: [String?] = [],
        throwing: Bool = false,
        _ body: @escaping @Sendable (repeat each Argument) throws -> Result
    ) -> ImplementedSymbol {
        var symbol = function(
            name: name,
            summary: summary,
            parameters: parameters(repeat (each Argument).self, labels: labels),
            returns: Result.typeExpression,
            isThrowing: throwing
        ) { arguments in
            var index = 0
            func next() -> Value {
                defer { index += 1 }
                return arguments[index]
            }
            return try body(repeat try (each Argument)(next())).value
        }
        symbol.enums = enums(repeat (each Argument).self) + Result.swiitEnums
        return symbol
    }

    /// As above, for a closure that returns nothing.
    public static func function<each Argument: BridgedValue>(
        _ name: String,
        summary: String = "",
        labels: [String?] = [],
        throwing: Bool = false,
        _ body: @escaping @Sendable (repeat each Argument) throws -> Void
    ) -> ImplementedSymbol {
        var symbol = function(
            name: name,
            summary: summary,
            parameters: parameters(repeat (each Argument).self, labels: labels),
            returns: .void,
            isThrowing: throwing
        ) { arguments in
            var index = 0
            func next() -> Value {
                defer { index += 1 }
                return arguments[index]
            }
            try body(repeat try (each Argument)(next()))
            return .nothing
        }
        symbol.enums = enums(repeat (each Argument).self)
        return symbol
    }
}

// MARK: Members

extension ImplementedSymbol {
    private static func signature(
        _ parameters: [Symbol.Parameter],
        _ returns: TypeExpression,
        _ isThrowing: Bool,
        _ isAsync: Bool = false,
        _ generics: [Symbol.GenericParameter] = []
    ) -> Symbol.Signature {
        Symbol.Signature(
            parameters: parameters,
            returns: returns,
            isThrowing: isThrowing,
            isAsync: isAsync,
            generics: generics
        )
    }

    /// A method of a type, which reads its receiver.
    public static func method(
        _ name: String,
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: TypeExpression = .void,
        isThrowing: Bool = false,
        isAsync: Bool = false,
        generics: [Symbol.GenericParameter] = [],
        body: @escaping @Sendable (_ receiver: Value, _ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    signature: signature(parameters, returns, isThrowing, isAsync, generics)
                )
            ),
            body: .method(body)
        )
    }

    /// A method of a type that changes its receiver, like `append`: its body changes the receiver in
    /// place and gives the result. A body that holds the receiver's contents while it changes them
    /// (a collection) should set the receiver aside first (`receiver = .nothing`) so they are
    /// not copied.
    public static func mutatingMethod(
        _ name: String,
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: TypeExpression = .void,
        isThrowing: Bool = false,
        isAsync: Bool = false,
        generics: [Symbol.GenericParameter] = [],
        body: @escaping @Sendable (_ receiver: inout Value, _ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    signature: signature(parameters, returns, isThrowing, isAsync, generics),
                    isMutating: true
                )
            ),
            body: .mutatingMethod(body)
        )
    }

    /// A function of the type itself, as a `static` one is.
    public static func staticMethod(
        _ name: String,
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: TypeExpression = .void,
        isThrowing: Bool = false,
        isAsync: Bool = false,
        generics: [Symbol.GenericParameter] = [],
        body: @escaping @Sendable (_ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    signature: signature(parameters, returns, isThrowing, isAsync, generics),
                    isStatic: true
                )
            ),
            body: .staticMethod(body)
        )
    }

    /// A method of a type, from its whole signature, which says what the parameters above cannot:
    /// `rethrows`, a typed `throws`, the documentation of each parameter.
    public static func method(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        body: @escaping @Sendable (_ receiver: Value, _ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    signature: signature
                )
            ),
            body: .method(body)
        )
    }

    /// A method that changes its receiver, from its whole signature.
    public static func mutatingMethod(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        body: @escaping @Sendable (_ receiver: inout Value, _ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    signature: signature,
                    isMutating: true
                )
            ),
            body: .mutatingMethod(body)
        )
    }

    /// A function of the type itself, from its whole signature.
    public static func staticMethod(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        body: @escaping @Sendable (_ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .method(
                Symbol.Method(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    signature: signature,
                    isStatic: true
                )
            ),
            body: .staticMethod(body)
        )
    }

    /// An initializer, from its whole signature.
    public static func initializer(
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        signature: Symbol.Signature,
        body: @escaping @Sendable (_ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .initializer(
                Symbol.Initializer(
                    summary: Self.summary(summary),
                    attributes: attributes,
                    signature: signature
                )
            ),
            body: .initializer(body)
        )
    }

    /// A property a script can read. Reading it needs `await` if it is `isAsync`, and a `try` if it
    /// `throws`.
    public static func property(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        type: TypeExpression,
        isAsync: Bool = false,
        throwing: Symbol.Throwing = .no,
        get: @escaping @Sendable (_ receiver: Value) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .property(
                Symbol.Property(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    type: type,
                    isAsync: isAsync,
                    throwing: throwing
                )
            ),
            body: .property(get: get)
        )
    }

    /// A property a script can read and assign. `set` gives the receiver as it is now, which is how
    /// a value type changes.
    public static func property(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        type: TypeExpression,
        get: @escaping @Sendable (_ receiver: Value) throws -> Value,
        set: @escaping @Sendable (_ receiver: Value, _ newValue: Value) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .property(
                Symbol.Property(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    type: type,
                    isSettable: true
                )
            ),
            body: .settableProperty(get: get, set: set)
        )
    }

    /// A property of the type itself.
    public static func staticProperty(
        _ name: String,
        summary: String = "",
        attributes: [Symbol.Attribute] = [],
        type: TypeExpression,
        get: @escaping @Sendable () throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .property(
                Symbol.Property(
                    name: name,
                    summary: Self.summary(summary),
                    attributes: attributes,
                    type: type,
                    isStatic: true
                )
            ),
            body: .staticProperty(get: get)
        )
    }

    /// The type this type gives an associated type its protocol asks for: `Element` is `String` for a
    /// sequence of text.
    public static func associatedType(
        _ name: String,
        summary: String = "",
        binding: TypeExpression
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .associatedType(
                Symbol.AssociatedType(
                    name: name,
                    summary: Self.summary(summary),
                    role: .binding(binding)
                )
            ),
            body: .associatedType
        )
    }

    /// An associated type a protocol asks for, which each type that conforms to it binds: a
    /// sequence's `Element`, with what the type bound to it must be.
    public static func associatedType(
        _ name: String,
        summary: String = "",
        constraints: [Symbol.Constraint] = []
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .associatedType(
                Symbol.AssociatedType(
                    name: name,
                    summary: Self.summary(summary),
                    role: .requirement(constraints: constraints)
                )
            ),
            body: .associatedType
        )
    }

    /// A member a protocol asks of the types that conform to it: a method, a property or an
    /// initializer, as its symbol says. A call reaches the conforming value's own member.
    public static func requirement(_ symbol: Symbol) -> ImplementedSymbol {
        switch symbol {
        case .method, .property, .initializer: ImplementedSymbol(symbol, body: .requirement)
        default: preconditionFailure("a protocol asks for methods, properties and initializers")
        }
    }

    /// A member a protocol's extension gives the types that conform to it: a default for a
    /// requirement, which such a type need not write, or a member of the extension's own.
    public static func defaultImplementation(_ symbol: Symbol) -> ImplementedSymbol {
        switch symbol {
        case .method, .property, .initializer:
            ImplementedSymbol(symbol, body: .defaultImplementation)
        default: preconditionFailure("an extension gives methods, properties and initializers")
        }
    }

    /// Whether it is a protocol's, which runs nothing: a requirement or a default implementation.
    var isProtocolMember: Bool {
        switch body {
        case .requirement, .defaultImplementation: true
        default: false
        }
    }

    /// How a script makes a value of the type. `returns` is the type it makes, which is an
    /// optional of it for an initializer that can fail: the body gives nothing for a failure.
    public static func initializer(
        summary: String = "",
        parameters: [Symbol.Parameter] = [],
        returns: TypeExpression,
        isThrowing: Bool = false,
        body: @escaping @Sendable (_ arguments: [Value]) throws -> Value
    ) -> ImplementedSymbol {
        ImplementedSymbol(
            .initializer(
                Symbol.Initializer(
                    summary: Self.summary(summary),
                    signature: signature(parameters, returns, isThrowing)
                )
            ),
            body: .initializer(body)
        )
    }
}
