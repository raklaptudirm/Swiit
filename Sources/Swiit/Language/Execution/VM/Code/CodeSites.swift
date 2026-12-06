import Foundation

// What the instructions of a function's code name by an index and keep between runs: its call sites,
// the members, globals and patterns it reaches, the places it changes, and its closures, handlers and
// pieces left to the tree evaluator.

/// Where a site found the name it names, for one function, which says while what it found holds
/// (`Docs/binding.md`). A global find would hold for every function, but the function stays in the
/// key: the loop checks a flat key faster than a switch over where the name was found.
struct FoundIn {
    let scopes: Scopes
    /// The count of `scopes` when it was found.
    let version: Int
    let function: ObjectIdentifier

    /// The scopes a name is found in, each with the count of the changes to their names.
    enum Scopes {
        /// The globals or the builtins, or none: what was found holds while their names don't
        /// change (`globalsVersion`). A body always runs in the layer of the globals it was made in.
        case globals
        /// A local scope bound by name: what was found holds while no local scope's names change
        /// (`localsVersion`).
        case local

        /// The count of the changes to their names, now.
        @inline(__always)
        var version: Int {
            switch self {
            case .globals: globalsVersion
            case .local: localsVersion
            }
        }
    }

    /// Found in `scopes` now, by `function`.
    init(_ scopes: Scopes, by function: ObjectIdentifier) {
        (self.scopes, version, self.function) = (scopes, scopes.version, function)
    }

    /// Whether it holds for `function`, with the names as they are.
    @inline(__always)
    func holds(for function: ObjectIdentifier) -> Bool {
        version == scopes.version && self.function == function
    }
}

/// A call as written: what it calls, and the labels of its arguments.
final class CallSite {
    /// The global name it calls, when it calls one: only such a call can be made by the VM itself.
    let name: String?
    /// The callee as the checker left it (`f`, or `f` with the overload chosen), which a call the VM
    /// does not make itself is evaluated with.
    let callee: Expr
    let labels: [String?]
    /// Which of the overloads of the name the checker chose, when it did.
    let overload: Int?
    /// What the name was found to be, and while it holds (`Interpreter.resolution(of:from:)`).
    @exclusivity(unchecked) private(set) var resolution: Resolution?
    /// A `resolution` found in the globals that is a function taking the arguments as written, for
    /// the caller that last made the call, in what the loop reads without counting a reference: set
    /// as that caller makes it (`noteCall`), while `resolution` keeps the function and code alive.
    @exclusivity(unchecked) private(set) var loopCall: LoopCall?

    init(name: String?, callee: Expr, labels: [String?], overload: Int? = nil) {
        self.name = name
        self.callee = callee
        self.labels = labels
        self.overload = overload
    }

    /// Keeps what the name was found to be. The loop's copy is made as a caller makes the call.
    func resolve(_ resolution: Resolution) {
        self.resolution = resolution
        loopCall = nil
    }

    /// Makes the loop's copy of the call for `caller`, which shares the callee's scopes or not, when
    /// what the name was found to be is a function found in the globals that takes the arguments as
    /// written.
    func noteCall(by caller: ObjectIdentifier, sharesScopes: Bool) {
        guard let resolution, case .globals = resolution.found.scopes,
            case .function(let called) = resolution.target, case .asWritten = called.arguments
        else { return }
        loopCall = LoopCall(
            version: resolution.found.version,
            caller: caller,
            callee: .passUnretained(called.function),
            code: .passUnretained(called.code),
            sharesScopes: sharesScopes
        )
    }

    struct Resolution {
        let found: FoundIn
        let target: Target
    }

    /// What a name a call names is, as the loop calls it.
    enum Target {
        /// A function the name is declared as: compiled, and run in the loop.
        case function(CalledFunction)
        /// A variable that holds a function, which is looked up on every call: assigning another
        /// changes no scope.
        case variable
        case structure(ConstructedStruct)
        case instance(ConstructedClass)
        /// A function written in Swift, called by a plan (`callNativeFunction`).
        case native(NativeFunctionPlan)
        /// Nothing the loop calls itself: the tree evaluator's call.
        case elsewhere

        /// The function the loop enters for it, which a frame runs without counting it.
        var function: Function? {
            if case .function(let called) = self { called.function } else { nil }
        }
    }

    /// `Target.function`, in plain words, for one caller: the loop takes it for that caller while
    /// `globalsVersion` is `version`.
    struct LoopCall {
        let version: Int
        let caller: ObjectIdentifier
        let callee: Unmanaged<Function>
        let code: Unmanaged<Code>
        let sharesScopes: Bool
    }

