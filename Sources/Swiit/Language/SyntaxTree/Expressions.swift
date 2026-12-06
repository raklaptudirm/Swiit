import Foundation

struct RecordEntry: Equatable, Sendable {
    var key: Expr
    var value: Expr

    init(key: Expr, value: Expr) {
        self.key = key
        self.value = value
    }
}

/// A piece of a string: text, or an interpolated expression.
enum StringPart: Equatable, Sendable {
    case literal(String)
    case expression(Expr)
}

struct Argument: Equatable, Sendable {
    var label: String?
    var value: Expr

    init(label: String? = nil, value: Expr) {
        self.label = label
        self.value = value
    }
}

indirect enum Expr: Equatable, Sendable {
    /// The expression, naming the overload the checker chose where it chose among several.
    func choosing(_ overload: Int?) -> Expr {
        overload.map { .chosen(self, overload: $0) } ?? self
    }

    /// `await j`, or `try await j`.
    var isAwait: Bool {
        switch self {
        case .await: true
        case .attempt(let inner, _): inner.isAwait
        default: false
        }
    }

    case literal(Value)
    case string([StringPart])
    case variable(String)
    /// A local of a body given a frame, read from its slot (`FrameResolver`).
    case local(Program.Local)
    /// `try expr`, `try? expr` or `try! expr`.
    case attempt(Expr, TryKind)
    /// `await job`, or a bare `await` for the most recent job. Under `try`
    /// (`throwing`), a job that failed throws.
    case await(Expr, throwing: Bool)
    case list([Expr])
    case record([RecordEntry])
    case closure(ClosureLiteral)
    /// `async let x = f()`'s value: the closure `{ f() }` run as a task the
    /// scope owns, which is what `x` holds (a `Task`); reading `x` awaits it.
    case childTask(ClosureLiteral)
    case call(Expr, [Argument])
    /// `value.name`: a record field, or a member like `count`.
    case member(Expr, String)
    /// `.directory` or `.failed(code: 2)`: a case whose enum comes from
    /// context, like the other side of `==` or a parameter's type.
    case caseLiteral(String, [Argument]?)
    case unary(UnaryOperator, Expr)
    case binary(BinaryOperator, Expr, Expr)
    case index(Expr, Expr)
    /// `counts[word, default: 0]`: a dictionary's value for the key, or the default.
    case indexDefault(Expr, Expr, Expr)
    /// `grid[row: 1, column: 2]`, `m[1, 2]`: a subscript with several or labeled arguments.
    case subscripted(Expr, [Argument])
    /// `(name: "x", 2)`: a tuple, labeled or not.
    case tuple([Argument])
    /// `let x: T = e`: the value, of the type written.
    case annotated(Expr, TypeExpression)
    /// `x!`: the optional's value; nil stops with an error.
    case forceUnwrap(Expr)
    /// `x?.name`: nil if `x` is, and its member otherwise.
    case optionalMember(Expr, String)
    /// `x?[i]`: nil if `x` is, and its element otherwise.
    case optionalIndex(Expr, Expr)
    /// `x?[label: i]`, and what the checker makes of `x?.name` on a `@dynamicMemberLookup` type:
    /// nil if `x` is, and its subscript's value otherwise.
    case optionalSubscripted(Expr, [Argument])
    /// A function, method, initializer or subscript, with the overload the checker chose: the
    /// candidate at that position. Only the checker makes these.
    case chosen(Expr, overload: Int)
    /// `x.name` called, where `name` is a method an extension of `owner` (a type or a protocol)
    /// adds: the one at that position among the extension's methods of the name. Only the checker
    /// makes these.
    case extensionMethod(Expr, owner: String, overload: Int)
    /// A class's method the checker chose among several of its name, by its signature, which an
    /// override keeps: the method of that signature the instance's class has, its own or an
    /// override. Only the checker makes these.
    case chosenBySignature(Expr, signatureKey: String)
    /// `x.name`, a stored property of the struct the checker knows `x` is, at that position among the
    /// type's stored properties, which is where a value of it holds the field: one that is not lazy
    /// or weak and has no observers. Only the checker makes these.
    case stored(Expr, position: Int)
    /// A generic function as called here, with the types its type parameters are in this call, for
    /// a body that names them (`T()`, `x as? T`). Only the checker makes these.
    case specialized(Expr, [TypeArgument])
    /// A member of a Swift type, bridged (Bridge.swift): the member the
    /// checker chose, by its position among its type's, with `self` if it
    /// isn't static. Only the checker makes these.
    case bridged(type: String, member: Int, receiver: Expr?, arguments: [Argument])
    /// `x as? T`, `x as! T`, `x is T`, or `x as T`.
    case cast(Expr, TypeExpression, CastKind)
    /// A cast that always succeeds, the value being of that type already: it gives the value
    /// (`true` for `is`). Only the checker makes these.
    case decidedCast(Expr, TypeExpression, CastKind)
    /// What gives the metatype of a type with no other type among its values (`type(of: x)` for an
    /// `Int?`): the expression, run for what it does, then the value that stands for the type. Only
    /// the checker makes these.
    case decidedType(Expr, TypeDecision)
    /// A value converted to `Any`, or to another existential type, held with the type it had, which
    /// the value alone doesn't say (`Optional(3)` holds `3`). Only the checker makes these.
    case existential(Expr, TypeExpression)
    /// A type written where a value goes (`[Int?].self`), and the value that stands for it, which
    /// the checker fills in.
    case typeValue(TypeExpression, Value?)
    /// `#filePath`: the path of the script it's in.
    case filePath
    /// `#name(arguments)`: an expression macro the host registered (`ExpressionMacro`), which the
    /// checker replaces with the expression it expands to. Only the checker sees these.
    case macro(String, [Argument])
    /// `if c { a } else { b }`, or `c ? a : b`: a value from one of two
    /// branches, each one expression (see `IfStatement.branchExpression`).
    case ifExpression(IfStatement)
    /// `\.size` or `\FileEntry.size`: a key path, its root type given or
    /// taken from context.
    case keyPath(root: String?, path: [KeyPathComponent])
    /// A call returning Void, as a value: `()` once it's run, so `try?`
    /// can tell success (`()`) from failure (nil). Only the checker makes these.
    case voidValue(Expr)
    /// `&x`, an argument for an `inout` parameter: the place whose value goes
    /// in and comes back changed.
    case inoutArgument(Expr)
    /// A value shown as text by its static type, which says what the value
    /// alone can't: an optional's `Optional(5)`, in `print(x)` and `"\(x)"`.
    /// Only the checker makes these.
    case described(Expr, TypeExpression)
}

