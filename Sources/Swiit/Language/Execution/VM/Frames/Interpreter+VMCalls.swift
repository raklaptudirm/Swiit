import Foundation

// Finding what a call enters and putting its arguments where the callee's parameters are.

extension Interpreter {
    /// The function the value in a register is, when the VM can call it without leaving its loop: a
    /// compiled function that takes this many arguments, called through a value, so labels are not
    /// asked. A function is found by its class, not by a cast.
    @inline(never)
    func vmTarget(
        at register: UnsafeMutablePointer<Value>,
        arguments: Int
    ) -> (Function, Code)? {
        guard case .function(let callable) = register.pointee.storage else { return nil }
        let only: Function
        if ObjectIdentifier(type(of: callable)) == ObjectIdentifier(Function.self) {
            only = unsafeDowncast(callable, to: Function.self)
        } else if let set = callable as? OverloadSet, set.candidates.count == 1 {
            only = set.candidates[0]
        } else {
            return nil
        }
        guard only.parameters.count == arguments, let code = compiled(only), code.isPlain else {
            return nil
        }
        return (only, code)
    }

    /// The function a call site calls, when the VM can call it without leaving its loop: the one
    /// function the name is bound to, compiled, taking these arguments. A call that leaves out
    /// parameters has its arguments (in the registers from `arguments` on) placed for it.
    @inline(never)
    func vmTarget(
        of site: CallSite,
        from caller: Function,
        arguments: Int
    ) throws -> VMTarget? {
        if site.resolution?.version != scopeVersion
            || site.resolution?.caller != ObjectIdentifier(caller)
        {
            _ = resolveAgain(site, from: caller)
        }
        // Switched on where it is kept: what is not a function is not retained only to be passed by.
        switch site.resolution?.target {
        case .function(let called)?:
            if case .placed(let mapping) = called.arguments {
                try placeArguments(mapping, of: called.function, at: arguments)
            }
            return VMTarget(
                function: called.function,
                code: called.code,
                sharesScopes: called.sharesScopes
            )
        case .variable?:
            return variableTarget(site, from: caller)
        default:
            return nil
        }
    }

    /// A function a variable holds, when the loop enters it.
    private func variableTarget(_ site: CallSite, from caller: Function) -> VMTarget? {
        // A value of function type is called with its arguments in order, whatever they are
        // labeled, and has no defaults.
        guard let name = site.name, case .function(let callable)? = lookup(name)?.value.storage,
            let function = chosen(callable, by: site),
            function.parameters.count == site.labels.count,
            let code = compiled(function), code.isPlain, code.selfRegister == nil
        else { return nil }
        return VMTarget(
            function: function,
            code: code,
            sharesScopes: shares(function, with: caller)
        )
    }

    /// What a call site's name is, from `caller` with the scopes as they are: worked out once for each
    /// caller and version of the scopes.
    @inline(__always)
    func resolution(of site: CallSite, from caller: Function) -> CallSite.Target {
        if let known = site.resolution, known.version == scopeVersion,
            known.caller == ObjectIdentifier(caller)
        {
            return known.target
        }
        return resolveAgain(site, from: caller)
    }

    @inline(never)
    func resolveAgain(_ site: CallSite, from caller: Function) -> CallSite.Target {
        let target = resolve(site, from: caller)
        site.resolve(
            CallSite.Resolution(
                version: scopeVersion,
                caller: ObjectIdentifier(caller),
                target: target
            )
        )
        return target
    }

    private func resolve(_ site: CallSite, from caller: Function) -> CallSite.Target {
        guard let name = site.name, let binding = lookup(name) else { return .elsewhere }
        switch binding.value.storage {
        case .function(let callable):
            // A variable can be assigned another function without the names changing.
            guard binding.isFunction else { return .variable }
            guard let function = chosen(callable, by: site) else { return .elsewhere }
            if case .native(let body) = function.body {
                guard function.inoutNames.isEmpty,
                    let fills = Interpreter.nativeFills(
                        of: function.parameters,
                        labels: site.labels
                    )
                else { return .elsewhere }
                return .native(NativeFunctionPlan(function: function, body: body, fills: fills))
            }
            guard let code = compiled(function), code.isPlain, code.selfRegister == nil,
                let mapping = argumentMapping(of: function, labels: site.labels)
            else { return .elsewhere }
            return .function(
                CallSite.CalledFunction(
                    function,
                    code,
                    sharesScopes: shares(function, with: caller),
                    arguments: mapping.contains(-1) ? .placed(mapping) : .asWritten
                )
            )
        case .object(let type as StructType):
            return constructed(type, by: site, from: caller)
        case .object(let type as ClassType):
            return constructed(type, by: site, from: caller)
        default:
            return .elsewhere
        }
    }

    /// The function a callable is for a site: the one it is, or the overload the checker chose, as
    /// `narrowed` takes it.
    func chosen(_ callable: any Callable, by site: CallSite) -> Function? {
        if let function = callable as? Function { return function }
        guard let set = callable as? OverloadSet else { return nil }
        let index = set.candidates.count == 1 ? 0 : site.overload
        guard let index, set.candidates.indices.contains(index) else { return nil }
        return set.candidates[index]
    }

