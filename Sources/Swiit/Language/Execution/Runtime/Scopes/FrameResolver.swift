/// Gives each local of a function, a closure or a program the slot of its frame it lives in: the
/// `let` and `var` of a block, and the names a block begins with (a `for`'s, an `if let`'s, a
/// `case`'s and a `catch`'s). What it cannot place leaves the whole body as it was, to be run by
/// name: a `guard let`, which binds into the block it is in, and a function or type declared
/// inside a block, which are bound by name where they are.
///
/// The program's own `let` and `var` are globals, which stay by name: the host and later runs read
/// them so. Each function or closure is a frame of its own.
struct FrameResolver {
    /// What the closures of a body named, which `expression` finds while it is not mutating.
    private final class Captures {
        var slots: Set<Int> = []
    }

    private let captures = Captures()
    private var next = 0
    private var size = 0
    private var placeable = true
    private var declares = false
    /// The functions of the block being resolved that are bound in slots (`localFunctions`).
    private var blockFunctions: [String: Program.Local] = [:]
    /// The types the checker gave the variables of the block being resolved (`Program.types`).
    private var blockTypes: [String: TypeExpression] = [:]
    /// The locals that can be named where the resolver is, innermost last: a variable that names
    /// one is read from its slot.
    private var visible: [Program.Local] = []

    /// The program, with the locals of its blocks and of the functions and closures in it given
    /// slots.
    static func resolve(program: Program) -> Program {
        resolve(body: program, isProgram: true)
    }

    /// A body with its parameters in its first slots, in order: one unnamed (`_`) has a slot too,
    /// under a name nothing can write.
    private static func resolve(
        body: Program,
        isProgram: Bool,
        parameters: [Parameter] = []
    ) -> Program {
        var resolver = FrameResolver()
        let names = parameters.map { $0.name == "_" ? "" : $0.name }
        var resolved = resolver.block(body, entering: names, isProgram: isProgram)
        guard resolver.placeable else { return body }
        resolved.frameSize = resolver.size
        resolved.capturedSlots = resolver.captures.slots
        resolved.hasDeclaringBlocks = resolver.declares
        return resolved
    }

    /// A declaration Swift allows only at the top level, met in a block: its body gets no frame.
    private mutating func unplaced(_ statement: Statement) -> Statement {
        placeable = false
        return statement
    }

    /// A function or type declared in a block: the block binds it by name, and the rest of the body
    /// keeps its frame. A local a nested function names is shared with it, as with a closure.
    private mutating func nested(_ statement: Statement, declaring: inout Bool) -> Statement {
        declaring = true
        switch statement {
        case .function(var decl):
            for name in decl.names.names {
                if let local = visible.last(where: { $0.name == name }) {
                    captures.slots.insert(local.slot)
                }
            }
            decl.body = FrameResolver.resolve(
                body: decl.body,
                isProgram: false,
                parameters: decl.parameters
            )
            return .function(decl)
        case .structDecl(var decl):
            FrameResolver.resolve(members: &decl)
            return .structDecl(decl)
        case .classDecl(var decl):
            FrameResolver.resolve(members: &decl.members)
            return .classDecl(decl)
        case .enumDecl(var decl):
            FrameResolver.resolve(enum: &decl)
            return .enumDecl(decl)
        default:
            return unplaced(statement)
        }
    }

    private mutating func block(
        _ program: Program,
        entering names: [String],
        isProgram: Bool = false
    ) -> Program {
        let start = next
        let seen = visible.count
        let outerTypes = blockTypes
        defer { blockTypes = outerTypes }
        blockTypes = program.types
        var locals = names.filter { $0 != "_" }.map { local(named: $0) }
        visible += locals
        // Its functions bound in slots are named from its start, as Swift lets a block's functions be.
        let outerFunctions = blockFunctions
        defer { blockFunctions = outerFunctions }
        blockFunctions = [:]
        if !isProgram {
            for name in FrameResolver.localFunctions(of: program) {
                let local = local(named: name)
                locals.append(local)
                visible.append(local)
                blockFunctions[name] = local
            }
        }
        var resolved = program
        var declaring = false
        resolved.statements = program.statements.map {
            statement($0, isProgram: isProgram, locals: &locals, declaring: &declaring)
        }
        resolved.declaresByName = declaring
        declares = declares || declaring
        next = start
        visible.removeLast(visible.count - seen)
        if !isProgram { resolved.locals = locals }
        return resolved
    }

