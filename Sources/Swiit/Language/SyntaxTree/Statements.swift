import Foundation
import SwiftSyntax

// MARK: - AST

struct Program: Equatable, Sendable {
    var statements: [Statement]
    /// Each statement's line in the source, 1-based, for error messages.
    var lines: [Int] = []
    /// Where each statement is, as far as it is known: for pointing at it in an error.
    var ranges: [SourceRange] = []
    /// The expressions each statement has, and where they are, for an error to point at one of
    /// them.
    var spots: [[Spot]] = []
    /// For a block of a body given a frame (`FrameResolver`), the locals it begins with and
    /// declares, each in its slot; nil for one run by name.
    var locals: [Local]?
    /// For a body given a frame, how many slots it has; nil for one run by name.
    var frameSize: Int?
    /// For a body given a frame, the slots of the locals a closure in it names: these are kept in
    /// a cell, which the closure shares, and not in the slot itself (the VM, `Docs/vm.md`).
    var capturedSlots: Set<Int> = []
    /// For a block of a body given a frame, whether it declares a function or a type: those are bound
    /// by name, in a scope the block has while it runs, as Swift scopes a local function to its block.
    var declaresByName = false
    /// For a body given a frame, whether any of its blocks declares by name: a frame of it keeps how
    /// many scopes it began with, which it goes back to (the VM's `Code.scopeMark`).
    var hasDeclaringBlocks = false
    /// For a block the checker has checked, the types it gave the variables the block binds: those
    /// it declares, and those it begins with (parameters, a loop's variables, an `if let`'s names).
    var types: [String: TypeExpression] = [:]

    /// A local, the slot of its frame it lives in, and its type as the checker gave it (none for a
    /// block the checker did not check, and for an unnamed parameter, which nothing reads).
    struct Local: Equatable, Sendable {
        var name: String
        var slot: Int
        var type: TypeExpression?
    }

    /// Programs are equal by what they say, wherever it was written.
    static func == (lhs: Program, rhs: Program) -> Bool {
        lhs.statements == rhs.statements
    }

    init(
        statements: [Statement],
        lines: [Int] = [],
        ranges: [SourceRange] = [],
        spots: [[Spot]] = []
    ) {
        self.statements = statements
        self.lines = lines
        self.ranges = ranges
        self.spots = spots
    }
}

enum Statement: Equatable, Sendable {
    case declare(name: String, mutable: Bool, value: Expr)
    /// A `let` or `var` in a block of a body given a frame: bound in its slot (`FrameResolver`).
    case declareLocal(Program.Local, mutable: Bool, value: Expr)
    /// `x = v`, `p.x += 1`, `xs[0] = v`.
    case assign(Assignment)
    case function(FunctionDecl)
    /// A function declared in a block of a body given a frame, bound in its slot as a `let` is
    /// (`FrameResolver`): one a call through its value calls as a call by its name would.
    case declareLocalFunction(Program.Local, FunctionDecl)
    /// `do { … } catch Oops.bad { … } catch let e as Oops { … } catch { … }`:
    /// an error from the body runs the first clause whose pattern (and
    /// `where`) matches it, as a switch's cases do; a clause without a
    /// pattern matches any, binding `error`. An error none matches goes on.
    case doCatch(body: Program, clauses: [SwitchCase])
    /// `throw Oops(code: 2)`: an Error, which the nearest matching `catch` gets.
    case throwStatement(Expr)
    case enumDecl(EnumDecl)
    case structDecl(StructDecl)
    /// `extension Sequence { func filter(…) … }`: the prelude's methods of
    /// every sequence.
    case extensionDecl(name: String, methods: [FunctionDecl])
    /// `extension Int { … }`: members and protocols added to a type.
    case typeExtension(ExtensionDecl)
    /// `protocol Shape { … }`: what conforming types have.
    case protocolDecl(ProtocolDecl)
    /// `class` and `actor`: a reference type.
    case classDecl(ClassDecl)
    /// `infix operator ** : MultiplicationPrecedence`, `precedencegroup …`: kept, so later
    /// programs read operators by it; `key` names what it declares.
    case operatorDeclaration(key: String, source: String)
    /// `defer { … }`: runs when the block it's in ends, however it ends,
    /// last deferred first. At a script's top level, when the script ends.
    case deferBlock(Program)
    /// Carries on into the next case of a switch.
    case fallthroughStatement
    case returnStatement(Expr?)
    /// `guard let x = y else { return }`: unless the condition holds, runs
    /// the `else`, which must leave the block; what it binds stays bound
    /// for the rest of the block.
    case guardStatement(IfStatement.Condition, otherwise: Program, locals: [Program.Local] = [])
    /// `break`, or `break outer` out of the loop labeled `outer:`.
    case breakStatement(label: String? = nil)
    case continueStatement(label: String? = nil)
    /// An expression on its own: a call, an assignment's value, or at the
    /// prompt, a value to show.
    case expression(Expr)
    case ifStatement(IfStatement)
    case switchStatement(SwitchStatement)
    case forLoop(ForLoop)
    case whileLoop(WhileLoop)
}

