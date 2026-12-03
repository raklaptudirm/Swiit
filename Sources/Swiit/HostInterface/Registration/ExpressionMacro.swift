import Foundation

/// An expression macro a host registers: `#name(arguments)` in a script stands for the Swift
/// expression `expand` writes, which the checker types and runs in the macro's place.
///
/// The checker expands a macro when it reaches it, so the expansion can depend on the types
/// around it: what each argument's type is, which of several candidate expressions types, what a
/// type's members are. The expansion names the arguments by their placeholders, and the code
/// written in each argument is checked where the expansion names it: a closure argument takes its
/// parameters' types from the call the expansion passes it to. A placeholder written twice runs
/// its argument twice. An expansion should declare no names of its own, as the code in its
/// arguments sees them.
public struct ExpressionMacro: Sendable {
    /// What follows the `#`.
    public var name: String
    /// The Swift expression one use of the macro stands for. What it throws is the script's type
    /// error, at the macro.
    public var expand: @Sendable (Expansion) throws -> String

    public init(_ name: String, expand: @escaping @Sendable (Expansion) throws -> String) {
        self.name = name
        self.expand = expand
    }

    /// One use of a macro, being expanded: what is written in it, and what the checker knows at
    /// its place.
    public struct Expansion {
        /// What is written in the parentheses, then the trailing closure if there is one.
        public let arguments: [Argument]
        /// The type the macro's place asks for (`let x: Int = #m()`), if it asks for one.
        public let expectedType: TypeExpression?
        unowned let checker: TypeChecker

        /// One argument as written.
        public struct Argument: Sendable {
            public let label: String?
            /// The name the expansion writes where the argument's code goes.
            public let placeholder: String
            public let form: Form

            /// What kind of code the argument is, as written.
            public enum Form: Equatable, Sendable {
                /// A string literal with nothing interpolated: its text, which an expansion may
                /// read as a word rather than use as a value.
                case text(String)
                /// A closure, whose parameters take their types from where the expansion passes it.
                case closure
                /// Any other expression.
                case expression
            }
        }

        /// The type `expression` would have in the macro's place: in its scope, with the
        /// placeholders standing for the arguments. Nothing the checker has seen changes, so an
        /// expansion can try candidates and keep the one that types.
        public func type(of expression: String) throws(Diagnostic) -> TypeExpression {
            do {
                return checker.interpreter.byReference(try checker.trialType(of: expression))
            } catch {
                throw Diagnostic.of(error)
            }
        }

        /// The members of a type, as `TypeExpression.members(named:in:)` gives them, including what
        /// the program being checked declares.
        public func members(of type: TypeExpression) -> [Symbol] {
            checker.interpreter.members(of: type, named: nil, checker: checker)
        }

        /// What a name means at the macro's place: the functions, variables and types of that name
        /// the program and the host declare.
        public func declarations(named name: String) -> [Symbol] {
            guard let entry = checker.lookup(name) else { return [] }
            return checker.interpreter.declaredSymbols(of: name, entry, in: checker)
        }
    }
}

extension Interpreter {
    /// Makes `#name(…)` mean the macro in the scripts this interpreter checks from now on.
    public func register(_ macro: ExpressionMacro) {
        inCurrentTask { expressionMacros[macro.name] = macro }
    }
}
