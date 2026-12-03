import Foundation

extension TypeChecker {
    // MARK: Statements

    func checkBlock(
        _ program: inout Program,
        declaring names: [String: ScopeEntry] = [:],
        newScope: Bool = false
    ) throws {
        if newScope { scopes.append(names) }
        defer { if newScope { scopes.removeLast() } }
        // Declared first, so functions and types can be used before (and by)
        // their declarations, as in Swift.
        var structs: [StructDecl] = []
        var classes: [ClassDecl] = []
        // What types are held to first.
        for statement in program.statements {
            if case .protocolDecl(let decl) = statement {
                scopes[scopes.count - 1][decl.name] = .protocolType(protocolInfo(decl))
            }
        }
        for statement in program.statements {
            switch statement {
            case .function(let decl): declareFunction(decl)
            case .structDecl(let decl): structs.append(decl)
            case .classDecl(let decl): classes.append(decl)
            case .enumDecl(let decl):
                scopes[scopes.count - 1][decl.name] = .enumType(enumInfo(decl))
            case .typeExtension(let decl): registerExtension(decl)
            default: break
            }
        }
        // A struct's untyped property takes its default's type, which may use
        // a struct declared after it: those wait for the ones they need.
        var firstError: TypeError?
        while !structs.isEmpty {
            var waiting: [StructDecl] = []
            for decl in structs {
                do {
                    scopes[scopes.count - 1][decl.name] = .structType(try structInfo(decl))
                } catch let error as TypeError {
                    firstError = firstError ?? error
                    waiting.append(decl)
                }
            }
            if waiting.count == structs.count, let firstError { throw firstError }
            structs = waiting
        }
        // A class waits for the one it comes from.
        while !classes.isEmpty {
            var waiting: [ClassDecl] = []
            for decl in classes {
                var superclass: TypeProfile?
                var conformances = decl.inherited
                if let first = decl.inherited.first, protocolInfo(named: first) == nil,
                    enumInfo(named: first) == nil
                {
                    if let parent = structInfo(named: first), parent.isClass {
                        superclass = parent
                        conformances.removeFirst()
                    } else if classes.contains(where: { $0.name == first }) {
                        waiting.append(decl)
                        continue
                    }
                }
                do {
                    scopes[scopes.count - 1][decl.name] = .structType(
                        try classInfo(decl, superclass: superclass, conformances: conformances)
                    )
                } catch let error as TypeError {
                    firstError = firstError ?? error
                    waiting.append(decl)
                }
            }
            if waiting.count == classes.count, let firstError { throw firstError }
            if waiting.count == classes.count { break }
            classes = waiting
        }
        for index in program.statements.indices {
            // A statement inside this one sets its own place; once it's checked, this one's is back
            // (on an error, the innermost stays).
            let outer = (line, range, spots)
            if index < program.lines.count { line = program.lines[index] }
            if index < program.ranges.count { range = program.ranges[index] }
            spots = index < program.spots.count ? program.spots[index] : []
            try checkStatement(&program.statements[index])
            (line, range, spots) = outer
        }
        // The variables of the scope the block's statements were checked in: its own, or for a body,
        // the one its caller began with its parameters.
        recordTypes(of: scopes[scopes.count - 1], in: &program)
    }

    /// Writes the types of what `entries` binds into `program`, whose locals the frame resolver gives
    /// them (`Program.types`): a variable's, an `async let`'s task, and a function's that is not
    /// overloaded.
    func recordTypes(of entries: [String: ScopeEntry], in program: inout Program) {
        for (name, entry) in entries {
            switch entry {
            case .variable(let type, _), .asyncLet(let type): program.types[name] = type
            case .functions(let signatures) where signatures.count == 1:
                program.types[name] = functionType(signatures[0])
            default: break
            }
        }
    }