extension Program {
    /// The names its own statements declare: its variables, functions and types.
    var declaredNames: Set<String> {
        var names: Set<String> = []
        for statement in statements {
            switch statement {
            case .declare(let name, _, _): names.insert(name)
            case .declareLocal(let local, _, _): names.insert(local.name)
            case .function(let decl), .declareLocalFunction(_, let decl): names.insert(decl.name)
            case .structDecl(let decl): names.insert(decl.name)
            case .classDecl(let decl): names.insert(decl.name)
            case .enumDecl(let decl): names.insert(decl.name)
            case .protocolDecl(let decl): names.insert(decl.name)
            default: break
            }
        }
        return names
    }
}

extension Statement {
    /// A struct or enum declaration, which a block declares before it runs.
    var declaresType: Bool {
        switch self {
        case .structDecl, .enumDecl, .typeExtension, .protocolDecl, .classDecl: true
        default: false
        }
    }
}

struct IfStatement: Equatable, Sendable {
    enum Condition: Equatable, Sendable {
        /// A Bool.
        case expression(Expr)
        /// `if let name = value`: runs the body with `name` bound when the
        /// value isn't nil.
        case binding(name: String, mutable: Bool, value: Expr)
        /// `if case .failed(let code) = result`.
        case pattern(Pattern, Expr)
    }

    var condition: Condition
    var then: Program
    var otherwise: Program?

    /// A branch of an `if` expression: the one expression it is, or an
    /// `else if`'s own `if` expression.
    static func branchExpression(_ branch: Program) -> Expr? {
        guard branch.statements.count == 1 else { return nil }
        switch branch.statements[0] {
        case .expression(let expr): return expr
        case .ifStatement(let node): return node.asExpression.map(Expr.ifExpression)
        default: return nil
        }
    }

    /// A branch that is `expr`.
    static func branch(_ expr: Expr) -> Program {
        Program(statements: [.expression(expr)])
    }

    /// This `if` as an expression, when it can be one: with an `else`, and
    /// every branch one expression. `else if` branches become expressions too.
    var asExpression: IfStatement? {
        guard let otherwise, let thenExpr = IfStatement.branchExpression(then),
            let elseExpr = IfStatement.branchExpression(otherwise)
        else { return nil }
        return IfStatement(
            condition: condition,
            then: IfStatement.branch(thenExpr),
            otherwise: IfStatement.branch(elseExpr)
        )
    }

    init(condition: Condition, then: Program, otherwise: Program? = nil) {
        self.condition = condition
        self.then = then
        self.otherwise = otherwise
    }
}

/// `enum Name: RawType { case a, b(label: Type) = raw }`
struct EnumDecl: Equatable, Sendable {
    var name: String
    var rawType: TypeExpression?
    var cases: [EnumCaseDecl]
    /// `enum Level: Int, Comparable`: the protocols after any raw type.
    var conformances: [String] = []
    /// Computed properties (an enum has no stored ones), methods and the static ones.
    var properties: [PropertyDecl] = []
    var methods: [FunctionDecl] = []
    var staticProperties: [PropertyDecl] = []
    var staticMethods: [FunctionDecl] = []
    /// `init(code: String)`, which sets `self` to a case.
    var initializers: [FunctionDecl] = []
    /// `enum Result<Success, Failure: Error>`: the type parameters, in order, with what the clause
    /// and `where` ask of them.
    var generics: [Symbol.GenericParameter] = []
    /// The type parameters' names, in order: what a value's type arguments bind.
    var typeParameters: [String] { generics.map(\.name).filter { !$0.contains(".") } }

    init(
        name: String,
        rawType: TypeExpression? = nil,
        cases: [EnumCaseDecl],
        conformances: [String] = []
    ) {
        self.name = name
        self.rawType = rawType
        self.cases = cases
        self.conformances = conformances
    }
}