    /// Whether `function` captured the scopes `caller` did: then a call runs in the caller's, and
    /// leaves them as they are.
    func shares(_ function: Function, with caller: Function) -> Bool {
        function.captured.count == caller.captured.count
            && zip(function.captured, caller.captured).allSatisfy { $0 === $1 }
    }
}

extension Interpreter {
    /// A call the loop does not make itself: the tree evaluator's, with the arguments in the registers
    /// from `arguments` on, which it takes.
    func evaluateCall(_ site: CallSite, _ callee: Expr, _ arguments: Int) throws -> Value {
        noteSlowCall(site)
        let stack = task.vm
        var given: [Argument] = []
        for index in 0..<site.labels.count {
            given.append(
                Argument(
                    label: site.labels[index],
                    value: .literal(stack.base[arguments + index])
                )
            )
            stack.base[arguments + index] = .nothing
        }
        return try evaluateCall(callee, given)
    }
}

extension Interpreter {
    /// Counts a call the loop hands to the tree evaluator by what it calls.
    func noteSlowCall(_ site: CallSite) {
        var kind = "a call on a value"
        if let name = site.name {
            switch lookup(name)?.value.storage {
            case .function(let callable)?:
                if let set = callable as? OverloadSet {
                    if set.candidates.count != 1 {
                        kind = "overloaded function"
                    } else if argumentMapping(of: set.candidates[0], labels: site.labels) == nil {
                        kind = "function, arguments that do not fit (variadic, trailing closure)"
                    } else if set.candidates[0].effect == .async {
                        kind = "async function"
                    } else if case .native = set.candidates[0].body {
                        kind = "native function"
                    } else if compiled(set.candidates[0]) == nil {
                        kind = "function the VM does not compile"
                    } else {
                        kind = "function, not plain (generic, variadic, labels)"
                    }
                } else if let function = callable as? Function {
                    if case .native = function.body {
                        kind = "native closure"
                    } else {
                        kind = "closure value"
                    }
                } else {
                    kind = "other callable"
                }
            case .object(let object)?:
                kind =
                    object is StructType
                    ? "struct type" : object is ClassType ? "class type" : "other type"
            default: kind = "unknown name"
            }
        }
        vmSlowCalls[kind, default: 0] += 1
    }
}

extension Interpreter {
    /// How a call with these labels is bound to the parameters of `function` as `bind` does it, for a
    /// function whose parameters are plain: each parameter takes the next argument if the label is its,
    /// and otherwise its default. Nil where it does not fit, or a parameter is variadic or filled by
    /// the host.
    func argumentMapping(of function: Function, labels: [String?]) -> [Int]? {
        var mapping: [Int] = []
        var index = 0
        for parameter in function.parameters {
            if parameter.variadic || parameter.externalDefault != nil { return nil }
            if index < labels.count, labels[index] == parameter.label {
                mapping.append(index)
                index += 1
            } else if parameter.defaultValue != nil {
                mapping.append(-1)
            } else {
                return nil
            }
        }
        return index == labels.count ? mapping : nil
    }

    /// Puts the arguments of a call in the places of the parameters they are for, from the registers
    /// at `base`, and the defaults of the parameters left out, as `bind` evaluates them.
    @inline(never)
    func placeArguments(_ mapping: [Int], of function: Function, at base: Int) throws {
        let stack = task.vm
        let needed = base + mapping.count
        stack.ensure(needed)
        for position in stride(from: mapping.count - 1, through: 0, by: -1)
        where mapping[position] >= 0 && mapping[position] != position {
            stack.base[base + position] = stack.base[base + mapping[position]]
        }
        // What the defaults run may use the stack above the caller's registers.
        let savedTop = stack.top
        stack.top = max(stack.top, needed)
        defer { stack.top = savedTop }
        for (position, parameter) in function.parameters.enumerated() where mapping[position] < 0 {
            guard let expression = parameter.defaultValue else { continue }
            let value: Value
            if case .literal(let literal) = expression,
                ParameterKind(parameter.type).accepts(literal)
            {
                value = literal
            } else {
                value = try defaultArgument(expression, for: parameter, of: function)
            }
            stack.base[base + position] = value
        }
    }
}

extension Interpreter {
    /// Makes each argument of a call the type its parameter has, where it is not plainly of it already.
    @inline(__always)
    func checkArguments(
        of callee: Function,
        _ code: Code,
        at argumentBase: Int,
        on stack: VMStack
    ) throws {
        for index in 0..<code.parameterCount
        where !code.kindTable[index].accepts(at: stack.base + argumentBase + index) {
            stack.base[argumentBase + index] = try checked(
                stack.base[argumentBase + index],
                for: callee.parameters[index],
                of: callee.name ?? "closure"
            )
        }
    }
}

extension Interpreter {
    /// A call that leaves out parameters with defaults: the arguments go where the parameters are, the
    /// defaults are made, and each is made the type its parameter has, as `bind` does.
    func placeAndCheckArguments(
        _ mapping: [Int],
        of function: Function,
        at base: Int
    ) throws {
        try placeArguments(mapping, of: function, at: base)
        let stack = task.vm
        for (index, parameter) in function.parameters.enumerated()
        where !ParameterKind(parameter.type).accepts(at: stack.base + base + index) {
            stack.base[base + index] = try checked(
                stack.base[base + index],
                for: parameter,
                of: function.name ?? "closure"
            )
        }
    }
}