    /// How a call's arguments go to the parameters of the function it calls.
    enum Arguments {
        /// In order, one each.
        case asWritten
        /// For each parameter, the argument it takes, or -1 where its default is used.
        case placed([Int])
    }

    /// A function a name is declared as, which the loop enters.
    final class CalledFunction {
        let function: Function
        let code: Code
        let arguments: Arguments

        init(_ function: Function, _ code: Code, arguments: Arguments) {
            self.function = function
            self.code = code
            self.arguments = arguments
        }
    }

    /// A struct type a call makes a value of.
    final class ConstructedStruct {
        let type: StructType
        let making: Making

        /// How the loop makes it.
        enum Making {
            /// By the memberwise initializer, which takes the call's labels.
            case memberwise(MemberwisePlan)
            /// By its one initializer, or the one the checker chose, entered as a frame.
            case initializer(Function, Code, sharesScopes: Bool)
        }

        init(_ type: StructType, _ making: Making) {
            self.type = type
            self.making = making
        }
    }

    /// A class a call makes an instance of.
    final class ConstructedClass {
        let type: ClassType
        let initializer: Initializer

        enum Initializer {
            /// It has none, and the call gives no arguments.
            case none
            /// Its one initializer, designated, not failable, taking the arguments as written.
            case one(Function, Code, sharesScopes: Bool)
        }

        init(_ type: ClassType, _ initializer: Initializer) {
            self.type = type
            self.initializer = initializer
        }
    }
}

/// The members of Swift's `Array` and `String` that the loop makes itself.
enum FastMember: UInt8 {
    /// `xs.append(x)`, of a list whose elements are of the kind `x` is.
    case append
    /// `xs.count`
    case listCount
    /// `xs[i]` of an index within the list.
    case element
    /// `s.count`
    case stringCount
    /// `d[k]` of a dictionary: the value, or nil.
    case dictionaryElement
    /// `d.count`
    case dictionaryCount
    /// `xs.isEmpty`, `d.isEmpty`, `s.isEmpty`
    case isEmpty

    /// Whether the tree evaluator's call of the member takes a step: a property does, a subscript does not.
    var takesStep: Bool { self != .element && self != .dictionaryElement }

    /// What a member that only reads gives for `receiver` and `argument`, or nil where the kinds do not
    /// fit: then the tree evaluator reads it.
    static func read(_ kind: FastMember, _ receiver: Value, _ argument: Value) -> Value? {
        switch (kind, receiver.storage) {
        case (.listCount, .list(let items)): return .int(items.count)
        case (.element, .list(let items)):
            guard case .int(let index) = argument.storage, index >= 0, index < items.count else {
                return nil
            }
            return items[index]
        case (.stringCount, .string(let text)): return .int(text.count)
        case (.dictionaryElement, .dictionary(let dictionary)):
            return dictionary[argument] ?? .nothing
        case (.dictionaryCount, .dictionary(let dictionary)): return .int(dictionary.count)
        case (.isEmpty, .list(let items)): return .bool(items.isEmpty)
        case (.isEmpty, .dictionary(let dictionary)): return .bool(dictionary.isEmpty)
        case (.isEmpty, .string(let text)): return .bool(text.isEmpty)
        default: return nil
        }
    }
}

/// The pieces of an interpolated string: text, and which of the values made for it goes where.
final class StringSite {
    enum Piece {
        case text(String)
        case value(Int)
    }

    let pieces: [Piece]

    init(pieces: [Piece]) { self.pieces = pieces }
}

/// A member of a Swift type a body calls: which, and the labels of the arguments.
final class BridgedSite {
    let type: String
    let member: Int
    let labels: [String?]
    /// What the site calls, found when it first runs.
    @exclusivity(unchecked) var lookup = Lookup.untried

    enum Lookup {
        case untried
        /// The type has no such member here: the tree evaluator's call says what is wrong.
        case missing
        /// A member called without binding a call's arguments: it takes each parameter an argument
        /// of the labels the site gives, none variadic or left to a default.
        case planned(BridgedPlan)
        /// A member called as the tree evaluator calls it, binding the arguments.
        case bound(Bound)
    }

    /// A member the loop calls by binding its arguments, and the function made of it: a class, so
    /// that reading it counts one reference and copies no member.
    final class Bound {
        let member: BridgedMember
        let function: Function