struct EnumCaseDecl: Equatable, Sendable {
    var name: String
    var rawValue: Expr?
    var associated: [AssociatedValue]

    init(name: String, rawValue: Expr? = nil, associated: [AssociatedValue]) {
        self.name = name
        self.rawValue = rawValue
        self.associated = associated
    }
}

struct AssociatedValue: Equatable, Sendable {
    var label: String?
    var type: TypeExpression

    init(label: String? = nil, type: TypeExpression) {
        self.label = label
        self.type = type
    }
}

struct SwitchStatement: Equatable, Sendable {
    var subject: Expr
    var cases: [SwitchCase]

    init(subject: Expr, cases: [SwitchCase]) {
        self.subject = subject
        self.cases = cases
    }
}

/// `case p1, p2 where guard: body`; no patterns is `default:`. The guard is
/// the last pattern's, as a `where` is the case item's it follows in Swift.
struct SwitchCase: Equatable, Sendable {
    var patterns: [Pattern]
    var guardExpr: Expr?
    var body: Program

    init(patterns: [Pattern], guardExpr: Expr? = nil, body: Program) {
        self.patterns = patterns
        self.guardExpr = guardExpr
        self.body = body
    }
}

indirect enum Pattern: Equatable, Sendable {
    /// `_`
    case wildcard
    /// `let x`: matches anything, binding it.
    case binding(name: String, mutable: Bool)
    /// `.failed(code: let c)`, or `Result.failed(…)`; nil arguments match
    /// whatever associated values the case has.
    case enumCase(type: String?, name: String, arguments: [PatternArgument]?)
    /// A value to compare with, or a range to be in: `3`, `"a"`, `1...9`.
    case expression(Expr)
    /// `let e as Oops`, `_ as Int`: a value of that type, matched as one.
    case cast(Pattern, TypeExpression)
    /// `is Oops`: a value of that type.
    case isType(TypeExpression)
    /// `(a, _)`, `(1, let b)`: a tuple, element by element.
    case tuple([Pattern])
    /// `5...`, `..<3`, `...9`: what is at least, below, or at most a bound.
    case partialRange(lower: Expr?, upper: Expr?, closed: Bool)
    /// `let x?`: a value that isn't nil, matched as what it holds.
    case some(Pattern)
}

extension Pattern {
    /// Whether it matches every value: `_`, `let e`.
    var catchesAll: Bool {
        switch self {
        case .wildcard, .binding: true
        default: false
        }
    }
}

struct PatternArgument: Equatable, Sendable {
    var label: String?
    var pattern: Pattern

    init(label: String? = nil, pattern: Pattern) {
        self.label = label
        self.pattern = pattern
    }
}

struct ForLoop: Equatable, Sendable {
    /// What each element is matched with: a name, `_`, or a tuple of those
    /// (`for (i, x) in …`).
    var pattern: Pattern
    var sequence: Expr
    var body: Program
    /// `for try await x in s`: s is an AsyncSequence, whose reading waits
    /// (`await`) and may throw (`try`).
    var isAwait = false
    var isTry = false
    /// `outer: for …`, which `break outer` and `continue outer` name.
    var label: String?

    init(
        variable: String,
        sequence: Expr,
        body: Program,
        isAwait: Bool = false,
        isTry: Bool = false,
        label: String? = nil
    ) {
        self.init(
            pattern: variable == "_" ? .wildcard : .binding(name: variable, mutable: false),
            sequence: sequence,
            body: body,
            isAwait: isAwait,
            isTry: isTry,
            label: label
        )
    }

    init(
        pattern: Pattern,
        sequence: Expr,
        body: Program,
        isAwait: Bool = false,
        isTry: Bool = false,
        label: String? = nil
    ) {
        self.pattern = pattern
        self.sequence = sequence
        self.body = body
        self.isAwait = isAwait
        self.isTry = isTry
        self.label = label
    }
}

struct WhileLoop: Equatable, Sendable {
    /// A Bool.
    var condition: Expr
    var body: Program
    /// `repeat { … } while condition`: the body runs once before the first test.
    var isRepeat = false
    var label: String?

    init(condition: Expr, body: Program, isRepeat: Bool = false, label: String? = nil) {
        self.condition = condition
        self.body = body
        self.isRepeat = isRepeat
        self.label = label
    }
}
