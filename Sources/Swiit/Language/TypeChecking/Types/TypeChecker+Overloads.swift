import Foundation

/// How well a call's arguments fit one overload, and what the call is then: what fitting cost
/// (conversions made), whether a type left unknown makes the fit uncertain, its result and whether
/// it throws, and the type parameters the arguments bound.
struct OverloadMatch {
    var cost: Int
    var uncertain: Bool
    var returns: TypeExpression
    var throwing: Bool
    var solved: [String: TypeExpression]
}

/// An overload the arguments fit, with the arguments as checked against it and how many throwing
/// calls that left pending, so the best of the overloads can be chosen and its checking kept.
struct FittingOverload {
    var signature: TypeChecker.Signature
    var cost: Int
    var uncertain: Bool
    var arguments: [Argument]
    var sites: Int
}

extension TypeChecker {
    // MARK: Overloads

    /// The candidate a call uses, by Swift's rules: of those whose labels,
    /// defaults and types fit, the one whose parameters match the arguments
    /// most exactly. A tie is ambiguous, unless an argument's type isn't
    /// known yet, when nil leaves the choice to run time.
    func resolve(
        _ candidates: [Signature],
        _ arguments: inout [Argument],
        name: String,
        bindings: [String: TypeExpression] = [:],
        expected: TypeExpression? = nil
    ) throws -> Signature? {
        var fitting: [FittingOverload] = []
        var firstError: TypeError?
        // Errors from the overloads the arguments line up with: if there's
        // one, it says what's wrong better than a list of candidates.
        var typeErrors: [TypeError] = []
        let sitesBefore = throwingSites
        for candidate in candidates {
            var attempt = arguments
            throwingSites = sitesBefore
            do {
                let matched = try match(
                    &attempt,
                    to: candidate,
                    bindings: bindings,
                    expected: expected
                )
                var resolved = candidate
                resolved.solved = matched.solved
                resolved.returns = matched.returns
                resolved.isThrowing = matched.throwing
                fitting.append(
                    FittingOverload(
                        signature: resolved,
                        cost: matched.cost,
                        uncertain: matched.uncertain,
                        arguments: attempt,
                        sites: throwingSites
                    )
                )
            } catch let error as TypeError {
                firstError = firstError ?? error
                if !error.isArity { typeErrors.append(error) }
            }
        }
        throwingSites = sitesBefore
        guard let best = fitting.map(\.cost).min() else {
            if candidates.count == 1, let firstError { throw firstError }
            if typeErrors.count == 1 { throw typeErrors[0] }
            let list = candidates.map { "  " + signatureText($0) }
            throw TypeError(
                "\(name): no overload accepts these arguments; candidates:\n"
                    + list.joined(separator: "\n")
            )
        }
        let winners = fitting.filter { $0.cost == best }
        if winners.count > 1, !winners.contains(where: \.uncertain),
            let specific = mostSpecific(winners.map(\.signature)),
            let position = winners.firstIndex(where: { $0.signature.index == specific.index })
        {
            arguments = winners[position].arguments
            throwingSites = winners[position].sites
            lastThrown = winners[position].signature.thrownType
            return winners[position].signature
        }
        if winners.count > 1 {
            if winners.contains(where: \.uncertain) { return nil }
            throw TypeError(
                "\(name): ambiguous call; these overloads all match:\n"
                    + winners.map { "  " + signatureText($0.signature) }.joined(separator: "\n")
            )
        }
        arguments = winners[0].arguments
        throwingSites = winners[0].sites
        lastThrown = winners[0].signature.thrownType
        return winners[0].signature
    }

    /// Of overloads that all fit, the one Swift prefers: the one whose parameters could be passed
    /// to each other's, when theirs could not be passed to it. `f(_: Int)` is preferred to
    /// `f<T>(_: T)`, `f<K, V>(_: [K: V])` to `f<S: Sequence>(_: S)`, and `T: P3` to `T: P1` when
    /// P3 takes in P1.
    func mostSpecific(_ candidates: [Signature]) -> Signature? {
        let best = candidates.filter { a in
            candidates.allSatisfy { b in
                a.index == b.index || isPassable(a, to: b) && !isPassable(b, to: a)
            }
        }
        // Equal in every way is no preference.
        guard best.count == 1 else { return nil }
        return best[0]
    }