enum TryKind: Equatable, Sendable {
    /// `try`: an error goes on to whatever handles it.
    case plain
    /// `try?`: nil instead of a runtime error.
    case optional
    /// `try!`: a runtime error stops the whole script, not just the line.
    case forced
}

enum CastKind: Equatable, Sendable {
    /// `as?`: the value as that type, or nil.
    case conditional
    /// `as!`: the value as that type, or an error.
    case forced
    /// `is`: whether it's that type.
    case check
    /// `as`: the same value, seen as a type it already fits.
    case upcast
}

enum UnaryOperator: String, Sendable {
    case not = "!"
    case negate = "-"
    /// `~x`: an Int's bits, flipped.
    case bitNot = "~"
}

extension BinaryOperator {
    /// `==`, `!=`, `<`, `<=`, `>` and `>=`.
    var isComparison: Bool {
        switch self {
        case .equal, .notEqual, .less, .lessEqual, .greater, .greaterEqual: true
        default: false
        }
    }
}

enum BinaryOperator: String, Sendable {
    case or = "||", and = "&&"
    case coalesce = "??"
    case equal = "==", notEqual = "!="
    case lessEqual = "<=", greaterEqual = ">=", less = "<", greater = ">"
    case closedRange = "...", halfOpenRange = "..<"
    case add = "+", subtract = "-"
    case multiply = "*", divide = "/", remainder = "%"
    /// An Int's bits: `&`, `|`, `^`, and shifts, which are Swift's smart ones
    /// (an overshift is all zeros or all sign, a negative shift goes the other way).
    case bitAnd = "&", bitOr = "|", bitXor = "^", shiftLeft = "<<", shiftRight = ">>"
    /// Arithmetic that wraps around instead of overflowing.
    case wrapAdd = "&+", wrapSubtract = "&-", wrapMultiply = "&*"
    /// Shifts by the amount's low bits: `1 &<< 65` is `1 << 1`.
    case maskShiftLeft = "&<<", maskShiftRight = "&>>"
}

/// What a type parameter is in one call: `T` is `Int`.
struct TypeArgument: Hashable, Sendable {
    var name: String
    var type: TypeExpression
    /// The value that stands for the type, which the checker fills in when the type names no type
    /// parameter: what the body's `T.self` is.
    var decided: Decided?

    init(name: String, type: TypeExpression, decided: Decided? = nil) {
        self.name = name
        self.type = type
        self.decided = decided
    }

    /// The value that stands for a type a call binds, and whether `type(of:)` of a value of the
    /// type gives it.
    enum Decided: Hashable, Sendable {
        /// Every value of the type is of it exactly and doesn't say so when it runs (`Int?`), so the
        /// metatype of one is this.
        case exact(Value)
        /// A value of the type says its type when it runs, or may be of another type (a class's).
        case open(Value)

        var value: Value {
            switch self {
            case .exact(let value), .open(let value): value
            }
        }
    }
}

extension Expr {
    /// The type `decidedType` gives.
    enum TypeDecision: Hashable, Sendable {
        /// The type, known when the expression is checked: the value that stands for it.
        case value(Value)
        /// A type parameter of the body the expression is in: what the call binds it to, if every
        /// value of that type is of it exactly (`T` is `Int?`), or else the value the expression
        /// gives.
        case boundParameter(String)
    }

    /// One step of a key path: a member read by name, or, on a `@dynamicMemberLookup` type without
    /// that member, what `subscript(dynamicMember:)` gives for the name. The checker says which.
    enum KeyPathComponent: Hashable, Sendable {
        case member(String)
        case dynamicMember(String)
        /// A dynamic member, with the subscript the checker chose: the one at that position. Only
        /// the checker makes these.
        indirect case chosen(KeyPathComponent, overload: Int)

        var name: String {
            switch self {
            case .member(let name), .dynamicMember(let name): name
            case .chosen(let inner, _): inner.name
            }
        }

        /// The component, naming the subscript the checker chose where it chose among several.
        func choosing(_ overload: Int?) -> KeyPathComponent {
            overload.map { .chosen(self, overload: $0) } ?? self
        }
    }
}
