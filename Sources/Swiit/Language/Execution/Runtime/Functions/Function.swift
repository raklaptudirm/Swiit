import Foundation

enum FunctionBody: Sendable {
    case swiit(Program)
    /// A builtin written in Swift: called with its receiver (`.nothing` for a function) and its
    /// arguments in declared order, defaults filled in, `.nothing` for one the Swift function fills in
    /// itself, and a variadic one's as a list.
    case native(
        @Sendable (Interpreter, _ receiver: Value, _ arguments: [Value]) throws -> Value
    )
}

// safe: its state is touched only holding the interpreter lock
/// A Swiit function or closure, or a builtin written in Swift. Both get the
/// same argument binding, help, overloads and streaming.
final class Function: Callable, @unchecked Sendable {
    let name: String?
    let parameters: [Parameter]
    let returnType: TypeExpression?
    let body: FunctionBody
    let captured: [Scope]
    /// Where the elements of `captured` are: two functions given the same array (a closure made from
    /// its maker's scopes, and the maker) have the same, and a call compares it, not the scopes one by
    /// one, to know the callee runs in its caller's. The array is a `let`, so it does not move.
    let capturedAddress: UnsafeRawPointer?
    let documentation: Documentation?
    /// The attributes it was declared with.
    let attributes: [Symbol.Attribute]
    /// A struct's `mutating func` (or `init`), which may change `self`.
    let isMutating: Bool
    /// `throws`: a call to it needs `try`.
    let isThrowing: Bool
    /// `rethrows`: a call throws if a closure passed to it does.
    let isRethrowing: Bool
    /// `async` if declared so.
    let effect: Effect
    /// Type parameters and their constraints, for a generic builtin.
    let generics: [Symbol.GenericParameter]
    /// Of those, the ones its body names: a call binds them (`specialized`).
    let typeParameters: Set<String>
    /// The names of its `inout` parameters, which a call hands back.
    let inoutNames: Set<String>
    /// Its result is an optional of what it gives, flattened: an optional it gives back is not made
    /// one more (`flatMap`'s).
    let flattensResult: Bool
    /// `init?`: leaving it with `return nil` makes nothing.
    let isFailable: Bool
    /// `convenience init`: made through another of the class's initializers.
    let isConvenience: Bool
    /// The class whose body it is in, which `super` in it looks above; nil once the class is gone.
    /// Held through the class's link and not weakly: a weak reference gives its object a side table,
    /// which makes every retain and release of the class slow.
    var owner: ClassType? {
        get { ownerLink?.type }
        set { ownerLink = newValue?.link }
    }
    private var ownerLink: ClassType.Link?
    /// What the VM made of the body, the first time it was wanted.
    @exclusivity(unchecked) var vmCode = VMCode.untried
    /// Declared in a block, not at the top level: its own name is the function running, bound for
    /// each call, so that it reaches itself without keeping the binding it is stored in, which would
    /// be a cycle.
    let isNested: Bool

    init(
        name: String?,
        parameters: [Parameter],
        returnType: TypeExpression?,
        body: FunctionBody,
        captured: [Scope] = [],
        documentation: Documentation? = nil,
        attributes: [Symbol.Attribute] = [],
        isMutating: Bool = false,
        isThrowing: Bool = false,
        isRethrowing: Bool = false,
        effect: Effect = .sync,
        generics: [Symbol.GenericParameter] = [],
        isFailable: Bool = false,
        isConvenience: Bool = false,
        typeParameters: Set<String> = [],
        flattensResult: Bool = false,
        isNested: Bool = false
    ) {
        self.isNested = isNested
        self.flattensResult = flattensResult
        self.typeParameters = typeParameters
        inoutNames = Set(parameters.filter(\.isInout).map(\.name))
        self.isFailable = isFailable
        self.isConvenience = isConvenience
        self.isRethrowing = isRethrowing
        self.effect = effect
        self.generics = generics
        self.isMutating = isMutating
        self.isThrowing = isThrowing
        self.name = name
        self.parameters = parameters
        self.returnType = returnType
        self.body = body
        self.captured = captured
        capturedAddress = captured.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        self.documentation = documentation
        self.attributes = attributes
    }

