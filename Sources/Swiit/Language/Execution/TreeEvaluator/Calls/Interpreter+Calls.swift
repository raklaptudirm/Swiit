import Foundation

extension Interpreter {
    // MARK: Calls

    /// Whether two values are of the same kind: a plain one is told by its case, without building
    /// the name of its type.
    static func sameKind(_ a: Value, _ b: Value) -> Bool {
        switch (a.storage, b.storage) {
        case (.int, .int), (.double, .double), (.string, .string), (.bool, .bool), (.list, .list),
            (.dictionary, .dictionary):
            true
        case (.int, _), (.double, _), (.string, _), (.bool, _), (.list, _), (.dictionary, _): false
        default: a.typeName == b.typeName
        }
    }

    /// Runs `function` with its parameters bound to `arguments`.
    /// Calls `function`. A method gets `receiver` as `self`, and leaves it
    /// there as the method changed it.
    func invoke(
        _ function: Function,
        with arguments: Arguments,
        receiver: Receiver? = nil
    ) throws -> Value {
        defer { task.lastCallee = function }
        let maxCallDepth = task.run.limits.maxCallDepth
        guard callDepth < maxCallDepth else {
            throw RuntimeError("maximum call depth (\(maxCallDepth)) exceeded")
        }
        try checkInterrupt()
        switch function.body {
        case .native(let body):
            // A method in Swift gets its receiver apart from its arguments, and runs where it is
            // called from, as any builtin does.
            return try body(
                self,
                receiver?.value ?? .nothing,
                arguments.inOrder(of: function.parameters)
            )
        case .swiit:
            break
        }

        var made = BindingTable(capacity: arguments.count + 1)
        for argument in arguments {
            made[argument.key] = Binding(
                value: argument.value,
                mutable: !function.inoutNames.isEmpty && function.inoutNames.contains(argument.key)
            )
        }
        return try runSwiit(function, with: made, receiver: receiver)
    }

    /// Runs a Swiit function whose parameters are bound in `arguments`. A body given a frame has
    /// them in its first slots, in order (`FrameResolver`); a scope holds them for one run by name,
    /// and holds what a call adds by name to either: `self`, the types of its type parameters, and
    /// a nested function's own name.
    func runSwiit(
        _ function: Function,
        with arguments: BindingTable,
        receiver: Receiver? = nil
    ) throws -> Value {
        guard case .swiit(let body) = function.body else { preconditionFailure() }
        if engine == .vm, let code = compiled(function) {
            return try runCompiled(function, code, with: arguments, receiver: receiver)
        }
        let hasFrame = body.frameSize != nil
        let isNested = function.name != nil && function.isNested
        let argumentScope =
            !hasFrame || receiver != nil || !function.typeParameters.isEmpty || isNested
            ? Scope(table: arguments) : nil
        let savedScopes = scopes
        if let argumentScope { openTypeParameters(of: function, arguments, in: argumentScope) }
        if let receiver, let argumentScope {
            argumentScope.bindings["self"] = Binding(
                value: receiver.value,
                mutable: receiver.mutable,
                special: receiver.initializing ? .initializing : nil
            )
        }
        // A nested function reaches itself through the call, not by keeping
        // the binding it's stored in, which would be a cycle.
        if let name = function.name, isNested, let argumentScope,
            argumentScope.bindings[name] == nil
        {
            argumentScope.bindings[name] = Binding(
                value: .function(OverloadSet(name: name, candidates: [function])),
                mutable: false,
                isFunction: true
            )
        }
        // Without a scope of its own, it runs in what it captured as it is: no array is made.
        if let argumentScope {
            var inside = [Scope]()
            inside.reserveCapacity(function.captured.count + 1)
            inside.append(contentsOf: function.captured)
            inside.append(argumentScope)
            scopes = inside
        } else {
            scopes = function.captured
        }
        if let owner = function.owner { task.owners.append(owner) }
        callDepth += 1
        returnTypes.append(function.returnType)
        defer {
            if let receiver, let changed = argumentScope?.bindings["self"]?.value {
                receiver.value = changed
            }
            scopes = savedScopes
            if function.owner != nil { task.owners.removeLast() }
            callDepth -= 1
            returnTypes.removeLast()
            // What the call started ends with it, however it ends.
            if let last = task.children.last, last.depth > callDepth {
                closeTasks(above: callDepth)
            }
        }

        // The parameters, in the slots they were given.
        func bindParameters() {
            guard hasFrame, let frame = task.frame else { return }
            for (slot, parameter) in function.parameters.enumerated() {
                if let binding = arguments[parameter.name] {
                    frame.bind(parameter.name, binding, at: slot)
                }
            }
        }
        let result: Value
        if let expr = function.implicitReturn {
            result = try withFrame(size: body.frameSize) {
                bindParameters()
                return try evaluate(expr, expecting: function.returnType)
            }
        } else {
            do {
                _ = try withFrame(size: body.frameSize) {
                    bindParameters()
                    return try runScoped(body)
                }
                result = .nothing
            } catch ControlFlow.returned(let value) {
                result = value
                if function.isFailable && value == .nothing { task.failedInit = true }
            } catch var error as RuntimeError {
                // Unwinding out of a function: the statement that called it will say where.
                error.calls.append(
                    RuntimeError.Call(function: function.name ?? "a closure", site: nil)
                )
                throw error
            }
        }

        // What the `inout` parameters hold now goes back to where the call took them from.
        if !function.inoutNames.isEmpty {
            task.inoutOutputs = function.parameters.filter(\.isInout)
                .map { arguments[$0.name]?.value ?? .nothing }
        }
        return result
    }