    /// Whether every call `a` takes, `b` takes too: `a`'s parameters can be passed as `b`'s, with
    /// `b`'s type parameters standing for what they are given and `a`'s for any type that meets
    /// their constraints.
    private func isPassable(_ a: Signature, to b: Signature) -> Bool {
        guard a.parameters.count == b.parameters.count else { return false }
        var bindings: [String: TypeExpression] = [:]
        // Every type parameter `b` takes, its own and its type's (`init(_: T)` of a `B<T>`).
        let general = Set(b.parameters.flatMap { $0.type.parameterNames })
        for (given, wanted) in zip(a.parameters, b.parameters)
        where !isPassable(
            given.type,
            as: wanted.type,
            general: general,
            given: a.generics,
            &bindings
        ) {
            return false
        }

        // What `b`'s type parameters stand for must meet what they ask.
        for parameter in b.generics {
            guard let bound = bindings[parameter.name] else { continue }
            for constraint in parameter.constraints {
                if case .parameter(let given) = bound {
                    // One of `a`'s: what its constraints take in.
                    let have = (a.generics.first { $0.name == given.name }?.constraints ?? [])
                        .flatMap { protocolClosure($0.refinementKey) }
                    guard have.contains(constraint.refinementKey) else { return false }
                } else if !satisfies(bound, constraint) {
                    return false
                }
            }
        }
        return true
    }

    /// Whether a value of type `given` can be passed where `wanted` is, `general` being the type
    /// parameters of `wanted`'s, bound in `bindings` as they are met, and `givenGenerics` what the
    /// type parameters of `given`'s ask.
    private func isPassable(
        _ given: TypeExpression,
        as wanted: TypeExpression,
        general: Set<String>,
        given givenGenerics: [Symbol.GenericParameter],
        _ bindings: inout [String: TypeExpression]
    ) -> Bool {
        if case .parameter(let parameter) = wanted, general.contains(parameter.name) {
            if let bound = bindings[parameter.name] { return bound == given }
            bindings[parameter.name] = given
            return true
        }
        if wanted == .any { return true }
        switch (given, wanted) {
        case (.parameter(let parameter), _) where isProtocol(wanted):
            // A type its constraints make conform, and a sequence whose elements go where the
            // protocol's do: `S: Sequence` with `S.Element == Character` as a
            // `some Sequence<Character>`.
            func asked(of name: String) -> [Symbol.Constraint] {
                givenGenerics.first { $0.name == name }?.constraints ?? []
            }
            let conformed = asked(of: parameter.name).flatMap { protocolClosure($0.refinementKey) }
            guard let name = extensionKey(of: wanted), conformed.contains(name) else {
                return false
            }
            guard let element = wanted.sequenceElement else { return true }
            let elements = asked(of: "\(parameter.name).Element")
                .compactMap {
                    if case .equals(let type) = $0 { type } else { nil }
                }
            guard let given = elements.first else { return false }
            return isPassable(given, as: element, general: general, given: givenGenerics, &bindings)
        case (.parameter, _):
            // Any type at all can't go where one type is wanted.
            return given == wanted
        case (.named(let a), .named(let b)) where a.reference == b.reference:
            guard a.arguments.count == b.arguments.count else { return false }
            return zip(a.arguments, b.arguments)
                .allSatisfy {
                    isPassable($0, as: $1, general: general, given: givenGenerics, &bindings)
                }
        case (.metatype(let a), .metatype(let b)):
            return isPassable(
                a.instance,
                as: b.instance,
                general: general,
                given: givenGenerics,
                &bindings
            )
        case (.function(let a), .function(let b)):
            // Matched part by part: `(T) -> Void` goes where `(T) -> U` is wanted.
            guard a.parameters.count == b.parameters.count, a.isAsync == b.isAsync else {
                return false
            }
            return zip(a.parameters, b.parameters)
                .allSatisfy {
                    isPassable(
                        $0.type,
                        as: $1.type,
                        general: general,
                        given: givenGenerics,
                        &bindings
                    )
                }
                && isPassable(
                    a.returns,
                    as: b.returns,
                    general: general,
                    given: givenGenerics,
                    &bindings
                )
        case (.tuple(let a), .tuple(let b)):
            // Labels go where they are wanted, or where none are: `(key:value:)` as `(K, V)`.
            guard a.elements.count == b.elements.count,
                zip(a.elements, b.elements).allSatisfy({ $1.label == nil || $0.label == $1.label })
            else { return false }
            return zip(a.elements, b.elements)
                .allSatisfy {
                    isPassable(
                        $0.type,
                        as: $1.type,
                        general: general,
                        given: givenGenerics,
                        &bindings
                    )
                }
        case (_, _) where isProtocol(wanted):
            // Any type conforming to it, and a sequence whose elements go where its elements do.
            guard fits(given, wanted) else { return false }
            guard let element = wanted.sequenceElement else { return true }
            guard let given = associatedType("Element", of: given) else { return false }
            return isPassable(given, as: element, general: general, given: givenGenerics, &bindings)
        default:
            return given == wanted || !wanted.mentionsParameters && fits(given, wanted)
        }
    }

