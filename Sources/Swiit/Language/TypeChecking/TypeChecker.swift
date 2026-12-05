import Foundation
import SwiftSyntax

/// A mistake in types, found before anything runs: the statement (or, in a
/// script, the whole script) doesn't run. See Docs/types.md.
struct TypeError: Error, CustomStringConvertible {
    let message: String
    /// The line of the statement it's in, when there's more than one.
    var line: Int?
    /// Where the statement it's in is, as far as that is known.
    var range: SourceRange?
    /// Where the expression it's in is, when that is known: narrower than the statement.
    var spot: SourceRange?
    /// A call's arguments don't line up with a signature's parameters, as
    /// opposed to lining up with a value of the wrong type.
    var isArity = false

    init(_ message: String) {
        self.message = message
    }

    var description: String { message }
}

/// Works out the type of every expression and checks it fits where it's
/// used, as Swift does: local, two-way inference, with every function's
/// signature written. Names already bound in the host (from earlier
/// entries at the prompt, and the builtins) come from the host; those the
/// program declares come from the program.
///
/// It also decides what the interpreter would otherwise decide as it runs,
/// and writes that into the program it returns: which overload a call
/// uses (`.chosen`). Commands, pipelines and builtins' results are
/// `unknown` until phase 3, which fits anywhere.
final class TypeChecker {
    /// Where the interpreter finds a method a call reaches.
    enum Declarer: Equatable {
        /// Where the call finds it as it runs: the receiver's type's own, or a protocol's
        /// requirement, which the value's type meets.
        case found
        /// An extension of that type or protocol, at that position among its methods of the name:
        /// Swift calls what only an extension adds as the checker chose it, whatever the value.
        case `extension`(of: String, overload: Int)
    }

    struct Signature {
        var name: String
        var parameters: [Parameter]
        var returns: TypeExpression
        var isMutating = false
        var isThrowing = false
        /// `throws(E)`: the type of error it throws.
        var thrownType: TypeExpression?
        /// `rethrows`: a call throws if a closure passed to it does.
        var isRethrowing = false
        /// What it waits on: a call to an `async` one needs `await`.
        var effect: Effect = .sync
        /// Its position among the overloads the interpreter will have.
        var index = 0
        /// Where the interpreter finds it.
        var declarer: Declarer = .found
        /// Its type parameters and the protocols each must conform to:
        /// `sorted<V: Comparable>(by:)`, and a sequence method's `Element`.
        var generics: [Symbol.GenericParameter] = []
        /// Of those, the ones its body names (`T()`, `x as? T`), which a call tells it the types
        /// of.
        var typeParameters: Set<String> = []
        /// What the type parameters were in the call this was matched to.
        var solved: [String: TypeExpression] = [:]
        /// Its result is flattened if it is an optional of an optional (see
        /// `Function.flattensResult`).
        var flattensResult = false
        /// The attributes it was declared with.
        var attributes: [Swiit.Symbol.Attribute] = []
        /// The `///` lines above it.
        var documentation: Documentation?

        init(
            name: String,
            parameters: [Parameter],
            returns: TypeExpression,
            isMutating: Bool = false,
            isThrowing: Bool = false,
            isRethrowing: Bool = false,
            effect: Effect = .sync,
            index: Int = 0,
            generics: [Symbol.GenericParameter] = []
        ) {
            self.effect = effect
            self.name = name
            self.parameters = parameters
            self.returns = returns
            self.isMutating = isMutating
            self.isThrowing = isThrowing
            self.isRethrowing = isRethrowing
            self.index = index
            self.generics = generics
        }
    }

    /// What a name means in a scope: a variable, functions, a type.
    enum ScopeEntry {
        case protocolType(TypeProfile)
        case variable(TypeExpression, mutable: Bool)
        case functions([Signature])
        case structType(TypeProfile)
        case enumType(TypeProfile)
        /// A Swift type by name, bridged: `String`, `Int`.
        case swiftType(String)
        /// `async let x = …`: a `Task` the scope owns, whose value reading
        /// `x` awaits.
        case asyncLet(TypeExpression)
    }

    /// Where `return` goes: the declared result, or, for a closure that
    /// didn't say, the types its `return`s give.
    final class ReturnContext {
        let declared: TypeExpression?
        var seen: [TypeExpression] = []

        init(declared: TypeExpression?) {
            self.declared = declared
        }
    }

