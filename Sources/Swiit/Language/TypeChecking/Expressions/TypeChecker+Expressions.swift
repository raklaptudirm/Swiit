import Foundation
import SwiftSyntax

extension TypeChecker {
    // MARK: Expressions

    /// `expr`'s type, which must fit `expected`.
    /// The expressions interpolated into a string.
    /// What is interpolated is shown as Swift shows its type's values (an
    /// optional as `Optional(5)`).
    func checkParts(_ parts: inout [StringPart]) throws {
        for index in parts.indices {
            if case .expression(var expr) = parts[index] {
                let type = try typeOf(&expr)
                if TypeChecker.isShownByType(type) { expr = .described(expr, type) }
                parts[index] = .expression(expr)
            }
        }
    }

    /// Whether showing a value of this type needs the type: one holding an
    /// optional, whose `nil` and `Optional(5)` the value alone doesn't tell, or Void's `()`.
    static func isShownByType(_ type: TypeExpression) -> Bool {
        if type.optionalWrapped != nil || type == .void { return true }
        if let element = type.arrayElement { return isShownByType(element) }
        if let (key, value) = type.dictionaryTypes {
            return isShownByType(key) || isShownByType(value)
        }
        if case .tuple(let tuple) = type {
            return tuple.elements.contains { isShownByType($0.type) }
        }
        return type.isNominal && !type.isPrimitive && type.plainName != nil
    }

    /// Whether a value of this type doesn't say all of its type when it runs: an optional's (`3`
    /// for `Optional(3)`), Void's, and a collection's or a tuple's holding one.
    static func isNotSaidByItsValues(_ type: TypeExpression) -> Bool {
        if type.optionalWrapped != nil || type == .void { return true }
        if let element = type.arrayElement { return isNotSaidByItsValues(element) }
        if let (key, value) = type.dictionaryTypes {
            return isNotSaidByItsValues(key) || isNotSaidByItsValues(value)
        }
        if case .tuple(let tuple) = type {
            return tuple.elements.contains { isNotSaidByItsValues($0.type) }
        }
        return false
    }

    func expect(_ expr: inout Expr, _ expected: TypeExpression, _ what: String) throws {
        let original = expr
        let type = try typeOf(&expr, expecting: expected)
        guard fits(type, expected) else {
            var error = TypeError("\(what) must be \(expected), not \(type)")
            error.spot = spot(of: original)
            throw error
        }
        convert(&expr, from: type, to: expected)
    }

    /// `expr`, of `actual`, made the `expected` it fits where the two hold their values apart: a
    /// tuple takes the labels wanted, as in Swift (`return t` where `(lo:, hi:)` is the result).
    func convert(_ expr: inout Expr, from actual: TypeExpression, to expected: TypeExpression) {
        // An `Any` holds the type of what it holds, which this value doesn't say.
        if expected == .any || describe(expected)?.kind == .protocol,
            TypeChecker.isNotSaidByItsValues(actual)
        {
            expr = .existential(expr, actual)
            return
        }
        guard case .tuple(let given) = actual, case .tuple(let wanted) = expected,
            given.elements.map(\.label) != wanted.elements.map(\.label)
        else { return }
        expr = .cast(expr, expected, .upcast)
    }

    /// Where an expression of the statement being checked was written, if it can be told.
    func spot(of expression: Expr) -> SourceRange? {
        spots.first { $0.expression == expression }?.range
    }

    /// `expr`'s type, given what the context expects of it (which a literal,
    /// a closure or a `.case` takes its type from); `expr` gets what the
    /// checker decided.
    func typeOf(
        _ expr: inout Expr,
        expecting expected: TypeExpression? = nil
    ) throws -> TypeExpression {
        let original = expr
        do {
            return fixingParameters(try typeOfExpression(&expr, expecting: expected))
        } catch var error as TypeError {
            // The innermost expression that was being typed is where the error is.
            if error.spot == nil { error.spot = spot(of: original) }
            throw error
        }
    }

