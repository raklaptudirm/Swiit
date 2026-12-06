import Foundation

extension TypeChecker {
    // MARK: Calls

    func callType(
        _ callee: inout Expr,
        _ arguments: inout [Argument],
        expected: TypeExpression?
    ) throws -> TypeExpression {
        if let result = try typeOfChosenCall(&callee, &arguments, expected: expected) {
            return result
        }

        if case .variable(let name) = callee, let symbol = lookup(name),
            let result = try typeOfNamedCall(name, symbol, &callee, &arguments, expected: expected)
        {
            return result
        }

        if let result = try typeOfStaticCall(&callee, &arguments) {
            return result
        }

        // `x?.f()`: the method's result, or nil.
        if case .optionalMember(var baseExpr, let name) = callee {
            let wrapped = try optionalBase(&baseExpr)
            var member = Expr.member(.annotated(.literal(.nothing), .optional(wrapped)), name)
            let result = try methodCallType(wrapped, baseExpr: baseExpr, name, &member, &arguments)

            // A bridged method on nil is nil (runBridged checks).
            if case .bridged = member {
                callee = member
            } else {
                callee = .optionalMember(baseExpr, name)
            }
            if result.optionalWrapped != nil { return result }
            return result.isHole || result == .void ? result : .optional(result)
        }

        if case .member(var baseExpr, let name) = callee {
            // `Result.failed(code: 2)`: a case with associated values.
            if case .variable(let typeName) = baseExpr, case .enumType(let info)? = lookup(typeName)
            {
                var payload: [Argument]? = arguments
                var wanted = TypeExpression.named(info.name)
                if expected?.genericParts?.name == info.name { wanted = expected! }
                let type = try caseType(name, &payload, expected: wanted)
                arguments = payload ?? []
                return type
            }

            let base = try typeOf(&baseExpr)
            callee = .member(baseExpr, name)
            try actorSite(base, baseExpr, name)
            return try methodCallType(base, baseExpr: baseExpr, name, &callee, &arguments)
        }

        // In a type's body, a call to a name that isn't bound may be to the type's own method.
        if case .variable(let name) = callee, lookup(name) == nil,
            case .variable(let selfType, _)? = lookup("self"),
            hasMember(selfType, named: name)
        {
            callee = .member(.variable("self"), name)
            return try callType(&callee, &arguments, expected: expected)
        }

        // `ls()` with no `ls`: a function that isn't there, not a variable.
        if case .variable(let name) = callee, lookup(name) == nil {
            throw TypeError("no function named '\(name)'")
        }

        let type = try typeOf(&callee)

        // `f(x)` where f's type has `callAsFunction`: that method is called.
        if let typeName = erasedName(type), let info = structInfo(named: typeName),
            info.declared.methods["callAsFunction"] != nil
        {
            var method = Expr.member(callee, "callAsFunction")
            let result = try callType(&method, &arguments, expected: expected)
            callee = method
            return result
        }

        if case .variable(let name) = callee { return try apply(type, &arguments, name: name) }
        return try apply(type, &arguments, name: "the function")
    }

    /// A call typed before, which named the overload it chose (an argument is typed more than
    /// once, by each candidate of the call it is in): typed again as that one, so what choosing it
    /// asks of the call (an `await`, a `try`) is asked again. Any other call chosen before (a type's
    /// initializer, a static method) is chosen again as it was the first time. Nil for any other
    /// call.
    private func typeOfChosenCall(
        _ callee: inout Expr,
        _ arguments: inout [Argument],
        expected: TypeExpression?
    ) throws -> TypeExpression? {
        // Checked again: the method is found again.
        if case .extensionMethod(let inner, _, _) = callee {
            callee = inner
            return nil
        }
        if case .chosenBySignature(let inner, _) = callee {
            callee = inner
            return nil
        }
        var written = callee
        var types: [TypeArgument]?
        if case .specialized(let inner, let given) = written {
            written = inner
            types = given
        }

        // A call of the one function of a name: solved again, as the first time.
        guard case .chosen(let inner, let overload) = written else {
            callee = written
            return nil
        }
        guard case .variable(let name) = inner, case .functions(let overloads)? = lookup(name)
        else {
            if types == nil { callee = inner }
            return nil
        }
        let narrowed = overloads.filter { $0.index == overload }
        if narrowed.isEmpty { return nil }

        var plain = inner
        let result = try call(narrowed, callee: &plain, &arguments, name: name, expected: expected)
        if case .specialized(let named, let solved) = plain {
            callee = .specialized(.chosen(named, overload: overload), solved)
        } else if let types {
            callee = .specialized(.chosen(plain, overload: overload), types)
        } else {
            callee = .chosen(plain, overload: overload)
        }
        return result
    }