    func checkStatement(_ statement: inout Statement) throws {
        switch statement {
        case .declareLocal(let local, let mutable, let value):
            // Given a slot after it was checked; checked again as what it was written as.
            var written = Statement.declare(name: local.name, mutable: mutable, value: value)
            try checkDeclaration(&written)
            if case .declare(_, _, let checked) = written {
                statement = .declareLocal(local, mutable: mutable, value: checked)
            }
        case .declareLocalFunction(let local, let decl):
            // The same, for a function given a slot.
            var written = Statement.function(decl)
            try checkDeclaration(&written)
            if case .function(let checked) = written {
                statement = .declareLocalFunction(local, checked)
            }
        case .declare, .assign, .function, .enumDecl, .structDecl, .typeExtension, .classDecl,
            .operatorDeclaration,
            .protocolDecl:
            return try checkDeclaration(&statement)
        case .doCatch, .throwStatement, .guardStatement, .returnStatement, .fallthroughStatement,
            .breakStatement,
            .continueStatement, .extensionDecl, .deferBlock, .expression, .ifStatement,
            .switchStatement, .forLoop,
            .whileLoop:
            return try checkControl(&statement)
        }
    }

    /// What a statement declares or assigns.
    private func checkDeclaration(_ statement: inout Statement) throws {
        switch statement {
        case .declare(let name, let mutable, var value):
            var type = try typeOf(&value)
            if type == .optional(.unknown), case .literal(.nothing) = value {
                throw TypeError("'nil' needs a type: let \(name): T? = nil")
            }
            if case .tuple([]) = type { type = .void }
            // `let _ = f()` binds nothing.
            if case .childTask = value {
                try checkAwaitAllowed()
                scopes[scopes.count - 1][name] = .asyncLet(type)
            } else if name != "_" {
                scopes[scopes.count - 1][name] = .variable(type, mutable: mutable)
            }
            statement = .declare(name: name, mutable: mutable, value: value)
        case .assign(var assignment):
            try checkAssignment(&assignment)
            statement = .assign(assignment)
        case .function(var decl):
            try checkFunction(&decl)
            statement = .function(decl)
        case .enumDecl(var decl):
            try checkEnum(&decl)
            statement = .enumDecl(decl)
        case .structDecl(var decl):
            try checkStruct(&decl)
            statement = .structDecl(decl)
        case .typeExtension(var decl):
            try checkExtension(&decl)
            statement = .typeExtension(decl)
        case .classDecl(var decl):
            try checkClass(&decl)
            statement = .classDecl(decl)
        case .operatorDeclaration, .protocolDecl:
            break
        default:
            preconditionFailure("this was sent to the wrong group")
        }
    }

    /// What a statement does: control flow, errors, expressions.
    private func checkControl(_ statement: inout Statement) throws {
        switch statement {
        case .doCatch(var body, var clauses):
            try checkDoCatch(&body, &clauses)
            statement = .doCatch(body: body, clauses: clauses)
        case .throwStatement(var value):
            try checkThrow(&value)
            statement = .throwStatement(value)
        case .guardStatement(let condition, var otherwise, _):
            var node = IfStatement(condition: condition, then: Program(statements: []))
            let bound = try checkCondition(&node)
            try checkBlock(&otherwise, newScope: true)
            guard definitelyLeaves(otherwise, orExits: true) else {
                throw TypeError(
                    "guard's else must not carry on: end it with return, break, continue or exit"
                )
            }
            // What the condition binds is bound for the rest of the block.
            for (name, symbol) in bound { scopes[scopes.count - 1][name] = symbol }
            statement = .guardStatement(node.condition, otherwise: otherwise)
        case .returnStatement(let value):
            var checked = value
            try checkReturn(&checked)
            statement = .returnStatement(checked)
        case .fallthroughStatement, .breakStatement, .continueStatement, .extensionDecl:
            break
        case .deferBlock(var body):
            // Nothing thrown can leave a `defer`, as in Swift.
            errorContexts.append(ErrorContext(handled: false, boundary: .deferBlock))
            try checkBlock(&body, newScope: true)
            errorContexts.removeLast()
            statement = .deferBlock(body)
        case .expression(var expr):
            _ = try typeOf(&expr)
            statement = .expression(expr)
        case .ifStatement(var node):
            try checkIf(&node)
            statement = .ifStatement(node)
        case .switchStatement(var node):
            try checkSwitch(&node)
            statement = .switchStatement(node)
        case .forLoop(var loop):
            let sequence = try typeOf(&loop.sequence)
            if loop.isAwait { try checkAsyncLoop(loop, over: sequence) }
            let element = try elementType(of: sequence, async: loop.isAwait)
            var bound: [String: ScopeEntry] = [:]
            try checkPattern(&loop.pattern, against: element, binding: &bound)
            try checkBlock(&loop.body, declaring: bound, newScope: true)
            statement = .forLoop(loop)
        case .whileLoop(var loop):
            try checkCondition(&loop.condition)
            try checkBlock(&loop.body, newScope: true)
            statement = .whileLoop(loop)
        default:
            preconditionFailure("this was sent to the wrong group")
        }
    }