    private mutating func statement(
        _ statement: Statement,
        isProgram: Bool,
        locals: inout [Program.Local],
        declaring: inout Bool
    ) -> Statement {
        switch statement {
        case .function(let decl) where !isProgram:
            if let local = blockFunctions[decl.name] { return localFunction(decl, in: local) }
            return nested(statement, declaring: &declaring)
        case .structDecl where !isProgram, .classDecl where !isProgram,
            .enumDecl where !isProgram:
            return nested(statement, declaring: &declaring)
        case .declare(let name, let mutable, let value):
            let value = expression(value)
            if isProgram || name == "_" {
                return .declare(name: name, mutable: mutable, value: value)
            }
            let local = local(named: name)
            locals.append(local)
            // Named from the next statement on: its own value can't name it.
            visible.append(local)
            return .declareLocal(local, mutable: mutable, value: value)
        case .function(var decl):
            decl.body = FrameResolver.resolve(
                body: decl.body,
                isProgram: false,
                parameters: decl.parameters
            )
            return .function(decl)
        case .structDecl(var decl):
            FrameResolver.resolve(members: &decl)
            return .structDecl(decl)
        case .classDecl(var decl):
            FrameResolver.resolve(members: &decl.members)
            return .classDecl(decl)
        case .typeExtension(var decl):
            guard isProgram else { return unplaced(statement) }
            FrameResolver.resolve(members: &decl.members)
            return .typeExtension(decl)
        case .enumDecl(var decl):
            FrameResolver.resolve(enum: &decl)
            return .enumDecl(decl)
        case .protocolDecl, .extensionDecl, .operatorDeclaration:
            return isProgram ? statement : unplaced(statement)
        case .guardStatement(let condition, let otherwise, _):
            // A program's own guard binds a global, which stays by name.
            if isProgram { return statement }
            return guardStatement(condition, otherwise: otherwise, locals: &locals)
        case .ifStatement(let node):
            return .ifStatement(ifStatement(node))
        case .forLoop(var loop):
            loop.sequence = expression(loop.sequence)
            loop.body = block(loop.body, entering: FrameResolver.names(in: loop.pattern))
            return .forLoop(loop)
        case .whileLoop(var loop):
            loop.condition = expression(loop.condition)
            loop.body = block(loop.body, entering: [])
            return .whileLoop(loop)
        case .switchStatement(var node):
            node.subject = expression(node.subject)
            node.cases = node.cases.map { switchCase($0) }
            return .switchStatement(node)
        case .doCatch(let body, let clauses):
            return .doCatch(
                body: block(body, entering: []),
                clauses: clauses.map { clause in
                    var resolved = clause
                    // A `catch` without a pattern has the error as `error`.
                    let names =
                        clause.patterns.isEmpty
                        ? ["error"] : clause.patterns.flatMap(FrameResolver.names(in:))
                    resolved.body = block(clause.body, entering: Array(Set(names)))
                    return resolved
                }
            )
        case .deferBlock(let body):
            return .deferBlock(block(body, entering: []))
        case .expression(let value):
            return .expression(expression(value))
        case .returnStatement(let value):
            return .returnStatement(value.map { expression($0) })
        case .throwStatement(let value):
            return .throwStatement(expression(value))
        case .assign(var assignment):
            assignment.value = expression(assignment.value)
            assignment.path = assignment.path.map(step)
            return .assign(assignment)
        case .declareLocal, .declareLocalFunction, .fallthroughStatement, .breakStatement,
            .continueStatement:
            return statement
        }
    }

