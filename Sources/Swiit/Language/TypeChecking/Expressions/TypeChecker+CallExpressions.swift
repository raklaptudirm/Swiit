import Foundation
import SwiftSyntax

// The type of a call: which function it means and what it gives.

extension TypeChecker {
    /// Calls, bridged members, and member access.
    func typeOfCall(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .call(var callee, var arguments):
            let type = try callType(&callee, &arguments, expected: expected)
            // A bridged member stands for the whole call.
            // (A subscript's read is a value, and what is called.)
            if case .bridged = callee, callee.subscriptPlace(in: interpreter.bridged) == nil {
                expr = callee
            } else {
                expr = .call(callee, arguments)
            }
            return type
        case .bridged(let typeName, let index, var receiver, var arguments):
            // Made by the checker, and typed again when what holds it is (an
            // operator's overloads, each tried): the same type, the same effects.
            guard let member = interpreter.bridged[typeName]?.lowered[index] else {
                preconditionFailure("the checker made a call to a member \(typeName) doesn't have")
            }
            var bindings: [String: TypeExpression] = [:]
            if var base = receiver {
                // `async let x`'s reads: `x` itself is the task.
                if case .variable(let name) = base, case .asyncLet(let task)? = lookup(name) {
                    bindings = bridged(task)?.1 ?? [:]
                } else {
                    bindings = bridged(try typeOf(&base))?.1 ?? [:]
                    receiver = base
                }
            }
            var type = substitute(member.returns, bindings)
            var throwing = member.isThrowing
            if member.kind != .property {
                let signature = Signature(
                    name: member.name,
                    parameters: member.parameters,
                    returns: member.returns,
                    isThrowing: member.isThrowing,
                    isRethrowing: member.isRethrowing,
                    generics: member.generics
                )
                let matched = try match(
                    &arguments,
                    to: signature,
                    bindings: bindings,
                    expected: expected
                )
                (type, throwing) = (matched.returns, matched.throwing)
            }
            try bridgedEffects(member, bindings: bindings, throwing: throwing, "'\(member.name)'")
            expr = .bridged(type: typeName, member: index, receiver: receiver, arguments: arguments)
            return type
        case .member(var base, let name):
            // `Int.max`: a static member of a Swift type.
            if case .variable(let typeName) = base, case .swiftType? = lookup(typeName) {
                return try swiftStaticMember(typeName, name, &expr)
            }
            if !TypeChecker.namesSomething(base, in: self) {
                let baseType = try typeOf(&base)
                // Swift's own members, on the values that are Swift types.
                if let (bridgedType, bindings) = bridged(baseType),
                    let (type, bridgedExpr) = try bridgedProperty(
                        bridgedType.name,
                        receiver: base,
                        bindings: bindings,
                        name
                    )
                {
                    expr = bridgedExpr
                    return type
                }
                try actorSite(baseType, base, name)
                if let (arguments, chosen) = try dynamicMember(of: baseType, name) {
                    expr = Expr.subscripted(base, arguments).choosing(chosen.overload)
                    return chosen.type
                }
                let type = try memberType(of: baseType, name)
                expr = TypeChecker.member(base, name, of: type)
                return type
            }
            let type = try memberType(&base, name)
            expr = TypeChecker.member(base, name, of: type)
            return type
        case .caseLiteral(let name, var arguments):
            // `.none` and `.some(x)`, where an optional is wanted. An optional is not an enum at
            // run time: nil is `.nothing` and a present value is itself, so these two cases are
            // rewritten here to that representation (and in `checkPattern`, for patterns), not
            // declared like an enum's.
            if let wrapped = expected?.optionalWrapped {
                if name == "none", arguments == nil {
                    expr = .literal(.nothing)
                    return .optional(wrapped)
                }
                if name == "some", var payload = arguments, payload.count == 1 {
                    try expect(&payload[0].value, wrapped, "the wrapped value")
                    expr = .call(.variable(InternalName.some), payload)
                    return .optional(wrapped)
                }
            }
            // `.milliseconds(5)` where a Duration is wanted: a static member of the type, which
            // Swift's implicit member expression reaches as `Duration.milliseconds(5)`.
            if let owner = staticMemberOwner(expected) {
                return try typeOfStaticMember(owner, name, arguments, &expr, expecting: expected)
            }
            let type = try caseType(name, &arguments, expected: expected)
            // Written out with its enum, so running it needs no context.
            if let enumName = type.swiftType?.name, enumInfo(named: enumName) != nil {
                let member = Expr.member(.variable(enumName), name)
                expr = arguments.map { .call(member, $0) } ?? member
            } else {
                expr = .caseLiteral(name, arguments)
            }
            return type
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }
}

extension TypeChecker {
    /// The name of the struct, class or Swift type that `expected` is, when a leading-dot
    /// expression of it names a static member and not an enum's case.
    func staticMemberOwner(_ expected: TypeExpression?) -> String? {
        var wanted = expected
        if let wrapped = wanted?.optionalWrapped { wanted = wrapped }
        guard let name = wanted?.swiftType?.name else { return nil }
        switch lookup(name) {
        case .structType?, .swiftType?: return name
        default: return nil
        }
    }

    /// `.milliseconds(5)` written as `Duration.milliseconds(5)`, which is checked as written.
    func typeOfStaticMember(
        _ owner: String,
        _ name: String,
        _ arguments: [Argument]?,
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        let member = Expr.member(.variable(owner), name)
        var written = arguments.map { Expr.call(member, $0) } ?? member
        let type = try typeOf(&written, expecting: expected)
        expr = written
        return type
    }

    /// `Int.max`, or a static property an extension adds: the type of `name` on the Swift type
    /// named, with `expr` made the bridged member if it is one.
    func swiftStaticMember(
        _ typeName: String,
        _ name: String,
        _ expr: inout Expr
    ) throws -> TypeExpression {
        if case .property(let property)? = describe(named: typeName)?.staticMember(name) {
            return property.type
        }
        guard
            let (type, bridged) = try bridgedProperty(typeName, receiver: nil, bindings: [:], name)
        else {
            throw TypeError("\(typeName) has no member '\(name)'")
        }
        expr = bridged
        return type
    }
}

extension TypeChecker {
    /// `base.name`, which is of `type`. `S.Element`, a type parameter's associated type, is
    /// written as the name a call binds it to (`associatedTypeArguments`), as `S` is.
    static func member(_ base: Expr, _ name: String, of type: TypeExpression) -> Expr {
        if case .metatype(let metatype) = type, case .parameter(let parameter) = metatype.instance,
            parameter.role == .declared, case .variable(let root) = base,
            parameter.name == root + "." + name
        {
            return .variable(parameter.name)
        }
        return .member(base, name)
    }
}