    /// Whether an error thrown here is handled: in a `throws` function, a
    /// closure, a `do` with a `catch`, or at the top level.
    struct ErrorContext {
        var handled: Bool
        /// What an error would have to leave, for messages.
        var boundary: Boundary = .topLevel
        /// The one type a `throws(E)` function throws, which a `throw` is checked against.
        var thrown: TypeExpression?

        enum Boundary {
            case topLevel, function(String), deferBlock

            /// Why an error can't get out, and what would let it.
            var unhandled: String {
                switch self {
                case .topLevel: "nothing catches it: use do/catch, try? or try!"
                case .function(let name):
                    "\(name) isn't 'throws': mark it 'throws', or use do/catch, try? or try!"
                case .deferBlock: "nothing thrown can leave a defer: use do/catch, try? or try!"
                }
            }
        }

        init(handled: Bool, boundary: Boundary = .topLevel, thrown: TypeExpression? = nil) {
            self.handled = handled
            self.boundary = boundary
            self.thrown = thrown
        }
    }

    unowned let interpreter: Interpreter
    /// The type whose member was last looked up, so a JSON field can be
    /// written into a lookup that runs.

    /// What the program declares, innermost last, on top of the host's names.
    var scopes: [[String: ScopeEntry]] = [[:]]
    /// The type parameters of the generic declarations being checked, innermost last: what a value
    /// of one is known to be is what its constraints say.
    var genericContexts: [[Symbol.GenericParameter]] = []
    /// The type parameters the body being checked needs bound when it runs, though it doesn't
    /// name them: a call in it gives the metatype of one (`type(of: x)` for an `x: T`).
    var typeParametersAskedFor: Set<String> = []
    /// The profile of each struct, class and enum the interpreter holds, built once per checker. What
    /// a type is declared with does not change afterward, and a redeclared type is another object.
    var typeProfiles: [ObjectIdentifier: TypeProfile] = [:]
    var returns: [ReturnContext] = []
    var errorContexts = [ErrorContext(handled: true)]
    /// The type of error the last call resolved throws, for the throwing site that follows it.
    var lastThrown: TypeExpression?
    /// What each throwing site seen throws: its type if the function it calls says (`throws(E)`),
    /// else nil (any Error).
    var thrownSeen: [TypeExpression?] = []
    /// Above zero while checking what a `try` covers.
    var tryDepth = 0
    /// Places that can throw, so far: how a `try` or a closure knows it
    /// covers one.
    var throwingSites = 0
    /// How many calls have been matched, which numbers each one's type variables.
    var matchedCalls = 0
    /// Above zero while checking what an `await` covers.
    var awaitDepth = 0
    /// Calls to `async` functions so far: how an `await` knows it covers one.
    var asyncSites = 0
    /// The effects of the top level, and of each function and closure being
    /// checked, innermost last (TypeChecker+Effects.swift).
    var effectContexts = [EffectContext(allowsAwait: true)]
    /// For each top-level function: the functions it calls without `await`.
    var topLevelUnawaited: [String: Set<String>] = [:]
    /// The functions the program being checked declares at its top level.
    var redeclaredHere: Set<String> = []
    var line: Int?
    /// Where the statement being checked is, when the program knows.
    var range: SourceRange?
    /// The expressions of the statement being checked, and where each was written.
    var spots: [Spot] = []
    /// What the extensions in the program being checked add, by type name.
    var localExtensions: [String: ExtensionLayer] = [:]
    /// The arguments of the macros being expanded, by the placeholders their expansions name them
    /// with (TypeChecker+Macros.swift).
    var macroArguments: [String: Expr] = [:]
    /// How many macro arguments have been given placeholders, so each has its own.
    var macroArgumentCount = 0

    init(interpreter: Interpreter) {
        self.interpreter = interpreter
    }

    /// Checks a program, returning it with what was decided written in.
    func check(_ program: Program) throws(TypeError) -> Program {
        var checked = program
        for statement in program.statements {
            if case .function(let decl) = statement { redeclaredHere.insert(decl.name) }
        }
        do {
            try checkBlock(&checked)
            recordUnawaitedCalls()
        } catch var error as TypeError {
            error.line = error.line ?? line
            error.range = error.range ?? range
            throw error
        } catch {
            preconditionFailure("the checker only throws TypeError")
        }
        return checked
    }

    /// The types of the globals a checked program declared, for the next
    /// entry at the prompt.
    var declaredGlobals: [String: TypeExpression] {
        scopes[0].compactMapValues { if case .variable(let type, _) = $0 { type } else { nil } }
    }
}