        init(_ member: BridgedMember, _ function: Function) {
            (self.member, self.function) = (member, function)
        }
    }

    init(type: String, member: Int, labels: [String?]) {
        self.type = type
        self.member = member
        self.labels = labels
    }
}

/// What a receiver a site found its member for is an instance of, in plain words, which a copy of
/// counts no reference: a struct type by its declaration's token, or a class; or any receiver, for a
/// member the checker chose.
enum ReceiverType: Equatable {
    case structure(UInt64)
    case instance(ObjectIdentifier)
    case any

    /// A struct type's, which only a declared type has: a native type's reference has no token.
    init?(_ typeRef: TypeRef) {
        guard case .declared(let token) = typeRef.kind else { return nil }
        self = .structure(token)
    }
}

/// A method a body calls on a local, and the one it was found to call.
final class MethodSite {
    let name: String
    let labels: [String?]
    /// The receiver is a variable that may be changed, so a method that changes it may be called.
    let mayMutate: Bool
    let lookup: Lookup
    /// The receiver is `self` of the running method, whose cell a struct that is changed goes back to.
    let receiverIsSelf: Bool
    /// The receiver is a global, whose cell a struct that is changed goes back to.
    let global: GlobalSite?
    /// The method found for receivers of one type while the global names had one version: looked for
    /// again when either changes (`Interpreter.methodTarget`).
    @exclusivity(unchecked) var found: Found?
    /// A found method the loop calls without leaving it (`callMethod`), in what it reads without
    /// counting a reference: one that undoes nothing as it returns, set by a call that was one.
    /// `found` keeps its function and code alive.
    @exclusivity(unchecked) var fast: FastMethod?

    /// Where the method is looked for.
    enum Lookup {
        /// The method of the name the receiver's type has: the one at `overload` among them where
        /// the checker had a choice (`narrowed(_:_:)`), else the only one.
        case member(overload: Int?)
        /// `super.name(…)`: the one method of the name the class above the running method's has.
        case superclass
        /// A property read: the receiver's stored field, or the getter its type declares for the
        /// name.
        case getter
        /// A struct's stored property the checker found at `position` among the type's stored
        /// properties, which is where a value of it holds the field (`Expr.stored`).
        case stored(position: Int)
        /// The method the checker chose: the one at `overload` among those of the name an extension
        /// of `owner` (a type or a protocol) adds, whatever the receiver.
        case extensionMethod(owner: String, overload: Int)
        /// The class's method the checker chose by its signature: the one of that signature the
        /// receiver's class has, its own or an override.
        case signature(String)

        /// The overload the checker chose among the methods of the receiver's type, if it had a
        /// choice.
        var overload: Int? {
            if case .member(let overload) = self { overload } else { nil }
        }

        /// It reads a property, stored or computed.
        var readsProperty: Bool {
            switch self {
            case .getter, .stored: true
            case .member, .superclass, .extensionMethod, .signature: false
            }
        }
    }

    struct Found {
        /// `globalsVersion` when it was found.
        let version: Int
        let receiver: ReceiverType
        /// Nil where the type has no method of the name the loop calls.
        let method: Method?
    }

    /// The one method of the name a type has, or the getter a property read runs, which the loop
    /// enters.
    final class Method {
        let function: Function
        let code: Code
        let arguments: CallSite.Arguments

        init(_ function: Function, _ code: Code, arguments: CallSite.Arguments) {
            self.function = function
            self.code = code
            self.arguments = arguments
        }
    }

    /// `found`, in plain words, for the loop: for the one caller it was found to share the scopes of.
    struct FastMethod {
        /// `globalsVersion` when it was found.
        let version: Int
        let caller: ObjectIdentifier
        let receiver: ReceiverType
        let function: Unmanaged<Function>
        let code: Unmanaged<Code>
        /// It changes its struct receiver, a local, which is moved into the cell of `self` while it
        /// runs and put back as it returns.
        let changesReceiver: Bool

        /// Whether the register holds a receiver of the type the method was found for.
        @inline(__always)
        func receiverFits(at register: UnsafeMutablePointer<Value>) -> Bool {
            VMStack.receiverFits(at: register, receiver)
        }
    }

    /// Whether the global the receiver was loaded from, if it was, is still found in the cell the call
    /// puts a changed struct back in.
    @inline(__always)
    func globalFits(_ fast: FastMethod) -> Bool {
        guard let global else { return true }
        guard let found = global.found, found.found.holds(for: fast.caller) else { return false }
        if !fast.changesReceiver { return true }
        if case .cell(_, isMutable: true) = found.variable { return true }
        return false
    }

