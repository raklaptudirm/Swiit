import Foundation

extension TypeChecker {
    // MARK: Closures

    func functionType(_ signature: Signature) -> TypeExpression {
        .function(
            parameters: signature.parameters.map { $0.variadic ? .list($0.type) : $0.type },
            returns: signature.returns,
            isThrowing: signature.isThrowing,
            isAsync: signature.effect == .async
        )
    }

    /// `async let`'s operation: what it gives, and whether it throws.
    func childTaskType(_ closure: inout ClosureLiteral) throws -> (TypeExpression, Bool) {
        // Its initializer is implicitly `try await`, as in Swift: what it
        // waits for and throws, reading the variable does.
        guard
            case .function(let function) = try closureType(
                &closure,
                expecting: nil,
                implicitTryAwait: true
            )
        else {
            return (.unknown, true)
        }
        return (function.returns, function.isThrowing)
    }

    /// A closure's type. Parameters without a type take the ones the context
    /// expects (`filter` expects `(Element) -> Bool`), or aren't known; its
    /// result is what the context expects, what it says, or what its
    /// `return`s give; it throws if its body can.
    func closureType(
        _ closure: inout ClosureLiteral,
        expecting expected: TypeExpression?,
        implicitTryAwait: Bool = false
    ) throws -> TypeExpression {
        // `{ () }` where a function of one value is wanted: Swift takes the value and leaves it
        // unused.
        if closure.parameters.isEmpty, case .function(let wanted)? = expected,
            !wanted.parameters.isEmpty
        {
            closure.parameters = wanted.parameters.indices.map {
                Parameter(name: "$ignored\($0)")
            }
        }
        var expectedParameters: [TypeExpression.FunctionType.Parameter]?
        var expectedResult: TypeExpression?
        if case .function(let function)? = expected,
            function.parameters.count == closure.parameters.count
        {
            expectedParameters = function.parameters
            expectedResult = function.returns
        }
        var names: [String: ScopeEntry] = [:]
        // `[weak self]`: what is taken, which is an optional if it is weak.
        for index in closure.captures.indices {
            let type = try typeOf(&closure.captures[index].value)
            names[closure.captures[index].name] = .variable(
                closure.captures[index].isWeak ? .optional(type) : type,
                mutable: false
            )
        }
        var parameterTypes: [TypeExpression.FunctionType.Parameter] = []
        for (index, parameter) in closure.parameters.enumerated() {
            let wanted = parameter.type == .any ? expectedParameters?[index] : nil
            let type = parameter.type == .any ? wanted?.type ?? .unknown : parameter.type
            // `(inout R, E) -> Void` is wanted: the closure changes its first.
            let changes = wanted?.isInout == true
            parameterTypes.append(.init(type, isInout: changes))
            if changes { closure.parameters[index].isInout = true }
            names[parameter.name] = .variable(type, mutable: changes)
        }
        let declared = closure.returnType ?? (expectedResult == .unknown ? nil : expectedResult)
        let context = ReturnContext(declared: declared == .void ? nil : declared)
        let sitesBefore = throwingSites
        let tryBefore = tryDepth
        returns.append(context)
        errorContexts.append(ErrorContext(handled: true))
        scopes.append(names)
        tryDepth = implicitTryAwait ? 1 : 0  // A `try` outside doesn't reach in.
        defer {
            returns.removeLast()
            errorContexts.removeLast()
            scopes.removeLast()
            tryDepth = tryBefore
            // Throwing is what calling it does, not making it.
            throwingSites = sitesBefore
        }

        // A closure may `await`, which makes it async, as in Swift; one that
        // waits only through the host's constructs is implicitly async.
        let (result, effects) = try withEffects(allowsAwait: true) { () throws -> TypeExpression in
            if implicitTryAwait { awaitDepth = 1 }
            if var expr = implicitReturn(closure.body) {
                let type = try typeOf(&expr, expecting: declared)
                closure.body.statements[0] = .expression(expr)
                recordTypes(of: names, in: &closure.body)
                // A closure of one expression where nothing is wanted back just
                // runs it, as in Swift: `queue.async { log(x) }`.
                if let declared, declared != .void, !fits(type, declared) {
                    throw TypeError("the closure must return \(declared), not \(type)")
                }
                return closure.returnType ?? declared ?? type
            }
            try checkBlock(&closure.body)
            return declared ?? commonType(context.seen) ?? (context.seen.isEmpty ? .void : .unknown)
        }
        return .function(
            .init(
                parameters: parameterTypes,
                returns: result,
                throwing: throwingSites > sitesBefore ? .any : .no,
                isAsync: effects.effect == .async
            )
        )
    }
}