    /// A type parameter the call left to what was passed (a protocol's type) is the type of that
    /// value, as Swift opens an existential: bound in the call's scope under its name.
    func openTypeParameters(
        of function: Function,
        _ arguments: BindingTable,
        in argumentScope: Scope
    ) {
        for name in function.typeParameters {
            if case .object(let bound)? = function.captured.last?
                .bindings[Interpreter.typeArgumentPrefix + name]?
                .value.storage,
                !(bound is ProtocolType)
            {
                continue
            }
            guard let parameter = function.parameters.first(where: { $0.type == .parameter(name) }),
                let argument = arguments[parameter.name]?.value
            else { continue }
            let actual = typeObject(of: argument)
            guard actual != .nothing else { continue }
            hasBoundTypeArguments = true
            argumentScope.bindings[name] = Binding(value: actual, mutable: false)
            argumentScope.bindings[Interpreter.typeArgumentPrefix + name] = Binding(
                value: actual,
                mutable: false
            )
        }
    }

    /// The scope of a call to a Swiit function whose arguments are one for each parameter, in order
    /// and with the labels the parameters have; nil for any other call, which `bind` works out.
    func bindPlainly(_ arguments: [Argument], to function: Function) throws -> BindingTable? {
        guard case .swiit = function.body, function.parameters.count == arguments.count else {
            return nil
        }
        for (parameter, argument) in zip(function.parameters, arguments) {
            if parameter.variadic || parameter.isInout || argument.label != parameter.label {
                return nil
            }
            if case .inoutArgument = argument.value { return nil }
        }
        var table = BindingTable(capacity: arguments.count + 1)
        for (parameter, argument) in zip(function.parameters, arguments) {
            table[parameter.name] = Binding(
                value: try evaluate(argument.value, expecting: parameter.type),
                mutable: false
            )
        }
        return table
    }

