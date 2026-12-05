import Foundation

extension TypeChecker {
    // MARK: Operators

    func binaryExprType(
        _ op: BinaryOperator,
        _ lhs: inout Expr,
        _ rhs: inout Expr,
        expected: TypeExpression?
    ) throws -> TypeExpression {
        switch op {
        case .and, .or:
            try expect(&lhs, .bool, "'\(op.rawValue)''s left side")
            try expect(&rhs, .bool, "'\(op.rawValue)''s right side")
            return .bool
        case .coalesce:
            // `nil ?? 3`: the right side says what the left is an optional of, as in Swift.
            if case .literal(.nothing) = lhs {
                let right = try typeOf(&rhs, expecting: expected)
                _ = try typeOf(&lhs, expecting: .optional(right))
                return right
            }
            let left = try typeOf(&lhs)
            guard let wrapped = left.optionalWrapped else {
                // Never nil, so the right side is never used; Swift allows it too.
                _ = try typeOf(&rhs, expecting: left)
                return left
            }
            let right = try typeOf(&rhs, expecting: wrapped.isHole ? expected : wrapped)
            if wrapped.isHole { return right }
            if fits(right, wrapped) { return wrapped }
            if fits(right, left) { return left }
            throw TypeError("'??' needs a \(wrapped) on its right, not \(right)")
        case .equal, .notEqual:
            // A `.case` on one side takes the other side's type, and a `nil` an optional of it.
            let (left, right) = try comparedTypes(&lhs, &rhs)
            guard
                fits(left, right) || fits(right, left)
                    || bridgedOperatorType(op.rawValue, [left, right]) != nil
            else {
                throw TypeError("can't compare \(left) with \(right)")
            }
            // Anything optional compares with a `nil` literal, as in Swift.
            if case .literal(.nothing) = rhs { return .bool }
            if case .literal(.nothing) = lhs { return .bool }
            let compared = left.isHole ? right : left
            guard conforms(compared, to: "Equatable") else {
                throw TypeError(
                    "'\(op.rawValue)' needs Equatable values, and \(compared) isn't: declare it, as in struct \(compared): Equatable"
                )
            }
            return .bool
        default:
            let (left, right) = try operandTypes(&lhs, &rhs)
            return try binaryType(op, left, right)
        }
    }

    /// Both sides' types for `==` and `!=`: a `nil` on one side is an optional of the other's type,
    /// as Swift makes it to compare anything with `nil`.
    private func comparedTypes(
        _ lhs: inout Expr,
        _ rhs: inout Expr
    ) throws -> (TypeExpression, TypeExpression) {
        if case .literal(.nothing) = rhs {
            let left = try typeOf(&lhs)
            return (left, try typeOf(&rhs, expecting: optional(left)))
        }
        if case .literal(.nothing) = lhs {
            let right = try typeOf(&rhs)
            return (try typeOf(&lhs, expecting: optional(right)), right)
        }
        return try operandTypes(&lhs, &rhs)

        func optional(_ type: TypeExpression) -> TypeExpression {
            type.optionalWrapped != nil ? type : .optional(type)
        }
    }

    /// Both sides' types, letting a literal or `.case` on one side take its
    /// type from the other, as Swift does: `1 + 2.5`, `k == .file`.
    func operandTypes(
        _ lhs: inout Expr,
        _ rhs: inout Expr
    ) throws -> (TypeExpression, TypeExpression) {
        if case .caseLiteral = lhs, !TypeChecker.isContextual(rhs) {
            let right = try typeOf(&rhs)
            return (try typeOf(&lhs, expecting: right), right)
        }
        var rightFirst: TypeExpression?
        if TypeChecker.isIntegerLiteral(lhs) {
            var probe = rhs
            rightFirst = try? typeOf(&probe)
        }
        let left = try typeOf(&lhs, expecting: rightFirst)
        let right = try typeOf(&rhs, expecting: left)
        if right == .double, TypeChecker.isIntegerLiteral(lhs) { return (.double, .double) }
        return (left, right)
    }

    static func isContextual(_ expr: Expr) -> Bool {
        switch expr {
        case .caseLiteral: true
        case .ifExpression(let node): branches(of: node).contains(where: isContextual)
        default: false
        }
    }

    /// An `if` expression's branches.
    static func branches(of node: IfStatement) -> [Expr] {
        [node.then, node.otherwise].compactMap { $0.flatMap(IfStatement.branchExpression) }
    }

    static func isIntegerLiteral(_ expr: Expr) -> Bool {
        switch expr {
        case .literal(let value): value.isInt
        case .unary(.negate, let inner): isIntegerLiteral(inner)
        default: false
        }
    }