    /// A guard: its `else` is a block of its own, which cannot name what the condition binds, and
    /// what it binds is a local of the block the guard is in from the next statement on.
    private mutating func guardStatement(
        _ condition: IfStatement.Condition,
        otherwise: Program,
        locals: inout [Program.Local]
    ) -> Statement {
        let resolved: IfStatement.Condition
        let names: [String]
        switch condition {
        case .expression(let value):
            resolved = .expression(expression(value))
            names = []
        case .binding(let name, let mutable, let value):
            resolved = .binding(name: name, mutable: mutable, value: expression(value))
            names = [name]
        case .pattern(let pattern, let value):
            resolved = .pattern(pattern, expression(value))
            names = FrameResolver.names(in: pattern)
        }
        let leaving = block(otherwise, entering: [])

        var introduced: [Program.Local] = []
        for name in names where name != "_" && !introduced.contains(where: { $0.name == name }) {
            let local = local(named: name)
            introduced.append(local)
            locals.append(local)
            visible.append(local)
        }
        return .guardStatement(resolved, otherwise: leaving, locals: introduced)
    }

    private mutating func ifStatement(_ node: IfStatement) -> IfStatement {
        var resolved = node
        let names: [String]
        switch node.condition {
        case .expression(let value):
            resolved.condition = .expression(expression(value))
            names = []
        case .binding(let name, let mutable, let value):
            resolved.condition = .binding(name: name, mutable: mutable, value: expression(value))
            names = [name]
        case .pattern(let pattern, let value):
            resolved.condition = .pattern(pattern, expression(value))
            names = FrameResolver.names(in: pattern)
        }
        resolved.then = block(node.then, entering: names)
        if let otherwise = node.otherwise {
            // An `else if` is an `if` statement alone in the `else`.
            resolved.otherwise = block(otherwise, entering: [])
        }
        return resolved
    }

    private mutating func switchCase(_ node: SwitchCase) -> SwitchCase {
        var resolved = node
        // Every pattern of a case binds the same names.
        let names = Set(node.patterns.flatMap(FrameResolver.names(in:)))
        resolved.body = block(node.body, entering: Array(names))
        return resolved
    }
}

// The next slot of the frame, and a local placed in it.
extension FrameResolver {
    /// A local of the block being resolved, in the next slot, with the type the checker gave it.
    fileprivate mutating func local(named name: String) -> Program.Local {
        // An unnamed parameter (`""`) is read by nothing, and the checker keys none of its types.
        assert(
            name.isEmpty || blockTypes[name] != nil,
            "the checker gave the local \(name) no type"
        )
        return Program.Local(name: name, slot: slot(), type: blockTypes[name])
    }

    fileprivate mutating func slot() -> Int {
        defer {
            next += 1
            size = max(size, next)
        }
        return next
    }
}

extension FrameResolver {
    /// A step of an assignment's target, with the names in its indexes resolved.
    private func step(_ step: Assignment.Step) -> Assignment.Step {
        switch step {
        case .index(let index): .index(expression(index))
        case .indexDefault(let key, let fallback):
            .indexDefault(expression(key), expression(fallback))
        case .chosen(let inner, let overload): .chosen(self.step(inner), overload: overload)
        case .stored(let inner, let position): .stored(self.step(inner), position: position)
        default: step
        }
    }

    /// An expression with the locals it names read from their slots, and its closures each with
    /// a frame of its own. What is not looked into is left as it was, to be run by name: an `if`
    /// expression that binds a name, and a pattern, whose bindings are made by name as they run.
    /// What holds one expression and says more of it: the same, holding it resolved. Nil for
    /// anything else.
    private func operation(_ value: Expr) -> Expr? {
        switch value {
        case .forceUnwrap(let inner): .forceUnwrap(expression(inner))
        case .cast(let inner, let type, let kind): .cast(expression(inner), type, kind)
        case .decidedCast(let inner, let type, let kind):
            .decidedCast(expression(inner), type, kind)
        case .decidedType(let inner, let type): .decidedType(expression(inner), type)
        case .existential(let inner, let type): .existential(expression(inner), type)
        case .described(let inner, let type): .described(expression(inner), type)
        default: nil
        }
    }