    /// Calls a function value with positional arguments, as builtins like
    /// `where` call the closures they're given. From outside a run it is a run of its own: its
    /// steps, output and time are counted from the call, and a stop asked for before it does not
    /// end it.
    public func call(_ value: Value, with arguments: [Value]) throws(Diagnostic) -> Value {
        do {
            return try callValue(value, with: arguments)
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// `call(_:with:)`, failing as the language does inside a run: what the interpreter's own
    /// functions call, to catch and pass on its errors as they are.
    func callValue(_ value: Value, with arguments: [Value]) throws -> Value {
        // Outside a run, the call is one: it holds the interpreter, and starts with the steps,
        // output and time of a run of its own and no stop asked for before.
        try inRun { try callFunctionValue(value, with: arguments) }
    }

    private func callFunctionValue(_ value: Value, with arguments: [Value]) throws -> Value {
        if let result = try callPlainClosure(value, arguments) { return result }
        let positional = arguments.map { Argument(label: nil, value: .literal($0)) }
        // A function's type has no labels, so those of the function itself are the ones to use.
        let unlabeled = self.unlabeled(positional, for: value)
        switch value.storage {
        case .function(let set as OverloadSet):
            // The values are the host's, which nothing has checked.
            let (function, bindings) = try resolve(set) { try self.bind(unlabeled, to: $0) }
            return try invoke(function, with: try checked(bindings, for: function).bindings)
        case .function(let function as Function):
            let bindings = try bind(unlabeled, to: function)
            return try invoke(function, with: try checked(bindings, for: function).bindings)
        case .function(let keyPath as KeyPathValue):
            guard arguments.count == 1 else { throw RuntimeError("a key path reads one value") }
            return try keyPath.read(from: arguments[0], in: self)
        default:
            throw RuntimeError("\(value.typeName) isn't a function")
        }
    }

    /// A closure last and unlabeled can go to a labeled parameter, as a
    /// trailing closure does in Swift (`xs.sorted { $0.x < $1.x }` for
    /// `by:`), unless a later unlabeled parameter is waiting for it.
    func isTrailingClosure(
        _ arguments: [Argument],
        at index: Int,
        for parameter: Parameter,
        before later: ArraySlice<Parameter>
    ) -> Bool {
        guard index == arguments.count - 1, arguments[index].label == nil, parameter.label != nil,
            later.allSatisfy({ $0.label != nil })
        else { return false }
        switch arguments[index].value {
        case .closure: return parameter.type.acceptsFunction
        case .literal(let value): return value.isFunction && parameter.type.acceptsFunction
        default: return false
        }
    }

    /// Matches expression-mode arguments to parameters by Swift's rules:
    /// in order, labels must match, defaulted parameters may be skipped. What the arguments are
    /// is the checker's to have proved; `checked(_:for:)` checks them where it has not.
    func bind(_ arguments: [Argument], to function: Function) throws -> Arguments {
        let name = function.name ?? "closure"
        var bound = Arguments(capacity: function.parameters.count)
        var index = 0
        for (position, parameter) in function.parameters.enumerated() {
            if index < arguments.count,
                arguments[index].label == parameter.label
                    || isTrailingClosure(
                        arguments,
                        at: index,
                        for: parameter,
                        before: function.parameters[(position + 1)...]
                    )
            {
                if parameter.variadic {
                    var values: [Value] = []
                    repeat {
                        values.append(
                            try evaluate(arguments[index].value, expecting: parameter.type)
                        )
                        index += 1
                    } while index < arguments.count && arguments[index].label == nil
                    bound[parameter.name] = .list(values)
                } else {
                    bound[parameter.name] = try evaluate(
                        arguments[index].value,
                        expecting: parameter.type
                    )
                    index += 1
                }
            } else if parameter.variadic {
                bound[parameter.name] = .list([])
            } else if let defaultValue = parameter.defaultValue {
                bound[parameter.name] = try defaultArgument(
                    defaultValue,
                    for: parameter,
                    of: function
                )
            } else if parameter.externalDefault != nil {
                continue  // The Swift function fills it in.
            } else {
                let label =
                    parameter.label.map { "'\($0):'" }
                    ?? "#\(function.parameters.firstIndex(of: parameter)! + 1)"
                throw RuntimeError("\(name): missing argument \(label)")
            }
        }
        guard index == arguments.count else {
            let extra = arguments[index].label.map { "'\($0):'" } ?? "#\(index + 1)"
            throw RuntimeError("\(name): unexpected argument \(extra)")
        }
        return bound
    }

    /// Arguments bound where nothing checked them (a host's values, or a call whose overload is
    /// chosen when it runs), each made the type its parameter has; with a penalty that counts the
    /// conversions and untyped parameters, by which the most specific overload is preferred.
    func checked(
        _ arguments: Arguments,
        for function: Function
    ) throws -> (bindings: Arguments, penalty: Int) {
        var checked = arguments
        var penalty = 0
        for parameter in function.parameters {
            guard let value = arguments[parameter.name] else { continue }
            let result = try self.checked(value, for: parameter, of: function.name ?? "closure")
            if parameter.type == .any || !Interpreter.sameKind(result, value)
                || !result.isEqual(to: value)
            {
                penalty += 1
            }
            checked[parameter.name] = result
        }
        return (checked, penalty)
    }

    /// Defaults are evaluated at call time, in the scope the function was defined in.
    func defaultArgument(
        _ expr: Expr,
        for parameter: Parameter,
        of function: Function
    ) throws -> Value {
        let savedScopes = scopes
        // A function the host described captured nothing: its defaults are values, whose types are
        // found among the globals.
        scopes = function.captured.isEmpty ? Array(savedScopes.prefix(2)) : function.captured
        defer { scopes = savedScopes }
        // It sees what the function was declared with, not the locals of its caller.
        return try withFrame(size: nil) { try evaluate(expr, expecting: parameter.type) }
    }

    func checked(_ value: Value, for parameter: Parameter, of function: String) throws -> Value {
        let type = parameter.variadic ? TypeExpression.list(parameter.type) : parameter.type
        guard let conforming = conform(value, to: type) else {
            throw RuntimeError(
                "\(function): '\(parameter.name)' must be \(type), not \(value.typeName)"
            )
        }
        return conforming
    }
}

/// `set` with only the overload the checker chose, when it did.
func narrowed(_ set: OverloadSet, _ overload: Int?) -> OverloadSet {
    guard let overload, set.candidates.indices.contains(overload) else { return set }
    return OverloadSet(name: set.name, candidates: [set.candidates[overload]])
}

/// An overload that accepts a call's arguments: what they were bound to, and the penalty for the
/// conversions that took.
private struct OverloadBinding {
    var function: Function
    var bindings: Arguments
    var penalty: Int
}

extension Interpreter {
    // MARK: Overloads

    /// The overload the checker named, bound to the arguments; or, where it named none, the one
    /// `resolve` picks.
    func choose(
        _ candidates: [Function],
        _ overload: Int?,
        name: String,
        _ bind: (Function) throws -> Arguments
    ) throws -> (Function, Arguments) {
        if let overload, candidates.indices.contains(overload) {
            return (candidates[overload], try bind(candidates[overload]))
        }
        return try resolve(OverloadSet(name: name, candidates: candidates), bind)
    }

    /// Picks the overload whose parameters take the arguments `bind` gives with the lowest
    /// penalty, the most specific match. Ties are an error, never a guess. One overload, or the
    /// one the labels fit, is the one the checker proved takes them: only where the checker could
    /// not say which (a value's method found through a protocol) are the values looked at.
    func resolve(
        _ set: OverloadSet,
        _ bind: (Function) throws -> Arguments
    ) throws -> (Function, Arguments) {
        if set.candidates.count == 1 {
            return (set.candidates[0], try bind(set.candidates[0]))
        }
        var placed: [(Function, Arguments)] = []
        for candidate in set.candidates {
            do {
                placed.append((candidate, try bind(candidate)))
            } catch is RuntimeError {
                continue
            }
        }
        if placed.count == 1 { return placed[0] }
        var matches: [OverloadBinding] = []
        for (candidate, bindings) in placed {
            do {
                let (checked, penalty) = try checked(bindings, for: candidate)
                matches.append(
                    OverloadBinding(function: candidate, bindings: checked, penalty: penalty)
                )
            } catch is RuntimeError {
                continue
            }
        }
        guard let best = matches.map(\.penalty).min() else {
            throw RuntimeError(
                "\(set.name): no overload accepts these arguments; candidates:\n"
                    + set.candidates.map { "  " + $0.signature }.joined(separator: "\n")
            )
        }
        var bestMatches = matches.filter { $0.penalty == best }
        // Of equals, a function that takes a type itself beats one generic in it, as in Swift.
        if bestMatches.count > 1 {
            let generic = { (function: Function) in
                function.parameters.filter { if case .parameter = $0.type { true } else { false } }
                    .count
            }
            let fewest = bestMatches.map { generic($0.function) }.min()!
            bestMatches = bestMatches.filter { generic($0.function) == fewest }
        }
        guard bestMatches.count == 1 else {
            throw RuntimeError(
                "\(set.name): ambiguous call; these overloads all match:\n"
                    + bestMatches.map { "  " + $0.function.signature }.joined(separator: "\n")
            )
        }
        return (bestMatches[0].function, bestMatches[0].bindings)
    }
}

extension Interpreter {
    /// A host's Swift function as a Swiit one: the same binding, help and
    /// streaming as a Swiit `func`.
    static func hostFunction(_ export: ImplementedSymbol) -> Function {
        guard let (signature, call) = export.function else {
            preconditionFailure("\(export.name) is a member of a type, not a function")
        }
        let parameters = signature.parameters.map { Parameter(described: $0) }
        var docs: [String: String] = [:]
        for parameter in signature.parameters {
            if let doc = parameter.documentation { docs[parameter.name] = doc }
        }
        let name = export.name
        return Function(
            name: name,
            parameters: parameters,
            returnType: signature.returns.byText,
            body: .native { interpreter, _, arguments in
                do {
                    return try call(arguments)
                } catch {
                    throw interpreter.hostFailure(error, in: name)
                }
            },
            documentation: Documentation(summary: export.summary, parameters: docs),
            attributes: export.symbol.attributes,
            isThrowing: signature.isThrowing,
            generics: signature.generics
        )
    }
}

extension Interpreter {
    /// What a script sees of an error a host function threw: a failure it can catch, or one that
    /// ends the run.
    func hostFailure(_ error: any Error, in function: String) -> any Error {
        switch error {
        case is RuntimeError, is Unwinding: error
        case let diagnostic as Diagnostic: failure(of: diagnostic)
        default: RuntimeError("\(function): \(error)", origin: .hostError(error))
        }
    }

    /// A diagnostic a host function threw, as the error it is to the script.
    private func failure(of diagnostic: Diagnostic) -> any Error {
        func error(_ failure: Diagnostic.Failure) -> RuntimeError {
            var made = RuntimeError(diagnostic.message, origin: failure.origin)
            if case .value(let value) = failure.thrown { made.thrown = value }
            made.calls = failure.calls
            return made
        }
        switch diagnostic.kind {
        case .runtime(let failure):
            return error(failure)
        case .fatal(let failure): return FatalError(error: error(failure))
        case .limit: return LimitExceeded(diagnostic.message)
        case .cancelled: return Cancelled()
        case .syntax, .type: return RuntimeError(diagnostic.message)
        }
    }
}

extension Interpreter {
    /// Calls a closure that changes some of its arguments in place (Swift's `inout`, as
    /// `reduce(into:)`'s does its first): what it gave back, and what it left in each of the
    /// arguments at `positions`, in the order of `positions`.
    func callChanging(
        _ value: Value,
        _ arguments: [Value],
        at positions: [Int]
    ) throws -> (result: Value, changed: [Value]) {
        guard case .function(let function as Function) = value.storage,
            positions.allSatisfy({ function.parameters.indices.contains($0) })
        else {
            let result = try callValue(value, with: arguments)
            return (result, positions.map { arguments[$0] })
        }
        var parameters = function.parameters
        for position in positions { parameters[position].isInout = true }
        let changing = Function(
            name: function.name,
            parameters: parameters,
            returnType: function.returnType,
            body: function.body,
            captured: function.captured,
            documentation: function.documentation,
            attributes: function.attributes,
            isMutating: function.isMutating,
            isThrowing: function.isThrowing,
            isRethrowing: function.isRethrowing,
            effect: function.effect,
            generics: function.generics
        )
        let unlabeled = arguments.map { Argument(label: nil, value: .literal($0)) }
        let result = try invoke(changing, with: try bind(unlabeled, to: changing))
        // Left in the order of the parameters that are `inout`.
        let outputs = task.inoutOutputs
        task.inoutOutputs = []
        let ordered = parameters.indices.filter { parameters[$0].isInout }
        return (
            result,
            positions.map { position in
                ordered.firstIndex(of: position)
                    .flatMap { outputs.indices.contains($0) ? outputs[$0] : nil }
                    ?? arguments[position]
            }
        )
    }
}

extension Parameter {
    /// The parameter a script sees, from the one a host described.
    init(described parameter: Symbol.Parameter) {
        self.init(
            label: parameter.label,
            name: parameter.name,
            type: parameter.type.byText,
            isInout: parameter.isInout
        )
        switch parameter.arity {
        case .required: break
        case .variadic: variadic = true
        case .defaulted(.value(let value)): defaultValue = .literal(value)
        case .defaulted(.computed): externalDefault = "…"
        }
        showsByType = parameter.showsByType
    }
}