    func signatureText(_ signature: Signature) -> String {
        "\(signature.name)("
            + signature.parameters.map { "\($0.label ?? "_"): \($0.type)" }.joined(separator: ", ")
            + ")"
    }

    /// Matches `arguments` to `signature`'s parameters by Swift's rules for
    /// labels, defaults, variadics and trailing closures. The cost counts
    /// conversions (a literal Int as a Double, a value made optional, an
    /// Output as its text) and untyped parameters, which match anything. A type parameter the
    /// arguments leave open is what `expected`, what the call is used as, makes it
    /// (`let s: Stack<Int> = Stack()`).
    func match(
        _ arguments: inout [Argument],
        to signature: Signature,
        bindings initial: [String: TypeExpression],
        expected: TypeExpression? = nil
    ) throws -> OverloadMatch {
        let name = signature.name
        var cost = 0
        var uncertain = false
        var index = 0
        // Type parameters, bound as arguments show what they are, and as same-type requirements
        // say from those (`where Failure == Error`, `where S.Element == Element`).
        var bindings = initial
        solveSameTypeRequirements(of: signature, &bindings)
        // A type parameter not bound yet is a variable of this call's, which an argument binds.
        matchedCalls += 1
        let call = matchedCalls
        var argumentsThrow = false
        func take(_ parameter: Parameter) throws {
            let passed = if case .inoutArgument = arguments[index].value { true } else { false }
            if parameter.isInout && !passed {
                throw TypeError(
                    "\(name): '\(parameter.name)' is inout: pass it as &\(parameter.name)"
                )
            }
            if !parameter.isInout && passed {
                throw TypeError(
                    "\(name): '\(parameter.name)' isn't inout, so it can't be passed with &"
                )
            }
            try prepare(&arguments[index], for: parameter)
            let natural =
                hasNaturalType(arguments[index].value)
                ? try typeOf(&arguments[index].value) : nil
            let isLiteral = if case .literal = arguments[index].value { true } else { false }
            var wanted = substitute(parameter.type, bindings, unbound: .opened(call: call))
            // `Array<Int?>(repeating: nil, count: 2)`: an argument with no type of its own, for a
            // parameter the arguments have left open, takes it from what the call is used as.
            if natural == nil, wanted.mentionsHoles, let expected {
                var context = bindings
                bindResult(of: signature, to: expected, &context)
                wanted = substitute(parameter.type, context, unbound: .opened(call: call))
            }
            let written = arguments[index].value
            let actual = try typeOf(&arguments[index].value, expecting: wanted)
            guard fits(actual, wanted) else {
                var error = TypeError(
                    "\(name): '\(parameter.name)' must be \(wanted), not \(actual)"
                )
                error.spot = spot(of: written)
                throw error
            }
            unify(parameter.type, actual, &bindings)
            solveSameTypeRequirements(of: signature, &bindings)
            convert(&arguments[index].value, from: actual, to: wanted)
            try handOver(&arguments[index].value, of: actual, to: parameter, of: signature)
            if case .function(let function) = actual, function.isThrowing { argumentsThrow = true }
            // Measured against the parameter as the argument bound it: binding a type parameter
            // is no conversion.
            let (extra, isUncertain) = conversionCost(
                natural: natural,
                wanted: substitute(parameter.type, bindings, unbound: .opened(call: call)),
                actual: actual,
                isLiteral: isLiteral
            )
            cost += extra
            if isUncertain { uncertain = true }
            index += 1
        }
        for (position, parameter) in signature.parameters.enumerated() {
            let later = signature.parameters[(position + 1)...]
            let trailing =
                index == arguments.count - 1 && arguments[index].label == nil
                && parameter.label != nil
                && later.allSatisfy { $0.label != nil } && parameter.type.acceptsFunction
                && { if case .closure = arguments[index].value { true } else { false } }()
            if index < arguments.count, arguments[index].label == parameter.label || trailing {
                if parameter.variadic {
                    repeat {
                        try take(parameter)
                    } while index < arguments.count && arguments[index].label == nil
                } else {
                    try take(parameter)
                }
            } else if parameter.variadic || parameter.hasDefault {
                continue
            } else {
                let label = parameter.label.map { "'\($0):'" } ?? "#\(position + 1)"
                var error = TypeError("\(name): missing argument \(label)")
                error.isArity = true
                throw error
            }
        }
        guard index == arguments.count else {
            let extra = arguments[index].label.map { "'\($0):'" } ?? "#\(index + 1)"
            var error = TypeError("\(name): unexpected argument \(extra)")
            error.isArity = true
            throw error
        }
        if let expected { bindResult(of: signature, to: expected, &bindings) }
        try checkBindings(of: signature, bindings: bindings)
        let throwing = signature.isThrowing || signature.isRethrowing && argumentsThrow
        return OverloadMatch(
            cost: cost,
            uncertain: uncertain,
            returns: substitute(signature.returns, bindings),
            throwing: throwing,
            solved: bindings
        )
    }