    private func expression(_ value: Expr) -> Expr {
        if let operation = operation(value) { return operation }
        switch value {
        case .variable(let name):
            return visible.last(where: { $0.name == name }).map(Expr.local) ?? value
        case .string(let parts):
            return .string(
                parts.map { part in
                    if case .expression(let inner) = part { return .expression(expression(inner)) }
                    return part
                }
            )
        case .index(let base, let index):
            return .index(expression(base), expression(index))
        case .indexDefault(let base, let key, let fallback):
            return .indexDefault(expression(base), expression(key), expression(fallback))
        case .subscripted(let base, let arguments):
            return .subscripted(expression(base), arguments.map(argument))
        case .optionalMember(let base, let name):
            return .optionalMember(expression(base), name)
        case .closure(var literal):
            // A local it names is shared with it, and so is kept where both can reach it.
            for name in literal.names.names {
                if let local = visible.last(where: { $0.name == name }) {
                    captures.slots.insert(local.slot)
                }
            }
            literal.body = FrameResolver.resolve(
                body: literal.body,
                isProgram: false,
                parameters: literal.parameters
            )
            return .closure(literal)
        case .call(let callee, let arguments):
            return .call(expression(callee), arguments.map(argument))
        case .chosen(let inner, let overload):
            return .chosen(expression(inner), overload: overload)
        case .extensionMethod(let inner, let owner, let overload):
            return .extensionMethod(expression(inner), owner: owner, overload: overload)
        case .chosenBySignature(let inner, let key):
            return .chosenBySignature(expression(inner), signatureKey: key)
        case .specialized(let inner, let types):
            return .specialized(expression(inner), types)
        case .member(let base, let name):
            return .member(expression(base), name)
        case .stored(let inner, let position):
            return .stored(expression(inner), position: position)
        case .bridged(let type, let member, let receiver, let arguments):
            return .bridged(
                type: type,
                member: member,
                receiver: receiver.map(expression),
                arguments: arguments.map(argument)
            )
        case .attempt(let inner, let kind):
            return .attempt(expression(inner), kind)
        case .await(let inner, let throwing):
            return .await(expression(inner), throwing: throwing)
        case .annotated(let inner, let type):
            return .annotated(expression(inner), type)
        case .binary(let op, let left, let right):
            return .binary(op, expression(left), expression(right))
        case .unary(let op, let operand):
            return .unary(op, expression(operand))
        case .list(let items):
            return .list(items.map(expression))
        case .tuple(let arguments):
            return .tuple(arguments.map(argument))
        case .ifExpression(let node):
            // One that tests a Bool binds nothing, so its branches are expressions like any other.
            guard case .expression(let condition) = node.condition, let otherwise = node.otherwise,
                let thenValue = IfStatement.branchExpression(node.then),
                let elseValue = IfStatement.branchExpression(otherwise)
            else { return value }
            return .ifExpression(
                IfStatement(
                    condition: .expression(expression(condition)),
                    then: IfStatement.branch(expression(thenValue)),
                    otherwise: IfStatement.branch(expression(elseValue))
                )
            )
        default:
            return value
        }
    }

    private func argument(_ argument: Argument) -> Argument {
        Argument(label: argument.label, value: expression(argument.value))
    }

    /// The names a pattern binds.
    static func names(in pattern: Pattern) -> [String] {
        switch pattern {
        case .binding(let name, _): [name]
        case .enumCase(_, _, let arguments): (arguments ?? []).flatMap { names(in: $0.pattern) }
        case .cast(let inner, _), .some(let inner): names(in: inner)
        case .tuple(let patterns): patterns.flatMap(names(in:))
        case .wildcard, .expression, .isType, .partialRange: []
        }
    }
}

// The bodies of a type's members, which are each a frame of their own as a function is.
extension FrameResolver {
    /// An enum's methods, initializers and properties, each a body of its own.
    fileprivate static func resolve(enum decl: inout EnumDecl) {
        decl.methods = resolved(decl.methods)
        decl.staticMethods = resolved(decl.staticMethods)
        decl.initializers = resolved(decl.initializers)
        decl.properties = resolved(decl.properties)
        decl.staticProperties = resolved(decl.staticProperties)
    }

    /// The methods, initializers and static methods of a type, each a frame of its own as a
    /// function is.
    fileprivate static func resolve(members decl: inout StructDecl) {
        decl.methods = resolved(decl.methods)
        decl.staticMethods = resolved(decl.staticMethods)
        decl.initializers = resolved(decl.initializers)
        decl.properties = resolved(decl.properties)
        decl.staticProperties = resolved(decl.staticProperties)
        decl.subscripts = decl.subscripts.map { declared in
            var declared = declared
            declared.getter = resolve(
                body: declared.getter,
                isProgram: false,
                parameters: declared.parameters
            )
            declared.setter = declared.setter.map {
                resolve(
                    body: $0,
                    isProgram: false,
                    parameters: declared.parameters + [named(declared.setterName)]
                )
            }
            return declared
        }
    }

