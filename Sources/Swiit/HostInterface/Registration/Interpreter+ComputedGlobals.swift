extension Interpreter {
    /// Makes `name` a constant global for scripts to read, of the type given: a host's `args`. Binding
    /// it again replaces it.
    public func register(constant name: String, type: TypeExpression, _ value: Value) {
        inCurrentTask {
            scopes[1].bindings[name] = Binding(value: value, mutable: false)
            checkerMemory.globalTypes[name] = type.byText
        }
    }

    /// Unbinds a global the host or a script bound, so that scripts no longer see it.
    public func removeGlobal(named name: String) {
        inCurrentTask {
            scopes[1].bindings[name] = nil
            checkerMemory.globalTypes[name] = nil
        }
    }

    /// Makes `name` a global worked out each time it is read, of the type given: a host's `jobs`.
    public func register(
        computed name: String,
        type: TypeExpression,
        _ read: @escaping @Sendable () -> Value
    ) {
        inCurrentTask {
            scopes[0].bindings[name] = Binding(computed: read)
            checkerMemory.globalTypes[name] = type.byText
        }
    }

    /// Starts a task: `body` runs script code on a thread of its own, as a Swift `Task` would, and
    /// the host keeps `state` for it (`taskState` while it runs). It ends with the scope that
    /// started it, unless joined first.
    public func startTask(
        state: AnyObject?,
        _ body: @escaping @Sendable () throws -> Value
    ) throws(Diagnostic) -> ScriptTask {
        do {
            return try inCurrentTask { try startTask(host: state, structured: true, body) }
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// Waits for a task to end, letting the other tasks run meanwhile, and gives what it gave or
    /// throws why it failed.
    public func join(_ task: ScriptTask) throws(Diagnostic) -> Value {
        do {
            return try inCurrentTask { try joinTask(task) }
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// Cancels the tasks the script has started and not joined, and waits for them, as the scope
    /// that started them closing would: how a host ends a script.
    public func cancelAndJoinTasks() {
        inCurrentTask { closeTasks(above: -1) }
    }
}