    /// Binds the type parameters the arguments left open by what the call is used as: `Stack<Int>`
    /// for `Stack()` in `let s: Stack<Int> = Stack()`.
    private func bindResult(
        of signature: Signature,
        to expected: TypeExpression,
        _ bindings: inout [String: TypeExpression]
    ) {
        guard !expected.mentionsHoles else { return }
        var used = bindings
        unify(signature.returns, expected, &used)
        // `S.Element` is what the type `S` is bound to has, not what the call is used as.
        let open = used.filter { name, _ in
            bindings[name] == nil && bindings[String(name.prefix { $0 != "." })] == nil
        }
        for (name, type) in open { bindings[name] = type }
        solveSameTypeRequirements(of: signature, &bindings)
    }

    /// Binds what `signature`'s same-type requirements say from what is bound already, each side
    /// from the other, until nothing more is learned: with `Seq` bound to `[[Int]]`,
    /// `Seq.Element == Inner` binds `Inner` to `[Int]`, and then `Inner.Element == Element` binds
    /// `Element` to `Int`.
    private func solveSameTypeRequirements(
        of signature: Signature,
        _ bindings: inout [String: TypeExpression]
    ) {
        let requirements = signature.generics.flatMap { parameter in
            parameter.constraints.compactMap { constraint -> (String, TypeExpression)? in
                if case .equals(let type) = constraint { (parameter.name, type) } else { nil }
            }
        }
        // A side not bound yet is a variable of its own, which says nothing.
        matchedCalls += 1
        let unbound = Unbound.opened(call: matchedCalls)
        var learned = !requirements.isEmpty
        while learned {
            learned = false
            for (name, type) in requirements {
                let before = bindings
                let left = substitute(.parameter(.init(name)), bindings, unbound: unbound)
                let right = substitute(type, bindings, unbound: unbound)
                if !left.mentionsHoles { unify(type, left, &bindings) }
                if !right.mentionsHoles, bindings[name] == nil { bindings[name] = right }
                if bindings != before { learned = true }
            }
        }
    }