    init(
        name: String,
        labels: [String?],
        mayMutate: Bool,
        lookup: Lookup = .member(overload: nil),
        receiverIsSelf: Bool = false,
        global: GlobalSite? = nil
    ) {
        self.name = name
        self.labels = labels
        self.mayMutate = mayMutate
        self.lookup = lookup
        self.receiverIsSelf = receiverIsSelf
        self.global = global
    }
}

/// A field of a struct a body sets through a local, and whether its type was found to let it be set
/// directly (no setter, no observer, a `var`) when the names had this version.
final class MemberSite {
    let name: String
    /// A struct it is set in may be changed: the local is a variable, or the method changes its receiver.
    let mutatesStruct: Bool
    /// It is set in an initializer: a field is made, and a `let` one may be, and no observer runs.
    let initializing: Bool
    /// What the checker found the field to be.
    let declared: Declared
    /// How the field is set in values of one type, found while the names had one version.
    @exclusivity(unchecked) var found: Found?

    /// What the checker found a field to be.
    enum Declared {
        /// A struct's stored property that is set where it is, at `position` among the type's stored
        /// properties, which is where a value of it holds the field (`Assignment.Step.stored`).
        case stored(position: Int)
        /// Whatever the type of the value says, found as it is set (`found`).
        case byValue
    }

    struct Found {
        let version: Int
        let receiver: ReceiverType
        let field: Field
    }

    /// How the field of a type is set.
    enum Field {
        /// Where it is, to a value of the kind it holds: it has no setter or observer, and is a `var`
        /// (or, in an initializer, any stored property but a weak or lazy one).
        case direct
        /// By the general assignment.
        case general
    }

    init(
        name: String,
        mutatesStruct: Bool,
        initializing: Bool = false,
        declared: Declared = .byValue
    ) {
        self.name = name
        self.mutatesStruct = mutatesStruct
        self.initializing = initializing
        self.declared = declared
    }
}

/// A global variable a body names, and the cell it was found to be in last time.
final class GlobalSite {
    let name: String
    /// What the name was found to be, and while it holds (`Interpreter.variable(of:_:_:)`).
    @exclusivity(unchecked) var found: Found?

    struct Found {
        let found: FoundIn
        let variable: Variable
    }

    enum Variable {
        /// A stored variable, read and set through its cell.
        case cell(Binding.Cell, isMutable: Bool)
        /// One the loop does not reach, read and set by name: worked out when it is read, or named
        /// in a body with a scope of its own.
        case byName
    }

    init(name: String) { self.name = name }

    /// The cell it found, when the variable is a stored one: for a caller that checked `found` holds.
    var cell: Binding.Cell? {
        if case .cell(let cell, _)? = found?.variable { cell } else { nil }
    }
}

/// A pattern and where each name it binds goes.
final class PatternSite {
    let pattern: Pattern
    let slots: [(name: String, register: Register)]

    init(pattern: Pattern, slots: [(name: String, register: Register)]) {
        self.pattern = pattern
        self.slots = slots
    }
}

/// The names a tuple pattern of names and wildcards binds: how many elements the tuple has, and the
/// register of each name with the position of the element it takes.
final class DestructureSite {
    let arity: Int
    let targets: [(position: Int, register: Register)]

    init(arity: Int, targets: [(position: Int, register: Register)]) {
        self.arity = arity
        self.targets = targets
    }
}

/// A place `assignPath` changes: the steps of its path, and what is done there.
final class PathSite {
    let steps: [Assignment.Step]
    let op: BinaryOperator?
    /// Every step is an index, so that the place is an element of lists in lists.
    let isIndexOnly: Bool

    init(steps: [Assignment.Step], op: BinaryOperator?) {
        self.steps = steps
        self.op = op
        isIndexOnly = steps.allSatisfy {
            if case .index = $0 { true } else { false }
        }
    }
}

/// A bridged member the loop calls with the values in the registers, in the order of its parameters,
/// which the checker proved are of their types: the glue is called with them as it takes them. A member
/// that changes its receiver, takes a variadic or a defaulted parameter, or is called with other labels
/// than its parameters', has no plan, and is called as a call is.
final class BridgedPlan {
    /// What a parameter of the member is given: the argument at a position of the call, or, for one the
    /// call leaves out, its default as a literal, or `.nothing`, which the member's Swift function fills
    /// in itself.
    enum Fill {
        case argument(Int)
        case value(Value)
    }