    /// `do { … } catch …`: the body is checked with what its clauses catch, and each clause with what it binds.
    private func checkDoCatch(_ body: inout Program, _ clauses: inout [SwitchCase]) throws {
        // It handles what its body throws if a clause catches anything.
        let catchesAll = clauses.contains {
            $0.guardExpr == nil
                && ($0.patterns.isEmpty || $0.patterns.contains(where: \.catchesAll))
        }
        errorContexts.append(
            ErrorContext(
                handled: catchesAll || errorContexts.last!.handled,
                boundary: errorContexts.last!.boundary,
                thrown: catchesAll ? nil : errorContexts.last!.thrown
            )
        )
        let seenBefore = thrownSeen.count
        let sitesBefore = throwingSites
        try checkBlock(&body, newScope: true)
        errorContexts.removeLast()
        // What a `catch` that catches everything handles doesn't make the closure around it
        // throw.
        if catchesAll { throwingSites = sitesBefore }
        // What the body throws is one type, if every call in it says so (`throws(E)`).
        let seen = Array(thrownSeen[seenBefore...])
        var errorType = TypeExpression.named("Error")
        if let first = seen.first, let type = first, seen.allSatisfy({ $0 == type }) {
            errorType = type
        }
        if catchesAll { thrownSeen.removeSubrange(seenBefore...) }
        for index in clauses.indices {
            var bound: [String: ScopeEntry] = [:]
            if clauses[index].patterns.isEmpty {
                bound["error"] = .variable(errorType, mutable: false)
            } else {
                try checkPattern(
                    &clauses[index].patterns[0],
                    against: errorType,
                    binding: &bound
                )
            }
            scopes.append(bound)
            defer { scopes.removeLast() }
            if clauses[index].guardExpr != nil {
                try expect(&clauses[index].guardExpr!, .bool, "a catch's 'where'")
            }
            try checkBlock(&clauses[index].body, newScope: true)
            recordTypes(of: bound, in: &clauses[index].body)
        }

    }

    /// `throw value`: an error, or in a `throws(E)` function an E.
    private func checkThrow(_ value: inout Expr) throws {
        // In a `throws(E)` function, what is thrown is an E (so `throw .bad` names its case).
        if let thrown = errorContexts.last?.thrown {
            try expect(&value, thrown, "what this function throws")
            throwingSites += 1
            thrownSeen.append(thrown)
            try checkHandled("throw")
            return
        }
        let type = try typeOf(&value)
        guard conforms(type, to: "Error") else {
            throw TypeError(
                "only an Error can be thrown, and \(type) isn't one: declare it ': Error'"
            )
        }
        throwingSites += 1
        thrownSeen.append(nil)
        try checkHandled("throw")
    }