    /// What an argument needs before its type is read: an `@autoclosure` parameter's argument is
    /// made a closure, and a closure given for a result builder's is built by the builder.
    private func prepare(_ argument: inout Argument, for parameter: Parameter) throws {
        // `@autoclosure`: the argument is the closure's result, and is made a closure.
        if parameter.isAutoclosure,
            case .function(let function) = parameter.type,
            function.parameters.isEmpty
        {
            if case .closure = argument.value {
            } else {
                argument.value = .closure(
                    ClosureLiteral(
                        parameters: [],
                        body: Program(statements: [.expression(argument.value)]),
                        names: NamesUsed(in: argument.value)
                    )
                )
            }
        }
        // `@Builder content: () -> V`: a closure given for it is made by the builder.
        if let builder = parameter.resultBuilder,
            case .closure(var literal) = argument.value,
            literal.builtBy == nil
        {
            literal.body = try resultBuilt(literal.body, by: builder)
            literal.builtBy = builder
            argument.value = .closure(literal)
        }
    }

    /// What it costs for an argument of type `actual` to fill a parameter of type `wanted`, and
    /// whether the argument's own type was not known.
    private func conversionCost(
        natural: TypeExpression?,
        wanted: TypeExpression,
        actual: TypeExpression,
        isLiteral: Bool
    ) -> (cost: Int, uncertain: Bool) {
        var cost = 0
        switch (natural, wanted) {
        case (let natural?, _) where natural.isHole: break
        case (_, .any): cost += 3
        case (_, let wanted) where wanted.isHole: cost += 3
        // A literal made into another type than its own (`"x"` as a
        // Character) ranks below one taken as it is, as in Swift:
        // `String("x")` takes the String.
        case (let type?, _) where isLiteral && actual != type: cost += 2
        // A value made optional is a conversion, which binding a type parameter is not: `f<T>(_: T)`
        // takes an Int before `f<T>(_: T?)` does.
        case (_, let wanted)
        where wanted.optionalWrapped != nil && actual.optionalWrapped == nil && !actual.isHole:
            cost += 2
        // A protocol's type (`some Sequence<Character>`) is bound to the argument's type as a type
        // parameter is: no conversion.
        case (_, let wanted) where isProtocol(wanted): break
        case (let type?, let wanted) where type != wanted: cost += 1
        default:
            // A closure that doesn't throw takes the overload whose
            // parameter doesn't either, as Swift ranks them: `Task { 1 }`
            // is a `Task<Int, Never>`.
            if case .function(let given) = actual, !given.isThrowing,
                case .function(let accepted) = wanted, accepted.isThrowing
            {
                cost += 1
            }
            // A closure that gives a value takes the overload that wants one over the one that
            // drops it.
            if case .function(let given) = actual,
                case .function(let accepted) = wanted, accepted.returns == .void,
                given.returns != .void, !given.returns.isHole
            {
                cost += 1
            }
        }
        return (cost, natural?.isHole == true)
    }

    /// Whether a type is a protocol's, which any type conforming to it is: a declared protocol, or
    /// `some Sequence<E>`, the form Swiit writes Swift's sequences in.
    private func isProtocol(_ type: TypeExpression) -> Bool {
        type.sequenceElement != nil || describe(type)?.kind == .protocol
    }