    let positional: @Sendable (Value, [Value]) throws -> Value
    /// For each parameter of the member, in order, what it is given.
    let fills: [Fill]
    /// `Type.member`, which an error the member throws is said to come from.
    let place: String
    let function: Function
    let name: String
    /// `nil?.name` is nil, except for the members of `Optional` itself.
    let keepsNilReceiver: Bool

    init(
        positional: @escaping @Sendable (Value, [Value]) throws -> Value,
        function: Function,
        typeName: String,
        fills: [Fill]
    ) {
        self.positional = positional
        self.fills = fills
        place = "\(typeName).\(function.name ?? "member")"
        self.function = function
        name = function.name ?? "member"
        keepsNilReceiver = typeName == "Optional"
    }
}

/// A local a piece of code the tree evaluator runs mentions, which it is given in its frame.
struct TreeLocal {
    let slot: Register
    let name: String
    let mutable: Bool
    /// Kept in a cell a closure shares: the frame shares the cell too.
    let boxed: Bool
}

/// An expression or a statement the compiler leaves to the tree evaluator, with the locals it
/// mentions.
final class TreeNode {
    enum Source {
        case expression(Expr)
        case statement(Statement)
    }

    let source: Source
    let locals: [TreeLocal]
    /// How many slots the frame has: as many as the function's locals.
    let frameSize: Int

    init(source: Source, locals: [TreeLocal], frameSize: Int) {
        self.source = source
        self.locals = locals
        self.frameSize = frameSize
    }
}

/// A local a closure names, kept in a cell the closure shares.
struct CapturedCell {
    let name: String
    let register: Register
    let mutable: Bool
}

/// A value a capture list takes when the closure is made: `[weak self, count]`.
struct TakenValue {
    let name: String
    let register: Register
    let isWeak: Bool
    let isUnowned: Bool
}

/// A closure as written, or a function declared in a block: what it captures from the code that makes
/// it.
final class ClosureSite {
    /// What the functions it makes are written as.
    enum Source {
        case literal(ClosureLiteral)
        /// A nested function, which is a closure with a name.
        case declaration(FunctionDecl)
    }

    let source: Source
    /// The locals it names, each kept in a cell the closure shares.
    let cells: [CapturedCell]
    /// The other names it uses, which are the enclosing closure's own captures, if anything.
    let others: [String]
    let captures: [TakenValue]
    /// What the VM made of the first function it made, which those made with as many scopes share:
    /// each is a new `Function`, and would be compiled again.
    @exclusivity(unchecked) var code = VMCode.untried

    init(
        source: Source,
        cells: [CapturedCell],
        others: [String],
        captures: [TakenValue]
    ) {
        self.source = source
        self.cells = cells
        self.others = others
        self.captures = captures
    }
}

/// A stretch of code whose errors go somewhere else.
struct Handler {
    enum Catches {
        /// What `catch` catches: errors a script's `catch` sees.
        case runtimeErrors
        /// Any error: a `defer` runs however its block ends.
        case everything
    }

    var start: Int
    var end: Int
    var target: Int
    var catches: Catches
    /// Where the error's value (what `catch` binds) goes, if anywhere.
    var register: Register?
    /// Whether the error is kept for the code at `target` to throw again or hand on.
    var keepsError: Bool
    /// Whether it guards an expression (`try?`, `try!`) and not statements: the error has not left a
    /// statement yet, so it has not been told which one.
    var isExpression = false
    /// How many blocks that declare by name are open around it: an error it catches leaves the
    /// task's scopes at those the frame began with and theirs (`Code.scopeMark`).
    var scopeDepth = 0
}

/// How the loop calls a function written in Swift by name (`max(a, b)`): its body, and what each
/// parameter is given from the registers, as `bind` would give it.
final class NativeFunctionPlan {
    /// What a parameter is given: the argument at a position, its default, or, for a variadic one,
    /// the arguments from a position on, as a list.
    enum Fill {
        case argument(Int)
        case value(Value)
        case rest(Int)
    }

    let function: Function
    let body: @Sendable (Interpreter, _ receiver: Value, _ arguments: [Value]) throws -> Value
    let fills: [Fill]

    init(
        function: Function,
        body:
            @escaping @Sendable (Interpreter, _ receiver: Value, _ arguments: [Value]) throws ->
            Value,
        fills: [Fill]
    ) {
        self.function = function
        self.body = body
        self.fills = fills
    }
}
