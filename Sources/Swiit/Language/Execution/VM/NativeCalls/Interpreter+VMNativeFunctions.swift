import Foundation

// Calls of functions written in Swift by name (`max(a, b)`, `abs(x)`), as the loop makes them: the
// arguments go from the registers to the body by a plan the call site keeps, and not through the
// tree evaluator's call, which looks the name up and binds the arguments by name each time.

extension Interpreter {
    /// The call of a native function by the plan its site resolved to, as `invoke` makes it.
    func callNative(
        _ plan: NativeFunctionPlan,
        _ call: ConstructCall,
        on stack: VMStack
    ) throws -> Value {
        // The arguments are moved out of their registers into an array of the parameters, in order.
        let function = plan.function
        let arity = plan.fills.count
        let pooled = arity < stack.argumentArrays.count
        var values =
            arity == 0
            ? []
            : (pooled ? stack.argumentArrays[arity].popLast() : nil)
                ?? Array(repeating: .nothing, count: arity)
        for index in 0..<arity {
            switch plan.fills[index] {
            case .argument(let position):
                let register = stack.base + call.argumentBase + position
                values[index] = register.move()
                register.initialize(to: .nothing)
                if !plan.kinds[index].accepts(values[index]),
                    !plan.checks[index].accepts(values[index])
                {
                    values[index] = try checked(
                        values[index],
                        for: function.parameters[index],
                        of: function.name ?? "function"
                    )
                }
            case .value(let fixed):
                values[index] = fixed
            case .rest(let first):
                values[index] = try rest(from: first, of: call, for: index, of: plan, on: stack)
            }
        }

        defer { task.lastCallee = function }
        let maxCallDepth = task.run.maxCallDepth
        guard callDepth < maxCallDepth else {
            throw RuntimeError("maximum call depth (\(maxCallDepth)) exceeded")
        }
        try checkInterrupt()
        let result = try plan.body(self, .nothing, values)

        // The array goes back with its elements let go; one a body kept is copied by the first change.
        if arity > 0, pooled {
            values.withUnsafeMutableBufferPointer { buffer in
                for index in 0..<arity { buffer[index] = .nothing }
            }
            stack.argumentArrays[arity].append(values)
        }
        return result
    }

    /// The arguments from a position on, as the list a variadic parameter is given.
    private func rest(
        from first: Int,
        of call: ConstructCall,
        for index: Int,
        of plan: NativeFunctionPlan,
        on stack: VMStack
    ) throws -> Value {
        var items: [Value] = []
        for position in first..<call.site.labels.count {
            let register = stack.base + call.argumentBase + position
            items.append(register.move())
            register.initialize(to: .nothing)
        }
        // A list of what the element's kind plainly takes (none, often) is as it is.
        if items.allSatisfy({ plan.elementKinds[index].accepts($0) }) { return .list(items) }
        let function = plan.function
        return try checked(
            .list(items),
            for: function.parameters[index],
            of: function.name ?? "function"
        )
    }

    /// What each parameter is given by a call with these labels, as `bind` matches them: in order, a
    /// parameter takes the next argument if the labels agree; a variadic one, last, takes the rest;
    /// one the call leaves out takes its default, given as a literal. Nil for a call that needs more.
    static func nativeFills(
        of parameters: [Parameter],
        labels: [String?]
    ) -> [NativeFunctionPlan.Fill]? {
        var fills: [NativeFunctionPlan.Fill] = []
        var next = 0
        for (index, parameter) in parameters.enumerated() {
            if parameter.variadic {
                // Only last, and only of arguments with the label of the first.
                guard index == parameters.count - 1,
                    labels[next...].enumerated()
                        .allSatisfy({
                            $0.offset == 0 ? $0.element == parameter.label : $0.element == nil
                        })
                else { return nil }
                fills.append(.rest(next))
                next = labels.count
            } else if next < labels.count, labels[next] == parameter.label {
                fills.append(.argument(next))
                next += 1
            } else if case .literal(let value)? = parameter.defaultValue {
                fills.append(.value(value))
            } else {
                return nil
            }
        }
        return next == labels.count ? fills : nil
    }
}