    /// An argument as the parameter takes it: as `Any` takes it, with its type if its value
    /// doesn't say it, or as text `print` shows by its type.
    private func handOver(
        _ argument: inout Expr,
        of actual: TypeExpression,
        to parameter: Parameter,
        of signature: Signature
    ) throws {
        if TypeChecker.takesAsAny(parameter, of: signature),
            TypeChecker.isNotSaidByItsValues(actual)
        {
            argument = .existential(argument, actual)
        }
        if parameter.showsByType { try showByType(&argument, actual) }
    }

    /// Whether a parameter takes its argument as `Any` does: it is of a type parameter that has no
    /// constraints and that the signature names nowhere else (`String(describing:)`'s `Subject`),
    /// so all the callee knows of the argument is what the argument says of itself.
    static func takesAsAny(_ parameter: Parameter, of signature: Signature) -> Bool {
        guard case .parameter(let type) = parameter.type, !parameter.variadic,
            let generic = signature.generics.first(where: { $0.name == type.name }),
            generic.constraints.isEmpty
        else { return false }
        let named =
            signature.parameters.filter { $0.type.parameterNames.contains(type.name) }.count
        let constrains = signature.generics.contains { other in
            other.constraints.contains { constraint in
                switch constraint {
                case .conforms(to: let named), .equals(let named):
                    named.parameterNames.contains(type.name)
                }
            }
        }
        return named == 1 && !signature.returns.parameterNames.contains(type.name) && !constrains
    }

    /// `print(x)` shows an optional as Swift does, which the type says: `x as Any`'s is x's, which is
    /// what the `Any` holds.
    private func showByType(_ argument: inout Expr, _ type: TypeExpression) throws {
        var shown = type
        if case .cast(var inner, _, .upcast) = argument {
            shown = try typeOf(&inner)
        } else if case .decidedCast(var inner, _, .upcast) = argument {
            shown = try typeOf(&inner)
        }
        if TypeChecker.isShownByType(shown) { argument = .described(argument, shown) }
    }

    /// Each type parameter is bound, and what it is bound to meets what the signature asks of it.
    private func checkBindings(
        of signature: Signature,
        bindings: [String: TypeExpression]
    ) throws {
        let name = signature.name
        // Every type parameter is bound by the arguments or the context, as in Swift.
        // One left unbound is opened as a variable of its own, which is a hole.
        matchedCalls += 1
        let unbound = Unbound.opened(call: matchedCalls)
        for generic in signature.generics
        where substitute(.parameter(.init(generic.name)), bindings, unbound: unbound).mentionsHoles
        {
            throw TypeError("\(name): generic parameter '\(generic.name)' could not be inferred")
        }
        for parameter in signature.generics {
            guard let bound = bindings[parameter.name], !bound.isHole else { continue }
            // A same-type requirement is met by what the other side is bound to.
            let constraints = parameter.constraints.map { constraint in
                guard case .equals(let type) = constraint else { return constraint }
                return .equals(substitute(type, bindings, unbound: .kept))
            }
            for constraint in constraints where !satisfies(bound, constraint) {
                let wanted: String =
                    switch constraint {
                    case .conforms(let proto): proto.description
                    case .equals(let exact): exact.description
                    }
                throw TypeError(
                    "\(name) needs \(parameter.name) to be \(wanted), and \(bound) isn't"
                )
            }
        }
    }

    /// Whether an argument has a type of its own, apart from context: not a
    /// closure, a `.case`, `nil` or a collection literal, which take theirs
    /// from the parameter.
    static func hasNaturalType(_ expr: Expr) -> Bool {
        switch expr {
        case .closure, .caseLiteral, .list, .record, .tuple, .literal(.nothing), .keyPath: false
        // `c ? .green : .red` takes its type from where it goes, as its branches do.
        case .ifExpression(let node): branches(of: node).allSatisfy(hasNaturalType)
        default: true
        }
    }

    /// As `hasNaturalType(_:)`, a macro argument's placeholder being the argument's code.
    func hasNaturalType(_ expr: Expr) -> Bool {
        if case .variable(let name) = expr, let argument = macroArguments[name] {
            return Self.hasNaturalType(argument)
        }
        return Self.hasNaturalType(expr)
    }
}