    /// `Point(x: 1)`, `Level(rawValue: 2)`, `f(x)`: a call to a name the scope binds. Nil when the
    /// name is bound to something a call does not go through.
    private func typeOfNamedCall(
        _ name: String,
        _ symbol: ScopeEntry,
        _ callee: inout Expr,
        _ arguments: inout [Argument],
        expected: TypeExpression?
    ) throws -> TypeExpression? {
        switch symbol {
        case .structType:
            // What an extension adds goes after the type's own.
            guard let description = describe(named: name) else { return nil }
            let chosen = try resolve(
                description.initializers,
                &arguments,
                name: name,
                expected: expected
            )
            if let chosen, description.initializers.count > 1, description.names(chosen) {
                callee = .chosen(callee, overload: chosen.index)
            }
            if let chosen, chosen.isThrowing { try throwingSite("\(name).init") }
            if let chosen { try effectSite(chosen.effect, "\(name).init") }
            return chosen?.returns ?? .named(name)

        case .enumType(let info):
            // What an extension adds goes after the type's own.
            return try typeOfEnumConstruction(
                describe(named: name) ?? info,
                &callee,
                &arguments,
                expected: expected
            )

        case .functions(let overloads):
            return try call(overloads, callee: &callee, &arguments, name: name, expected: expected)

        case .swiftType(let typeName):
            // `String(sub)`: an initializer.
            let (type, bridgedExpr) = try bridgedCall(
                typeName,
                kind: .initializer,
                isStatic: true,
                receiver: nil,
                bindings: [:],
                name: "init",
                &arguments,
                expected: expected
            )
            callee = bridgedExpr
            return type

        default:
            return nil
        }
    }

    /// `Level(rawValue: 2)`, or an `init` the enum declares.
    private func typeOfEnumConstruction(
        _ info: TypeProfile,
        _ callee: inout Expr,
        _ arguments: inout [Argument],
        expected: TypeExpression?
    ) throws -> TypeExpression {
        let name = info.name

        if !info.initializers.isEmpty,
            !(arguments.count == 1 && arguments[0].label == "rawValue")
        {
            let initializers = info.initializers
            let chosen = try resolve(initializers, &arguments, name: name, expected: expected)
            if let chosen, initializers.count > 1 {
                callee = .chosen(callee, overload: chosen.index)
            }
            if let chosen, chosen.isThrowing { try throwingSite("\(name).init") }
            return chosen?.returns ?? .named(name)
        }

        guard arguments.count == 1, arguments[0].label == "rawValue" else {
            throw TypeError("\(name) is made from a raw value: \(name)(rawValue: …)")
        }
        guard let rawType = info.rawType else {
            throw TypeError("\(name) has no raw values")
        }
        try expect(&arguments[0].value, rawType, "the raw value")
        return .optional(.named(name))
    }

