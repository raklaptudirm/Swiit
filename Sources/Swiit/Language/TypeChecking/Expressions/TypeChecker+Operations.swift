import Foundation
import SwiftSyntax

// The types of operators and of the wrappers around an expression: `try`, `await`, optional chaining.

extension TypeChecker {
    /// Operators and indexing.
    func typeOfOperation(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .unary(let op, var operand):
            let type = try typeOf(&operand, expecting: op == .not ? .bool : expected)
            expr = .unary(op, operand)
            switch (op, type) {
            case (.not, .bool): return .bool
            case (.negate, .int), (.negate, .double): return type
            case (.bitNot, .int): return .int
            case (.not, _) where type.isHole: return .bool
            case (.negate, _) where type.isHole: return type
            case (.bitNot, _) where type.isHole: return .int
            default:
                if type.plainName != nil,
                    let result = try userOperatorType("prefix " + op.rawValue, [type])
                {
                    return result
                }
                if op == .negate, let result = bridgedOperatorType(op.rawValue, [type]) {
                    return result
                }
                if op == .negate, let result = parameterOperatorType(op.rawValue, [type]) {
                    return result
                }
                throw TypeError("'\(op.rawValue)' can't be applied to \(type)")
            }
        case .binary(let op, var lhs, var rhs):
            let type = try binaryExprType(op, &lhs, &rhs, expected: expected)
            expr = .binary(op, lhs, rhs)
            return type
        case .index(var base, var index):
            let baseType = try typeOf(&base)
            var written = [Argument(value: index)]
            if let found = try extensionSubscript(on: baseType, &written) {
                expr = Expr.subscripted(base, written).choosing(found.overload)
                return found.type
            }
            if let found = try structIndex(of: baseType, &index) {
                expr = Expr.index(base, index).choosing(found.overload)
                return found.type
            }
            // A subscript a bridged type declares is a member named `subscript`, chosen by the
            // index as an overload is (a String's, by String.Index); a list's and a
            // dictionary's are the interpreter's own.
            if let (bridgedType, bindings) = bridged(baseType),
                bridgedType.lowered.contains(where: { $0.kind == .method && $0.name == "subscript" }
                )
            {
                var arguments = [Argument(value: index)]
                do {
                    let (type, bridgedExpr) = try bridgedCall(
                        bridgedType.name,
                        kind: .method,
                        isStatic: false,
                        receiver: base,
                        bindings: bindings,
                        name: "subscript",
                        &arguments
                    )
                    expr = bridgedExpr
                    return type
                } catch {
                    // A String has a message of its own for an index that is not a position.
                    if baseType == .string { _ = try indexType(of: baseType, &index) }
                    throw error
                }
            }
            let type = try indexType(of: baseType, &index)
            expr = .index(base, index)
            return type
        case .subscripted(var base, var arguments):
            let baseType = try typeOf(&base)
            if let found = try extensionSubscript(on: baseType, &arguments) {
                expr = Expr.subscripted(base, arguments).choosing(found.overload)
                return found.type
            }
            guard let structName = erasedName(baseType), let info = structInfo(named: structName)
            else {
                throw TypeError("\(baseType) can't be indexed by several values")
            }
            let found = try structSubscript(info, of: baseType, &arguments)
            expr = Expr.subscripted(base, arguments).choosing(found.overload)
            return found.type
        case .indexDefault(var base, var key, var fallback):
            let baseType = try typeOf(&base)
            guard let (keyType, typeExpression) = baseType.dictionaryTypes else {
                throw TypeError("'default:' goes with a dictionary's key, not \(baseType)'s index")
            }
            try expect(&key, keyType, "the key")
            try expect(&fallback, typeExpression, "the default")
            expr = .indexDefault(base, key, fallback)
            return typeExpression
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }

