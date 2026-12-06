import Foundation

// The sites of a function's code that name what a name is bound to: its calls and the globals it
// reads and sets, and where each found the declaration it names (`Docs/binding.md`).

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
    /// A `resolution` found in the globals that makes a value the loop makes, for the caller that
    /// last made the call: set as that caller makes it (`noteConstruct`), while `resolution` keeps
    /// what it names alive.
    @exclusivity(unchecked) private(set) var loopConstruct: LoopConstruct?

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
        loopConstruct = nil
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

    /// Makes the loop's copy of a call that makes a value, for `caller`, when the name was found in
    /// the globals.
    func noteConstruct(_ making: LoopConstruct.Making, by caller: ObjectIdentifier) {
        guard let resolution, case .globals = resolution.found.scopes else { return }
        loopConstruct = LoopConstruct(
            version: resolution.found.version,
            caller: caller,
            making: making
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

        /// The function the loop enters for it, which a frame runs without counting it: a function,
        /// or the initializer of the value it makes.
        var function: Function? {
            switch self {
            case .function(let called): called.function
            case .structure(let made): made.initializer
            case .instance(let made): made.entered
            case .variable, .native, .elsewhere: nil
            }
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

    /// How the loop makes the value a call makes, in plain words, for one caller: the loop takes it for that caller while `globalsVersion` is `version`.
    struct LoopConstruct {
        let version: Int
        let caller: ObjectIdentifier
        let making: Making

        enum Making {
            /// A struct's value, made from the arguments by its memberwise initializer.
            case memberwise(Unmanaged<StructType>, Unmanaged<MemberwisePlan>)
            /// A struct's value, which starts as the type's defaults, all literals, which the
            /// initializer's first change copies.
            case structure(Unmanaged<StructType>, Entered)
            /// A class's instance, whose properties start as literals or nothing.
            case instance(Unmanaged<ClassType>, Entered)
        }

        /// An initializer the loop enters in the scopes its caller runs in, which it shares.
        struct Entered {
            let initializer: Unmanaged<Function>
            let code: Unmanaged<Code>

            init(_ initializer: Function, _ code: Code) {
                (self.initializer, self.code) = (
                    .passUnretained(initializer), .passUnretained(code)
                )
            }
        }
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

        /// The initializer it enters, if it does.
        var initializer: Function? {
            if case .initializer(let function, _, _) = making { function } else { nil }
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

        /// The initializer it enters, if it does.
        var entered: Function? {
            if case .one(let function, _, _) = initializer { function } else { nil }
        }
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