    /// `Int.make()`, `Point.make(1)`, `Level.make()`: a static method of a type, its own or one
    /// an extension adds. Nil when the callee is not one.
    private func typeOfStaticCall(
        _ callee: inout Expr,
        _ arguments: inout [Argument]
    ) throws -> TypeExpression? {
        guard case .member(.variable(let typeName), let name) = callee,
            let symbol = lookup(typeName)
        else {
            return nil
        }

        if case .swiftType = symbol {
            // A static method an extension adds to a type of Swift's.
            if case .methods(let methods, _)? = describe(named: typeName)?.staticMember(name) {
                return try callMember(methods, name, callee: &callee, &arguments)
            }

            let (type, bridgedExpr) = try bridgedCall(
                typeName,
                kind: .method,
                isStatic: true,
                receiver: nil,
                bindings: [:],
                name: name,
                &arguments
            )
            callee = bridgedExpr
            return type
        }

        let isDeclaredType: Bool
        switch symbol {
        case .structType, .enumType: isDeclaredType = true
        default: isDeclaredType = false
        }
        guard isDeclaredType,
            case .methods(let methods, _)? = describe(named: typeName)?.staticMember(name)
        else {
            return nil
        }
        return try callMember(methods, name, callee: &callee, &arguments)
    }

    /// What a call binds the associated types of the type parameters a body names to: `S.Element`
    /// is `Int` where `S` is `[Int]`, for a body that names it as a type (`S.Element.zero`).
    private func associatedTypeArguments(
        of signature: Signature,
        _ solved: [String: TypeExpression]
    ) -> [TypeArgument] {
        var found: [TypeArgument] = []
        for parameter in signature.generics
        where signature.typeParameters.contains(parameter.name) {
            guard let bound = solved[parameter.name], !bound.isHole else { continue }
            for case .conforms(to: let wanted) in parameter.constraints {
                guard let key = wanted.plainName else { continue }
                let closure = protocolClosure(key).compactMap(protocolInfo(named:))
                for name in closure.flatMap(\.associatedTypes) {
                    let path = parameter.name + "." + name
                    guard !found.contains(where: { $0.name == path }),
                        let type = associatedType(name, of: bound), !type.isHole
                    else { continue }
                    found.append(TypeArgument(name: path, type: type, decided: decided(type)))
                }
            }
        }
        return found
    }

    /// A call to a named function: the overload is chosen here.
    func call(
        _ overloads: [Signature],
        callee: inout Expr,
        _ arguments: inout [Argument],
        name: String,
        expected: TypeExpression? = nil
    ) throws -> TypeExpression {
        calledByName(name)
        guard let chosen = try resolve(overloads, &arguments, name: name, expected: expected)
        else {
            // Which one isn't known until it runs (an argument isn't typed yet).
            return try commonReturn(overloads, name: name)
        }
        if overloads.count > 1 { callee = .chosen(callee, overload: chosen.index) }
        // A body that names its type parameters is told what they are here, what the call is used
        // as included (`let a: A = make()`).
        let solved = chosen.solved
        let returns = chosen.returns
        let types =
            chosen.typeParameters.sorted()
            .compactMap { parameter in
                solved[parameter]
                    .flatMap { type in
                        type.isHole
                            ? nil
                            : TypeArgument(name: parameter, type: type, decided: decided(type))
                    }
            }
            + associatedTypeArguments(of: chosen, solved)
        if !types.isEmpty { callee = .specialized(callee, types) }
        // What the callee is told of a type parameter of this body is what this body is told.
        typeParametersAskedFor.formUnion(types.flatMap(\.type.parameterNames))
        if chosen.isThrowing { try throwingSite("'\(name)'") }
        try effectSite(chosen.effect, "'\(name)'")
        // An optional chain's result is an optional, whatever the last link gives (`o?.a` of an
        // `Int?` is an `Int?`).
        if chosen.flattensResult, let inner = chosen.returns.optionalWrapped?.optionalWrapped {
            return .optional(inner)
        }
        return returns
    }

    /// How a call names the method the checker chose among several of its name, for the run time to
    /// call that one.
    enum Narrowing {
        /// By its position among the receiver's type's methods of the name: a value type's own.
        case byPosition
        /// By its signature: a class's, which a subclass's override keeps.
        case bySignature
        /// Not at all: a protocol's, which each type meets its own way.
        case none
    }