    fileprivate static func named(_ name: String) -> Parameter { Parameter(name: name, type: .any) }

    /// The bodies of computed properties and observers: a getter takes nothing, a setter and an
    /// observer the value.
    fileprivate static func resolved(_ properties: [PropertyDecl]) -> [PropertyDecl] {
        properties.map { property in
            var property = property
            property.getter = property.getter.map { resolve(body: $0, isProgram: false) }
            property.setter = property.setter.map {
                resolve(body: $0, isProgram: false, parameters: [named(property.setterName)])
            }
            property.willSet = property.willSet.map {
                resolve(body: $0, isProgram: false, parameters: [named(property.willSetName)])
            }
            property.didSet = property.didSet.map {
                resolve(body: $0, isProgram: false, parameters: [named(property.didSetName)])
            }
            return property
        }
    }

    fileprivate static func resolved(_ functions: [FunctionDecl]) -> [FunctionDecl] {
        functions.map { function in
            var function = function
            function.body = resolve(
                body: function.body,
                isProgram: false,
                parameters: function.parameters
            )
            return function
        }
    }
}

// The functions a block binds in slots, as a `let` is, and not by name.
extension FrameResolver {
    /// A function bound in its slot: its body is a frame of its own, and a local it names is shared
    /// with it, as with a closure. Its own name is the function running, which it does not capture.
    private mutating func localFunction(
        _ decl: FunctionDecl,
        in local: Program.Local
    ) -> Statement {
        var decl = decl
        for name in decl.names.names where name != decl.name {
            if let named = visible.last(where: { $0.name == name }) {
                captures.slots.insert(named.slot)
            }
        }
        decl.body = FrameResolver.resolve(
            body: decl.body,
            isProgram: false,
            parameters: decl.parameters
        )
        return .declareLocalFunction(local, decl)
    }

    /// The names of the functions a block declares that are bound in slots, as a `let` is: those
    /// declared once, which a call through their value calls as a call by name would (no parameter
    /// has a default or is variadic or `inout`), which the block's code names, and which no other
    /// function of the block names. One no code names is only found by name, by a host that looks it
    /// up as the program runs (a shell's command); one another function names would hold its slot,
    /// and two that name each other would hold each other. Those stay bound by name in the block's
    /// scope, which holds them weakly.
    static func localFunctions(of block: Program) -> [String] {
        let functions = block.statements.compactMap { statement -> FunctionDecl? in
            if case .function(let decl) = statement { decl } else { nil }
        }
        var counts: [String: Int] = [:]
        for function in functions { counts[function.name, default: 0] += 1 }
        let candidates = functions.compactMap { function -> String? in
            let plain =
                counts[function.name] == 1 && function.resultBuilder == nil
                && function.parameters.allSatisfy {
                    $0.defaultValue == nil && !$0.variadic && !$0.isInout
                }
            let namedByAnother = functions.contains {
                $0.name != function.name && $0.names.names.contains(function.name)
            }
            return plain && !namedByAnother ? function.name : nil
        }
        guard !candidates.isEmpty else { return [] }
        let named = namedInCode(of: block)
        return candidates.filter(named.contains)
    }

    /// The names the code of a block uses, its functions' bodies left out: a variable, or a name a
    /// closure uses. Worked out only for a block that has functions to give slots to.
    private static func namedInCode(of block: Program) -> Set<String> {
        var names: Set<String> = []
        func collect(_ subject: Any) {
            if subject is Value || subject is String || subject is FunctionDecl { return }
            if let literal = subject as? ClosureLiteral {
                names.formUnion(literal.names.names)
                return
            }
            let mirror = Mirror(reflecting: subject)
            if mirror.displayStyle == .enum, let child = mirror.children.first,
                child.label == "variable", let name = child.value as? String
            {
                names.insert(name)
                return
            }
            for child in mirror.children { collect(child.value) }
        }
        for statement in block.statements { collect(statement) }
        return names
    }
}