    /// It, with `scope` among what it captured: the types of its type parameters, for one call.
    func capturing(_ scope: Scope) -> Function {
        let copy = Function(
            name: name,
            parameters: parameters,
            returnType: returnType,
            body: body,
            captured: captured + [scope],
            documentation: documentation,
            attributes: attributes,
            isMutating: isMutating,
            isThrowing: isThrowing,
            isRethrowing: isRethrowing,
            effect: effect,
            generics: generics,
            isFailable: isFailable,
            isConvenience: isConvenience,
            typeParameters: typeParameters,
            flattensResult: flattensResult,
            isNested: isNested
        )
        copy.owner = owner
        return copy
    }

    /// Whether a new declaration would replace this one rather than overload it.
    func hasSameSignature(as other: Function) -> Bool { signatureKey == other.signatureKey }

    /// What tells it from another method of the same name, and what an override of it has too: its
    /// parameters' labels and types and its type parameters.
    private(set) lazy var signatureKey = Function.signatureKey(
        of: parameters,
        generics: generics
    )

    static func signatureKey(
        of parameters: [Parameter],
        generics: [Symbol.GenericParameter]
    ) -> String {
        parameters.map { "\($0.label ?? "_"):\($0.type)\($0.variadic ? "..." : "")" }
            .joined(separator: ",") + " \(generics)"
    }

    /// As Swift shows any function: by what it is, not its name.
    var description: String { "(Function)" }

    /// Declared by a prelude (the language's, or a host's), though its body is Swiit's.
    var isPrelude = false

    var isBuiltin: Bool {
        if isPrelude { return true }
        if case .swiit = body { return false } else { return true }
    }

    /// A body that is a single expression returns its value, as in Swift:
    /// a closure's, or a function's that says what it returns. A function
    /// without `->` returns nothing.
    private(set) lazy var implicitReturn: Expr? = {
        guard name == nil || returnType != nil, case .swiit(let body) = body,
            body.statements.count == 1,
            case .expression(let expr) = body.statements[0]
        else { return nil }
        return expr
    }()
}

/// What a call binds: each parameter's name and the value it gets, in the order they are bound
/// (the parameters', nearly always). A call binds a handful, for which comparing short names costs
/// less than hashing each into a dictionary; a native body reads them by name as from one.
struct Arguments: Sequence, ExpressibleByDictionaryLiteral {
    private var entries: [(name: String, value: Value)] = []

    init() {}

    /// Room for `capacity` arguments.
    init(capacity: Int) {
        entries.reserveCapacity(capacity)
    }

    init(dictionaryLiteral elements: (String, Value)...) {
        for (name, value) in elements { self[name] = value }
    }

    init(_ dictionary: [String: Value]) {
        for (name, value) in dictionary { self[name] = value }
    }

    private func position(of name: String) -> Int? {
        for index in entries.indices where entries[index].name == name { return index }
        return nil
    }

    subscript(name: String) -> Value? {
        get { position(of: name).map { entries[$0].value } }
        set {
            if let index = position(of: name) {
                if let newValue {
                    entries[index].value = newValue
                } else {
                    entries.remove(at: index)
                }
            } else if let newValue {
                entries.append((name, newValue))
            }
        }
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var keys: [String] { entries.map(\.name) }

    func makeIterator() -> some IteratorProtocol<(key: String, value: Value)> {
        entries.lazy.map { (key: $0.name, value: $0.value) }.makeIterator()
    }
}

extension Arguments {
    /// What a call bound by name, from the arguments in the order of `parameters`: for a native
    /// body that hands its arguments on to a Swiit function.
    init(_ parameters: [Parameter], _ values: [Value]) {
        self.init(capacity: parameters.count)
        for (parameter, value) in zip(parameters, values) { self[parameter.name] = value }
    }

    /// The arguments in the order of `parameters`, as a native body takes them: `.nothing` for one
    /// the call did not bind, which is one the Swift function fills in itself.
    func inOrder(of parameters: [Parameter]) -> [Value] {
        parameters.map { self[$0.name] ?? .nothing }
    }
}

extension Function {
    /// The function a declaration makes, in the scopes it captured.
    convenience init(declared decl: FunctionDecl, captured: [Scope], isNested: Bool) {
        self.init(
            name: decl.name,
            parameters: decl.parameters,
            returnType: decl.returnType,
            body: .swiit(decl.body),
            captured: captured,
            documentation: decl.documentation,
            attributes: decl.attributes,
            isThrowing: decl.isThrowing,
            isRethrowing: decl.isRethrowing,
            effect: decl.effect,
            generics: decl.generics,
            typeParameters: decl.runtimeTypeParameters,
            isNested: isNested
        )
    }
}