    /// A call to one of a member's overloads: the one the arguments fit, what choosing it asks of
    /// the call (naming it to the interpreter when it has several, a change of the receiver, a
    /// `try`, an `await`), and what it gives back.
    func callMember(
        _ methods: [Signature],
        _ name: String,
        bindings: [String: TypeExpression] = [:],
        callee: inout Expr,
        _ arguments: inout [Argument],
        narrowing: Narrowing = .byPosition,
        mutating receiver: Expr? = nil
    ) throws -> TypeExpression {
        guard let chosen = try resolve(methods, &arguments, name: name, bindings: bindings) else {
            return try commonReturn(methods, name: name)
        }
        if case .extension(let owner, let overload) = chosen.declarer {
            callee = .extensionMethod(callee, owner: owner, overload: overload)
        } else if methods.count > 1 {
            switch narrowing {
            case .byPosition: callee = .chosen(callee, overload: chosen.index)
            case .bySignature:
                callee = .chosenBySignature(
                    callee,
                    signatureKey: Function.signatureKey(
                        of: chosen.parameters,
                        generics: chosen.generics
                    )
                )
            case .none: break
            }
        }
        if let receiver, chosen.isMutating { try checkMutable(receiver, method: name) }
        if chosen.isThrowing { try throwingSite("'\(name)'") }
        try effectSite(chosen.effect, "'\(name)'")
        return chosen.returns
    }

    /// What overloads that could each be the one called give, when they all give the same.
    func commonReturn(_ overloads: [Signature], name: String) throws -> TypeExpression {
        guard overloads.allSatisfy({ $0.returns == overloads[0].returns }) else {
            throw ambiguousUse(name)
        }
        return overloads[0].returns
    }

    /// `base.name(arguments)` for a receiver of type `base`; `baseExpr` is
    /// where it came from, if it can be changed by a mutating method.
    func methodCallType(
        _ written: TypeExpression,
        baseExpr: Expr?,
        _ name: String,
        _ callee: inout Expr,
        _ arguments: inout [Argument]
    ) throws -> TypeExpression {
        let base = erased(written)
        // `t.init()`, `t.make()` for a type held in a value (`T.Type`).
        if case .metatype(let made) = base {
            return try typeCallType(made.instance, name, &arguments)
        }
        // `self.init(x: 1)` in an initializer: another initializer makes the value.
        if name == "init", let structName = erasedName(base), structInfo(named: structName) != nil,
            let description = describe(base),
            lookup(InternalName.initializing) != nil
        {
            let candidates = description.initializers
            guard let chosen = try resolve(candidates, &arguments, name: "init") else {
                return .void
            }
            if candidates.count > 1, description.names(chosen) {
                callee = .chosen(callee, overload: chosen.index)
            }
            if chosen.isThrowing { try throwingSite("init") }
            return .void
        }
        // A method the type declares, a requirement of a protocol or the default an extension of it
        // gives, or one an extension adds to any type (`self` is the receiver, and a collection's
        // items are known).
        // A value of a type parameter has the methods its constraints ask for.
        var describedError: TypeError?
        if let description = describedTypes(of: base)
            .first(where: {
                if case .methods? = $0.instanceMember(name) { true } else { false }
            }),
            case .methods(let methods, let origin)? = description.instanceMember(name)
        {
            // A class's method is shared by every reference and a protocol's is any type's: no
            // overload set of a value type's own to name one of, and no value to change. A class's
            // is named by its signature, which an override in a subclass keeps.
            let isClassMethod = origin == .declaration && description.isClass
            let ofAValue = !(description.kind == .protocol || isClassMethod)
            let narrowing: Narrowing =
                ofAValue ? .byPosition : isClassMethod ? .bySignature : .none
            var bindings = memberBindings(of: written)
            if description.kind == .protocol {
                bindings.merge(protocolBindings(of: base, description)) { own, _ in own }
            }
            var attempt = arguments
            var attemptCallee = callee
            do {
                let result = try callMember(
                    methods,
                    name,
                    bindings: bindings,
                    callee: &attemptCallee,
                    &attempt,
                    narrowing: narrowing,
                    mutating: ofAValue ? baseExpr : nil
                )
                arguments = attempt
                callee = attemptCallee
                return description.kind == .protocol ? substitute(result, bindings) : result
            } catch let error as TypeError where description.kind == .protocol {
                // What Swift's protocol says may not be all a sequence has: the prelude's methods
                // come next.
                describedError = error
            }
        }
        // Swift's own methods first; then what the prelude adds for sequences,
        // like `sorted(by: \.size)`.
        var bridgedError: TypeError?
        if let (bridgedType, bindings) = bridged(base),
            bridgedType.lowered.contains(where: {
                $0.kind == .method && !$0.isStatic && $0.name == name
            })
        {
            var attempt = arguments
            do {
                let (type, bridgedExpr) = try bridgedCall(
                    bridgedType.name,
                    kind: .method,
                    isStatic: false,
                    receiver: baseExpr,
                    bindings: bindings,
                    name: name,
                    &attempt
                )
                arguments = attempt
                callee = bridgedExpr
                return type
            } catch let error as TypeError {
                bridgedError = error
            }
        }
        do {
            if let sequenceResult = try sequenceMethodType(name, on: base, &callee, &arguments) {
                return sequenceResult
            }
        } catch let error as TypeError {
            throw TypeChecker.preferred(prelude: error, swift: bridgedError)
        }
        if let error = bridgedError ?? describedError { throw error }
        let member = try memberType(of: base, name)
        return try apply(member, &arguments, name: name)
    }