    /// What the checker chose when it checked it before: an overload, or a method an extension
    /// adds. Checked again, the choice is kept.
    private func typeOfChoice(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .chosen(var inner, let overload):
            let type = try typeOf(&inner, expecting: expected)
            // A subscript checked again names its overload itself.
            if case .chosen = inner {
                expr = inner
            } else {
                expr = .chosen(inner, overload: overload)
            }
            return type
        case .extensionMethod(var inner, let owner, let overload):
            let type = try typeOf(&inner, expecting: expected)
            expr = .extensionMethod(inner, owner: owner, overload: overload)
            return type
        case .chosenBySignature(var inner, let key):
            let type = try typeOf(&inner, expecting: expected)
            expr = .chosenBySignature(inner, signatureKey: key)
            return type
        default:
            preconditionFailure("typeOfWrapper sent this to the wrong place")
        }
    }

    /// An expression around another: an annotation, an unwrap, a cast, what the checker added.
    func typeOfWrapper(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .annotated(var inner, let type):
            let checked = try typeOfAnnotated(&inner, type)
            expr = .annotated(inner, type)
            return checked
        // Typed again: the call it holds decides it again.
        case .decidedType(var inner, _), .existential(var inner, _):
            let type = try typeOf(&inner, expecting: expected)
            expr = inner
            return type
        case .forceUnwrap(var inner):
            let type = try typeOf(&inner)
            expr = .forceUnwrap(inner)
            if let wrapped = type.optionalWrapped { return wrapped }
            if type.isHole { return type }
            throw TypeError("'!' unwraps an optional, but this is \(type)")
        case .optionalMember(var base, let name):
            let wrapped = try optionalBase(&base)
            if let (bridgedType, bindings) = bridged(wrapped),
                let (type, bridgedExpr) = try bridgedProperty(
                    bridgedType.name,
                    receiver: base,
                    bindings: bindings,
                    name
                )
            {
                expr = bridgedExpr
                if type.optionalWrapped != nil { return type }
                return .optional(type)
            }
            if let (arguments, chosen) = try dynamicMember(of: wrapped, name) {
                let type = chosen.type
                expr = Expr.optionalSubscripted(base, arguments).choosing(chosen.overload)
                if type.optionalWrapped != nil { return type }
                return type.isHole ? type : .optional(type)
            }
            expr = .optionalMember(base, name)
            let member = try memberType(of: wrapped, name)
            if member.optionalWrapped != nil { return member }
            return member.isHole ? member : .optional(member)
        case .optionalSubscripted(var base, var arguments):
            let wrapped = try optionalBase(&base)
            guard let structName = erasedName(wrapped), let info = structInfo(named: structName)
            else {
                throw TypeError("\(wrapped) can't be indexed by several values")
            }
            let found = try structSubscript(info, of: wrapped, &arguments)
            let element = found.type
            expr = Expr.optionalSubscripted(base, arguments).choosing(found.overload)
            if element.optionalWrapped != nil { return element }
            return element.isHole ? element : .optional(element)
        case .optionalIndex(var base, var index):
            let wrapped = try optionalBase(&base)
            // Typed as `base![index]` would be, then made optional.
            let found = try structIndex(of: wrapped, &index)
            let element = try found?.type ?? indexType(of: wrapped, &index)
            expr = Expr.optionalIndex(base, index).choosing(found?.overload)
            if element.optionalWrapped != nil { return element }
            return element.isHole ? element : .optional(element)
        case .chosen, .extensionMethod, .chosenBySignature:
            return try typeOfChoice(&expr, expecting: expected)
        case .specialized(var inner, let arguments):
            let type = try typeOf(&inner, expecting: expected)
            expr = .specialized(inner, arguments)
            return type
        case .voidValue(var inner):
            _ = try typeOf(&inner)
            expr = .voidValue(inner)
            return .void
        case .described(var inner, let type):
            _ = try typeOf(&inner)
            expr = .described(inner, type)
            return .string
        case .inoutArgument(var inner):
            let type = try typeOf(&inner, expecting: expected)
            try checkPassable(inner)
            expr = .inoutArgument(inner)
            return type
        case .cast(var inner, let type, let kind), .decidedCast(var inner, let type, let kind):
            let actual = try typeOf(&inner, expecting: kind == .upcast ? type : nil)
            // A value of the type already: nothing to ask when it runs. An optional of it is left
            // to `conform`, which says what `as?` makes of a nil.
            let decided = actual == type && !type.mentionsHoles && type.optionalWrapped == nil
            if kind == .upcast, fits(actual, type) { convert(&inner, from: actual, to: type) }
            expr = decided ? .decidedCast(inner, type, kind) : .cast(inner, type, kind)
            switch kind {
            case .upcast:
                guard fits(actual, type) else {
                    throw TypeError(
                        "'as' can't make a \(actual) a \(type); 'as?' or 'as!' check it when it runs"
                    )
                }
                return type
            case .conditional:
                if type.optionalWrapped != nil { return type }
                return .optional(type)
            case .forced:
                return type
            case .check:
                return .bool
            }
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }

    /// `value: Type`, as a declaration writes it: the value, made the type it fits.
    func typeOfAnnotated(_ inner: inout Expr, _ type: TypeExpression) throws -> TypeExpression {
        let written = inner
        let actual = try typeOf(&inner, expecting: type)
        guard fits(actual, type) else {
            var error = TypeError("the value must be \(type), not \(actual)")
            error.spot = spot(of: written)
            throw error
        }
        convert(&inner, from: actual, to: type)
        // `let s: Set = [1, 2]`: a generic type written without its arguments takes them from the
        // value.
        if let name = type.plainName, actual.genericParts?.name == name { return actual }
        return type
    }

    /// What `x` in `x?.name` is when it isn't nil.
    func optionalBase(_ base: inout Expr) throws -> TypeExpression {
        let type = try typeOf(&base)
        if let wrapped = type.optionalWrapped { return wrapped }
        if type.isHole { return type }
        throw TypeError("'?.' is for optionals; \(type) isn't one: use '.'")
    }
}