    private func typeOfExpression(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .local(let local):
            // Given a slot after it was checked; typed as the variable it is.
            var named = Expr.variable(local.name)
            return try typeOfName(&named, expecting: expected)
        case .literal, .string, .variable, .filePath, .keyPath, .ifExpression:
            return try typeOfName(&expr, expecting: expected)
        case .attempt, .await, .childTask, .closure:
            return try typeOfEffect(&expr, expecting: expected)
        case .list, .record, .tuple:
            return try typeOfCollection(&expr, expecting: expected)
        case .call, .bridged, .member, .stored, .caseLiteral:
            return try typeOfCall(&expr, expecting: expected)
        case .unary, .binary, .index, .subscripted, .indexDefault:
            return try typeOfOperation(&expr, expecting: expected)
        case .annotated, .forceUnwrap, .optionalMember, .optionalIndex, .optionalSubscripted,
            .chosen, .extensionMethod, .chosenBySignature,
            .specialized,
            .voidValue, .described,
            .inoutArgument, .cast, .decidedCast, .decidedType, .existential:
            return try typeOfWrapper(&expr, expecting: expected)
        case .macro(let name, let arguments):
            return try typeOfMacro(&expr, name, arguments, expecting: expected)
        case .typeValue(let type, _):
            try checkNamesTypes(type)
            expr = .typeValue(type, interpreter.decidedTypeValue(type))
            return .metatype(.init(type))
        }
    }

    /// Each name a type written in an expression has names a type.
    private func checkNamesTypes(_ type: TypeExpression) throws {
        switch type {
        case .named(let named):
            guard lookup(named.reference.name) != nil else {
                throw TypeError("no type named '\(named.reference.name)'")
            }
            for argument in named.arguments { try checkNamesTypes(argument) }
        case .tuple(let tuple): for element in tuple.elements { try checkNamesTypes(element.type) }
        case .function(let function):
            for parameter in function.parameters { try checkNamesTypes(parameter.type) }
            try checkNamesTypes(function.returns)
        case .metatype(let metatype): try checkNamesTypes(metatype.instance)
        case .parameter: break
        }
    }

    /// Literals, names, and what stands for a value by itself.
    private func typeOfName(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .literal(let value):
            switch value.storage {
            case .int(let number) where expected == .double || expected == .optional(.double):
                // `let x: Double = 1`: the literal is a Double, made one now.
                expr = .literal(.double(Double(number)))
                return .double
            case .string(let text)
            where try expected.flatMap({ try textLiteral(text, as: $0) }) != nil:
                // A string literal is whatever text literal type is wanted, as in
                // Swift: a Character, a Substring, a FilePath. Made now, once.
                let (name, made) = try textLiteral(text, as: expected!)!
                expr = .literal(made)
                return .named(name)
            case .nothing:
                if let expected, expected.optionalWrapped != nil { return expected }
                // Something of any type may be nothing, as `[1, "x", nil]` is an `[Any]`'s.
                if expected == .any { return .optional(.any) }
                throw TypeError("'nil' needs a type from where it is, as in let x: Int? = nil")
            default:
                return type(of: value)
            }
        case .string(var parts):
            try checkParts(&parts)
            expr = .string(parts)
            return .string
        case .variable(let name):
            // A macro argument's placeholder: the argument's code, checked here.
            if let argument = macroArguments[name] {
                expr = argument
                return try typeOf(&expr, expecting: expected)
            }
            guard let symbol = lookup(name) else {
                // In a type's body, a name that isn't bound may be the type's own member.
                if case .variable(let selfType, _)? = lookup("self"),
                    hasMember(selfType, named: name)
                {
                    expr = .member(.variable("self"), name)
                    return try typeOf(&expr, expecting: expected)
                }
                // `S.Element`, as a call binds it (`memberType(_:_:)` writes it so).
                if name.contains("."), isInGenericContext(name) {
                    return .metatype(.init(.parameter(.init(name))))
                }
                throw TypeError("no variable named '\(name)'")
            }
            switch symbol {
            case .variable(let type, _):
                return type
            case .functions(let overloads):
                return try functionValue(name, overloads, expected: expected, expr: &expr)
            // A type's name is the type as a value, spelled as the type is everywhere (`Void` is
            // `()`).
            case .structType(let info), .enumType(let info), .protocolType(let info):
                return .metatype(TypeExpression.spelled(info.name) ?? .named(info.name))
            case .swiftType(let typeName):
                return .metatype(TypeExpression.spelled(typeName) ?? .named(typeName))
            case .asyncLet:
                // Its task's value, which waits for it (and throws what it threw).
                let value = interpreter.bridged["Task"]!.lowered
                    .firstIndex { $0.kind == .property && !$0.isStatic && $0.name == "value" }!
                expr = .bridged(
                    type: "Task",
                    member: value,
                    receiver: .variable(name),
                    arguments: []
                )
                return try typeOf(&expr)
            }
        case .filePath:
            return .string
        case .keyPath(let rootName, var path):
            let type = try keyPathType(root: rootName, &path, expected: expected)
            expr = .keyPath(root: rootName, path: path)
            return type
        case .ifExpression(var node):
            let type = try ifExpressionType(&node, expected: expected)
            expr = .ifExpression(node)
            return type
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }

    /// What changes how the rest is run: `try`, `await`, a child task, a closure.
    private func typeOfEffect(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .attempt(var inner, let kind):
            let sitesBefore = throwingSites
            tryDepth += 1
            let wanted = expected.flatMap {
                if let wrapped = ($0).optionalWrapped { wrapped } else { $0 }
            }
            let type = try typeOf(&inner, expecting: kind == .optional ? wanted : expected)
            tryDepth -= 1
            expr = .attempt(inner, kind)
            switch kind {
            case .plain:
                if throwingSites > sitesBefore { try checkHandled("this") }
                return type
            case .forced:
                throwingSites = sitesBefore  // Handled right here.
                return type
            case .optional:
                throwingSites = sitesBefore
                if type.optionalWrapped != nil { return type }
                if type == .void {
                    // Success is `()`, not nil, as in Swift.
                    expr = .attempt(.voidValue(inner), kind)
                    return .optional(.void)
                }
                return .optional(type)
            }
        case .await(var operand, let throwing):
            let sitesBefore = asyncSites
            awaitDepth += 1
            let type = try typeOf(&operand, expecting: nil)
            awaitDepth -= 1
            // `await f()`: what an `async` call gives, in an async context. An `await` with nothing
            // async in it is no more than a warning in Swift, which Swiit has none of: it gives the
            // value, and may be written anywhere.
            if asyncSites > sitesBefore { try checkAwaitAllowed() }
            expr = .await(operand, throwing: throwing)
            return type
        case .childTask(var closure):
            let (result, throwing) = try childTaskType(&closure)
            expr = .childTask(closure)
            return .named("Task", [result, .named(throwing ? "Error" : "Never")])
        case .closure(var closure):
            let type = try closureType(&closure, expecting: expected)
            expr = .closure(closure)
            return type
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }

    /// `\.size`: its root comes from the type written, or from context
    /// (`sorted(by:)` on [FileEntry] wants a KeyPath<FileEntry, V>). Where a
    /// function is wanted, it's one, as in Swift.
    func keyPathType(
        root rootName: String?,
        _ path: inout [Expr.KeyPathComponent],
        expected: TypeExpression?
    ) throws -> TypeExpression {
        var root: TypeExpression?
        if let rootName {
            guard lookup(rootName) != nil else { throw TypeError("no type named '\(rootName)'") }
            root = .named(rootName)
        } else {
            if case .function(let function)? = expected, function.parameters.count == 1 {
                root = function.parameters[0].type
            }
            if let (wanted, _) = expected?.keyPathTypes { root = wanted }
        }
        let written = "\\." + path.map(\.name).joined(separator: ".")
        if case .function(let function)? = expected, function.parameters.count != 1 {
            // A key path reads one value; it can't be a function of more.
            var error = TypeError(
                "\(written) can't be a function of \(function.parameters.count) values"
            )
            error.isArity = true
            throw error
        }
        guard var type = root, !type.isHole else {
            throw TypeError(
                "\(written) needs a type here; write its root, as in \\Type.\(path[0].name)"
            )
        }
        let start = type
        for (position, component) in path.enumerated() {
            // `@dynamicMemberLookup`: a name the type has no member for is what
            // `subscript(dynamicMember:)` gives, as in Swift.
            if let (_, chosen) = try dynamicMember(of: type, component.name) {
                type = chosen.type
                path[position] = Expr.KeyPathComponent.dynamicMember(component.name)
                    .choosing(chosen.overload)
            } else {
                type = try memberType(of: type, component.name)
                path[position] = .member(component.name)
            }
        }
        if case .function? = expected {
            return .function(parameters: [start], returns: type)
        }
        return .keyPath(start, type)
    }

    /// A function used as a value: an overloaded one is picked by the
    /// function type wanted, as in `xs.map(double)`.
    func functionValue(
        _ name: String,
        _ overloads: [Signature],
        expected: TypeExpression?,
        expr: inout Expr
    ) throws -> TypeExpression {
        if overloads.count == 1 { return functionType(overloads[0]) }
        guard let expected, case .function = expected else { throw ambiguousUse(name) }
        let matching = overloads.filter { fits(functionType($0), expected) }
        guard matching.count == 1 else { throw ambiguousUse(name) }
        expr = .chosen(expr, overload: matching[0].index)
        return functionType(matching[0])
    }

    /// An overloaded function used as a value where nothing says which overload: an error, as in
    /// Swift.
    func ambiguousUse(_ name: String) -> TypeError {
        TypeError("ambiguous use of '\(name)': say which by the type it is used as")
    }

    /// The type a value has at run time, from what it records. A value records no more than its
    /// layout, so a part it doesn't say (an empty list's element, `nil`'s wrapped value, a list's
    /// elements of different types, what an erased Swift value holds) is `Any`: Swift's casts read
    /// such a value by what it holds, as an `[Any]` that is empty is an `[Int]` to `as?`.
    func type(of value: Value) -> TypeExpression {
        switch value.storage {
        case .nothing: .optional(.any)
        case .bool: .bool
        case .int: .int
        case .double: .double
        case .string: .string
        case .character: .named("Character")
        case .substring: .named("Substring")
        case .list(let items): .list(commonType(of: items))
        case .dictionary(let dictionary):
            .dictionary(
                commonType(of: Array(dictionary.keys)),
                commonType(of: Array(dictionary.values))
            )
        case .structure(let structure):
            // A struct value is of its type, a script's or Swift's; one with none is the tuple of
            // its fields.
            structure.typeRefIfAny.map { .named($0.name) }
                ?? .tuple(
                    .init(structure.record.map { .init(label: $0.key, type: type(of: $0.value)) })
                )
        case .tuple(let tuple):
            .tuple(
                .init(
                    tuple.map {
                        .init(
                            label: Value.Record.isPosition($0.key) ? nil : $0.key,
                            type: type(of: $0.value)
                        )
                    }
                )
            )
        case .enumValue(let value): .named(value.type.name)
        case .object(let box as SwiftValue):
            if let parameters = interpreter.bridged[box.typeName]?.genericParameters,
                !parameters.isEmpty
            {
                .named(box.typeName, parameters.map { _ in .any })
            } else {
                .named(box.typeName)
            }
        // A type as a value: `Int.self`, or a type a script or the host declared.
        case .object(let type as NativeTypeName): .metatype(.named(type.name))
        case .object(let type as any DeclaredType): .metatype(.named(type.typeRef.name))
        case .object(let instance as ClassInstance): .named(instance.type.typeRef.name)
        case .object(let reference as WeakReference):
            .optional(reference.target.map { .named($0.type.typeRef.name) } ?? .any)
        // What only the run-time machinery holds (an iteration, a receiver moved out for a call).
        case .object: .any
        case .function(let function as Function): functionType(signature(function))
        case .function(let set as OverloadSet) where set.candidates.count == 1:
            functionType(signature(set.candidates[0]))
        // A key path a host made reads its members from any value; overloads have no one type.
        case .function: .any
        }
    }

    /// The one type values all have, or `Any`.
    private func commonType(of values: [Value]) -> TypeExpression {
        commonType(values.map(type(of:))) ?? .any
    }
}