    /// What a member of the protocol `description` says for `Self` and the associated types of the
    /// protocols it takes in, called on a value of `base`: for a type parameter `S`, `S` and
    /// `S.Element`; for a concrete type, what it has for them.
    func protocolBindings(
        of base: TypeExpression,
        _ description: TypeProfile
    ) -> [String: TypeExpression] {
        var bindings = ["Self": base]
        let associated = protocolClosure(description.name)
            .flatMap { protocolInfo(named: $0)?.associatedTypes ?? [] }
        for name in associated {
            if case .parameter(let parameter) = base, parameter.role == .declared {
                bindings[name] = resolvedParameter(parameter.name + "." + name)
            } else if let type = associatedType(name, of: base) {
                bindings[name] = type
            }
        }
        return bindings
    }

    /// What says the members of a value of `type`: its type's description, or for a type parameter,
    /// those of the protocols its constraints name.
    func describedTypes(of type: TypeExpression) -> [TypeProfile] {
        guard case .parameter(let parameter) = type, parameter.role == .declared else {
            return describe(type).map { [$0] } ?? []
        }
        return constraints(of: parameter.name)
            .compactMap {
                if case .conforms(to: let proto) = $0 { describe(proto) } else { nil }
            }
    }

    /// `t.init(…)` or `t.make(…)` for a type `t` held in a value: the initializers or static methods
    /// of that name its type declares, or for a type parameter, that its constraints require. An
    /// initializer makes a `t`.
    func typeCallType(
        _ instance: TypeExpression,
        _ name: String,
        _ arguments: inout [Argument]
    ) throws -> TypeExpression {
        let candidates = describedTypes(of: instance)
            .flatMap {
                name == "init" ? $0.initializers : $0.staticMethods(named: name)
            }
        // A type of Swift's: its initializers and static methods as bridged. The call still goes
        // through the value when it runs.
        if candidates.isEmpty, case .named(let named) = instance,
            case .swiftType(let typeName)? = lookup(named.reference.name)
        {
            return try bridgedCall(
                typeName,
                kind: name == "init" ? .initializer : .method,
                isStatic: true,
                receiver: nil,
                bindings: typeArguments(of: instance),
                name: name,
                &arguments
            )
            .0
        }
        guard !candidates.isEmpty else {
            throw TypeError("type '\(instance)' has no member '\(name)'")
        }
        let chosen = try resolve(candidates, &arguments, name: name)
        if name == "init" { return instance }
        guard let chosen else { return try commonReturn(candidates, name: name) }
        return chosen.returns
    }