    /// What an operator a program defines gives for these operands: a static method of one of their
    /// types, or a function of that name.
    func userOperatorType(_ name: String, _ operands: [TypeExpression]) throws -> TypeExpression? {
        var candidates: [Signature] = []
        for typeName in operands.compactMap(\.plainName) {
            candidates += describe(named: typeName)?.staticMethods(named: name) ?? []
        }
        if case .functions(let overloads)? = lookup(name) { candidates += overloads }
        let fitting = candidates.filter { candidate in
            candidate.parameters.count == operands.count
                && zip(candidate.parameters, operands).allSatisfy { fits($1, $0.type) }
        }
        guard let first = fitting.first else { return nil }
        if fitting.allSatisfy({ $0.returns == first.returns }) { return first.returns }
        guard let chosen = mostSpecific(fitting) else { throw ambiguousUse(name) }
        return chosen.returns
    }

    /// What an operator gives for operands of a type parameter: one the protocols the parameter
    /// conforms to ask for or give (`AdditiveArithmetic`'s `+`), with `Self` the parameter.
    func parameterOperatorType(_ name: String, _ operands: [TypeExpression]) -> TypeExpression? {
        for operand in operands {
            guard case .parameter(let parameter) = operand, parameter.role == .declared else {
                continue
            }
            for constraint in constraints(of: parameter.name) {
                guard case .conforms(to: let wanted) = constraint, let key = wanted.plainName,
                    let candidates = describe(named: key)?.staticMethods(named: name)
                else { continue }
                for candidate in candidates where candidate.parameters.count == operands.count {
                    let bindings = ["Self": operand]
                    let fitting = zip(operands, candidate.parameters)
                        .allSatisfy {
                            fits($0, substitute($1.type, bindings))
                        }
                    if fitting { return substitute(candidate.returns, bindings) }
                }
            }
        }
        return nil
    }

    /// The type of `a op b` where an operand is of a type the program declared: through an
    /// operator it defines, or one Comparable and Equatable give.
    func declaredOperatorType(
        _ op: BinaryOperator,
        _ left: TypeExpression,
        _ right: TypeExpression
    ) throws -> TypeExpression? {
        if let type = try userOperatorType(op.rawValue, [left, right]) { return type }
        switch op {
        case .notEqual: return try userOperatorType("==", [left, right]) != nil ? .bool : nil
        case .greater, .lessEqual, .greaterEqual:
            return try userOperatorType("<", [right, left]) != nil ? .bool : nil
        default: return nil
        }
    }

    func binaryType(
        _ op: BinaryOperator,
        _ left: TypeExpression,
        _ right: TypeExpression
    ) throws -> TypeExpression {
        if left.plainName != nil, let type = try declaredOperatorType(op, left, right) {
            return type
        }
        if right.plainName != nil, let type = try declaredOperatorType(op, left, right) {
            return type
        }
        if left.isHole || right.isHole {
            switch op {
            case .less, .lessEqual, .greater, .greaterEqual: return .bool
            case .closedRange, .halfOpenRange:
                return .named(
                    op == .closedRange ? "ClosedRange" : "Range",
                    [left.isHole ? right : left]
                )
            default: return left.isHole ? right : left
            }
        }
        let fail = TypeError("'\(op.rawValue)' can't be applied to \(left) and \(right)")
        // Tuples compare element by element when their elements do.
        if case .tuple(let a) = left, case .tuple(let b) = right,
            a.elements.count == b.elements.count,
            [.less, .lessEqual, .greater, .greaterEqual].contains(op)
        {
            for (x, y) in zip(a.elements, b.elements) { _ = try binaryType(.less, x.type, y.type) }
            return .bool
        }
        // An operator a bridged type declares, for operands of it.
        if let result = bridgedOperatorType(op.rawValue, [left, right]) { return result }
        if let result = parameterOperatorType(op.rawValue, [left, right]) { return result }
        switch op {
        case .less, .lessEqual, .greater, .greaterEqual:
            guard left == right, conforms(left, to: "Comparable") else { throw fail }
            return .bool
        case .closedRange, .halfOpenRange:
            guard left == right, conforms(left, to: "Comparable") else { throw fail }
            return .named(op == .closedRange ? "ClosedRange" : "Range", [left])
        case .add:
            if left == right, left == .int || left == .double || left == .string { return left }
            if let a = left.arrayElement, let b = right.arrayElement, fits(b, a) { return left }
            throw fail
        case .subtract:
            switch (left, right) {
            case (.int, .int), (.double, .double): return left
            default: throw fail
            }
        case .multiply:
            switch (left, right) {
            case (.int, .int), (.double, .double): return left
            default: throw fail
            }
        case .divide:
            switch (left, right) {
            case (.int, .int), (.double, .double): return left
            default: throw fail
            }
        case .remainder, .bitAnd, .bitOr, .bitXor, .shiftLeft, .shiftRight, .wrapAdd, .wrapSubtract,
            .wrapMultiply,
            .maskShiftLeft, .maskShiftRight:
            guard left == .int, right == .int else { throw fail }
            return .int
        default:
            throw fail
        }
    }
}