    /// `return value` against what the function says it returns.
    private func checkReturn(_ value: inout Expr?) throws {
        guard let context = returns.last else { return }
        if value != nil {
            if context.declared == .void {
                throw TypeError(
                    "a function without '->' returns nothing, so 'return' takes no value"
                )
            }
            if let declared = context.declared {
                try expect(&value!, declared, "the returned value")
            } else {
                context.seen.append(try typeOf(&value!))
            }
        } else if let declared = context.declared, declared != .void, declared != .unknown,
            declared != .optional(.void)
        {
            throw TypeError("this function must return \(declared)")
        }
    }

    /// `for try await x in s`: s must be an AsyncSequence, read where `await`
    /// may be written, and its reading throws (all of Swiit's do).
    func checkAsyncLoop(_ loop: ForLoop, over sequence: TypeExpression) throws {
        try checkAwaitAllowed()
        effectContexts[effectContexts.count - 1].effect = .async
        if let (_, throwing) = iteratedElement(of: sequence, async: true) {
            guard throwing else { return }
            guard loop.isTry else {
                throw TypeError("reading a \(sequence) can throw: write 'for try await'")
            }
            tryDepth += 1
            defer { tryDepth -= 1 }
            try throwingSite("'for try await'")
            return
        }
        if sequence != .unknown {
            guard let (bridgedType, bindings) = bridged(sequence),
                bridgedConforms(bridgedType, bindings, to: "AsyncSequence")
            else {
                throw TypeError("'for await' reads an AsyncSequence, and \(sequence) isn't one")
            }
        }
        // A task group that can't throw is read without `try`.
        if sequence.genericParts?.name == "TaskGroup", !loop.isTry { return }
        guard loop.isTry else {
            throw TypeError("reading a \(sequence) can throw: write 'for try await'")
        }
        tryDepth += 1
        defer { tryDepth -= 1 }
        try throwingSite("'for try await'")
    }

    /// A condition, which is a Bool.
    func checkCondition(_ condition: inout Expr) throws {
        let type = try typeOf(&condition, expecting: .bool)
        guard type == .bool || type == .unknown else {
            throw TypeError("a condition must be a Bool, not \(type)")
        }
    }

    func checkIf(_ node: inout IfStatement) throws {
        let bound = try checkCondition(&node)
        try checkBlock(&node.then, declaring: bound, newScope: true)
        if var otherwise = node.otherwise {
            try checkBlock(&otherwise, newScope: true)
            node.otherwise = otherwise
        }
    }

    /// An `if` expression's type: what both branches are, as for a list's
    /// elements, so `c ? 1 : nil` is an Int?.
    func ifExpressionType(
        _ node: inout IfStatement,
        expected: TypeExpression?
    ) throws -> TypeExpression {
        let bound = try checkCondition(&node)
        guard var thenExpr = IfStatement.branchExpression(node.then),
            var elseExpr = IfStatement.branchExpression(node.otherwise ?? Program(statements: []))
        else {
            throw TypeError("each branch of an if expression must be one expression")
        }
        scopes.append(bound)
        let thenNil = thenExpr == .literal(.nothing)
        let elseNil = elseExpr == .literal(.nothing)
        var thenType = thenNil ? nil : try typeOf(&thenExpr, expecting: expected)
        scopes.removeLast()
        let elseType = try typeOf(
            &elseExpr,
            expecting: expected ?? thenType.map { elseNil ? .optional($0) : $0 }
        )
        if thenNil { thenType = try typeOf(&thenExpr, expecting: expected ?? .optional(elseType)) }
        node.then = IfStatement.branch(thenExpr)
        node.otherwise = IfStatement.branch(elseExpr)
        guard let type = commonType([thenType!, elseType]) else {
            throw TypeError(
                "an if expression's branches must have one type, not \(thenType!) and \(elseType)"
            )
        }
        return type
    }