    /// Calling a value of type `type`.
    func apply(
        _ type: TypeExpression,
        _ arguments: inout [Argument],
        name: String
    ) throws -> TypeExpression {
        switch type {
        case .function(let function):
            let effect: Effect = function.isAsync ? .async : .sync
            let signature = Signature(
                name: name,
                parameters: function.parameters.map {
                    Parameter(label: nil, name: "_", type: $0.type, isInout: $0.isInout)
                },
                returns: function.returns,
                isThrowing: function.isThrowing,
                effect: effect
            )
            _ = try resolve([signature], &arguments, name: name)
            if function.isThrowing { try throwingSite(name) }
            try effectSite(effect, name)
            return function.returns
        case _ where type.isHole:
            throw TypeError("can't call \(name): what it is isn't known here; write its type")
        case .metatype(let made):
            // `t(…)` for a type `t`: an initializer.
            return try typeCallType(made.instance, "init", &arguments)
        case .any:
            throw TypeError("an Any can't be called: cast it first, as in (value as? (Int) -> Int)")
        default:
            throw TypeError("\(type) isn't a function")
        }
    }

    /// What `&place` may pass: a variable (or part of one) that can change.
    func checkPassable(_ place: Expr) throws {
        var root = place
        var throughMember = false
        while true {
            switch root {
            case .member(let inner, _): root = inner; throughMember = true
            case .stored(let inner, _): root = inner
            case .index(let inner, _), .indexDefault(let inner, _, _), .forceUnwrap(let inner):
                root = inner
            case .bridged where root.subscriptPlace(in: interpreter.bridged) != nil:
                root = root.subscriptPlace(in: interpreter.bridged)!.receiver
            case .variable(let name):
                // A member of a class instance is changed on the instance, whatever holds it.
                if throughMember, case .variable(let type, _)? = lookup(name),
                    let typeName = erasedName(type), structInfo(named: typeName)?.isClass == true
                {
                    return
                }
                if case .variable(_, let mutable)? = lookup(name), !mutable {
                    throw TypeError("cannot pass '\(name)' as inout: it's a 'let' constant")
                }
                return
            default:
                throw TypeError("only a variable can be passed with &")
            }
        }
    }

    /// A mutating method changes its receiver, which must be a `var` (or
    /// part of one).
    func checkMutable(_ base: Expr, method: String) throws {
        var root = base
        var throughMember = false
        while true {
            switch root {
            case .member(let inner, _): root = inner; throughMember = true
            case .stored(let inner, _): root = inner
            case .index(let inner, _), .indexDefault(let inner, _, _): root = inner
            case .bridged where root.subscriptPlace(in: interpreter.bridged) != nil:
                root = root.subscriptPlace(in: interpreter.bridged)!.receiver
            case .forceUnwrap(let inner), .optionalMember(let inner, _): root = inner
            case .variable(let name):
                if throughMember, case .variable(let type, _)? = lookup(name),
                    let typeName = erasedName(type), structInfo(named: typeName)?.isClass == true
                {
                    return
                }
                if case .variable(_, let mutable)? = lookup(name), !mutable {
                    throw TypeError(
                        "cannot use mutating method '\(method)' on '\(name)': it's a 'let' constant"
                    )
                }
                return
            default:
                throw TypeError(
                    "cannot use mutating method '\(method)' on a value that isn't in a variable"
                )
            }
        }
    }
}

extension TypeChecker {
    /// When neither the prelude's method nor Swift's fits: the prelude's
    /// error, unless its overloads didn't even line up with the arguments
    /// (one was missing), when Swift's is the one that applies.
    static func preferred(prelude: TypeError, swift: TypeError?) -> TypeError {
        guard let swift, prelude.message.contains("missing") else { return prelude }
        return swift
    }
}