    /// Checks an `if`'s condition, giving what it binds for the `then` branch.
    func checkCondition(_ node: inout IfStatement) throws -> [String: ScopeEntry] {
        var bound: [String: ScopeEntry] = [:]
        switch node.condition {
        case .expression(var condition):
            try checkCondition(&condition)
            node.condition = .expression(condition)
        case .binding(let name, let mutable, var value):
            let type = try typeOf(&value)
            if let wrapped = type.optionalWrapped {
                bound[name] = .variable(wrapped, mutable: mutable)
            } else if type == .unknown {
                bound[name] = .variable(.unknown, mutable: mutable)
            } else {
                throw TypeError("'let' in a condition unwraps an optional, but this is \(type)")
            }
            node.condition = .binding(name: name, mutable: mutable, value: value)
        case .pattern(var pattern, var value):
            try checkPattern(&pattern, against: try typeOf(&value), binding: &bound)
            node.condition = .pattern(pattern, value)
        }
        return bound
    }

    func checkSwitch(_ node: inout SwitchStatement) throws {
        let subject = try typeOf(&node.subject)
        for index in node.cases.indices {
            var bound: [String: ScopeEntry] = [:]
            for patternIndex in node.cases[index].patterns.indices {
                try checkPattern(
                    &node.cases[index].patterns[patternIndex],
                    against: subject,
                    binding: &bound
                )
            }
            scopes.append(bound)
            defer { scopes.removeLast() }
            if node.cases[index].guardExpr != nil {
                try expect(&node.cases[index].guardExpr!, .bool, "a case's 'where'")
            }
            try checkBlock(&node.cases[index].body, newScope: true)
            recordTypes(of: bound, in: &node.cases[index].body)
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length - one branch for each case; a long walk over every case; splitting it is item 25 of Docs/agenda.md
    func checkPattern(
        _ pattern: inout Pattern,
        against written: TypeExpression,
        binding bound: inout [String: ScopeEntry]
    ) throws {
        let type = erased(written)
        switch pattern {
        case .wildcard:
            break
        case .binding(let name, let mutable):
            bound[name] = .variable(written, mutable: mutable)
        case .enumCase(let typeName, let name, var arguments):
            var subject = type
            // `.none` and `.some(let x)` against an optional: as in `typeOf`, an optional's two
            // cases are not an enum's at run time, so they are matched as nil and as the value,
            // unless the held type has cases of those names.
            if let held = subject.optionalWrapped, typeName == nil || typeName == "Optional",
                name == "none" || name == "some",
                !(erasedName(held).flatMap { enumInfo(named: $0)?.payload(of: name) } != nil)
            {
                if name == "none", arguments == nil || arguments?.isEmpty == true {
                    pattern = .expression(.literal(.nothing))
                    return
                }
                if name == "some", let arguments, arguments.count == 1 {
                    var inner = arguments[0].pattern
                    try checkPattern(&inner, against: held, binding: &bound)
                    pattern = .some(inner)
                    return
                }
            }
            if let wrapped = subject.optionalWrapped { subject = wrapped }
            // A generic enum's type arguments say what its payloads are: `Result<Int, E>`.
            let typeArguments = typeArguments(of: written.optionalWrapped ?? written)
            // `catch Bad.input`: an Error matched as the enum named, if it is one.
            if subject == .named("Error") {
                guard let typeName else {
                    throw TypeError(
                        "an error could be of any type: write the enum's name, as in Kind.\(name)"
                    )
                }
                guard conforms(.named(typeName), to: "Error") else {
                    throw TypeError("\(typeName) isn't an Error, so no error is one of its cases")
                }
                subject = .named(typeName)
            }
            if subject == .unknown {
                for index in (arguments ?? []).indices {
                    try checkPattern(&arguments![index].pattern, against: .unknown, binding: &bound)
                }
                pattern = .enumCase(type: typeName, name: name, arguments: arguments)
                return
            }
            guard let enumName = subject.plainName, let info = enumInfo(named: enumName) else {
                throw TypeError("a case pattern like .\(name) matches an enum, not \(type)")
            }
            if let typeName, typeName != enumName {
                throw TypeError("\(typeName).\(name) can't match a \(enumName)")
            }
            guard let payload = info.payload(of: name) else {
                throw TypeError("\(enumName) has no case '\(name)'")
            }
            guard arguments != nil else { return }
            guard arguments!.count == payload.count else {
                throw TypeError(
                    "\(enumName).\(name) has \(payload.count) associated values, not \(arguments!.count)"
                )
            }
            for index in arguments!.indices {
                try checkPattern(
                    &arguments![index].pattern,
                    against: substitute(payload[index].type, typeArguments),
                    binding: &bound
                )
            }
            pattern = .enumCase(type: typeName, name: name, arguments: arguments)
        case .expression(var expr):
            if case .binary(let op, var lower, var upper) = expr,
                op == .closedRange || op == .halfOpenRange
            {
                let boundType = type == .double ? TypeExpression.double : type
                try expect(&lower, boundType, "a range's bound")
                try expect(&upper, boundType, "a range's bound")
                pattern = .expression(.binary(op, lower, upper))
                return
            }
            let typeExpression = try typeOf(&expr, expecting: type)
            guard fits(typeExpression, type) || fits(type, typeExpression) else {
                throw TypeError("a \(typeExpression) can't match a \(type)")
            }
            pattern = .expression(expr)
        case .cast(var inner, let target):
            try checkPattern(&inner, against: target, binding: &bound)
            pattern = .cast(inner, target)
        case .isType:
            break
        case .some(var inner):
            var wrapped = TypeExpression.unknown
            if let held = type.optionalWrapped {
                wrapped = held
            } else if type != .unknown && type != .any {
                throw TypeError("'?' in a pattern matches an optional, not \(type)")
            }
            try checkPattern(&inner, against: wrapped, binding: &bound)
            pattern = .some(inner)
        case .partialRange(var lower, var upper, let closed):
            let boundType = type == .double ? TypeExpression.double : type
            if lower != nil { try expect(&lower!, boundType, "a range's bound") }
            if upper != nil { try expect(&upper!, boundType, "a range's bound") }
            pattern = .partialRange(lower: lower, upper: upper, closed: closed)
        case .tuple(var patterns):
            if case .tuple(let tuple) = type, !tuple.elements.isEmpty {
                let elements = tuple.elements
                guard elements.count == patterns.count else {
                    throw TypeError(
                        "a tuple pattern of \(patterns.count) can't match \(type), which has \(elements.count)"
                    )
                }
                for index in patterns.indices {
                    try checkPattern(
                        &patterns[index],
                        against: elements[index].type,
                        binding: &bound
                    )
                }
            } else if type == .unknown || type == .any {
                for index in patterns.indices {
                    try checkPattern(&patterns[index], against: .unknown, binding: &bound)
                }
            } else {
                throw TypeError("a tuple pattern matches a tuple, not \(type)")
            }
            pattern = .tuple(patterns)
        }
    }
}

extension TypeChecker {
    // MARK: Throwing

    /// A plain `try` covers something that throws: it has to be handled.
    func checkHandled(_ what: String) throws {
        guard let context = errorContexts.last, !context.handled else { return }
        throw TypeError("\(what) can throw, but \(context.boundary.unhandled)")
    }

    /// Something that can throw, like a call to a `throws` function: it
    /// needs a `try` covering it.
    func throwingSite(_ what: String) throws {
        throwingSites += 1
        let thrown = lastThrown
        lastThrown = nil
        thrownSeen.append(thrown)
        if let expected = errorContexts.last?.thrown, thrown != expected {
            throw TypeError(
                "\(what) throws \(thrown.map(\.description) ?? "any Error"), but this function throws only \(expected)"
            )
        }
        guard tryDepth > 0 else {
            throw TypeError("\(what) can throw, but isn't marked with 'try'")
        }
    }
}
