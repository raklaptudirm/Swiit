import Foundation

// safe: its state is touched only holding the interpreter lock
/// A reference held without keeping what it refers to alive: what a `weak` property stores.
final class WeakReference: LanguageObject, @unchecked Sendable {
    weak var target: ClassInstance?
    init(_ target: ClassInstance?) { self.target = target }
    var typeName: String { "weak" }
    var memberNames: [String] { [] }
    func member(_ name: String) -> Value? { nil }
    var description: String { target.map { "\($0)" } ?? "nil" }
}

extension Interpreter {
    // MARK: Declaring

    func classType(named name: String) -> ClassType? {
        guard case .object(let type as ClassType)? = lookup(name)?.value.storage else { return nil }
        return type
    }

    /// `class Dog: Animal { … }`, `actor Counter { … }`.
    func declare(_ decl: ClassDecl) throws {
        var conformances = decl.inherited
        var superclass: ClassType?
        if let first = decl.inherited.first, let found = classType(named: first) {
            superclass = found
            conformances.removeFirst()
        }

        let members = decl.members
        let type = ClassType(
            name: decl.name,
            superclass: superclass,
            isActor: decl.isActor,
            stored: members.properties.filter { $0.getter == nil },
            staticProperties: members.staticProperties,
            conformances: conformances,
            source: decl,
            typeRef: takeReservedRef(decl.name)
        )
        func adopt(_ function: Function) -> Function {
            function.owner = type
            return function
        }

        type.members.computed = computedProperties(of: members.properties, adopt: adopt)
        type.observers = declareSettersAndObservers(
            members.properties,
            in: type.members,
            adopt: adopt
        )
        declareSubscripts(members.subscripts, in: type.members, adopt: adopt)
        type.members.staticComputed =
            staticFunctions(of: members.staticProperties, adopt: adopt)
            .getters
        type.members.methods = overloads(of: members.methods, adopt: adopt) {
            .swiit($0.body)
        }
        type.members.staticMethods = overloads(of: members.staticMethods, adopt: adopt) {
            .swiit($0.body)
        }

        let initializers = initializerFunctions(
            of: members.initializers,
            in: decl.name,
            adopt: adopt
        )
        if !initializers.isEmpty {
            type.members.initializers = OverloadSet(
                name: "\(decl.name).init",
                candidates: initializers
            )
        }
        if let body = decl.deinitializer {
            type.deinitializer = adopt(
                Function(
                    name: "deinit",
                    parameters: [],
                    returnType: nil,
                    body: .swiit(body),
                    captured: captureScopes(decl.deinitializerNames),
                    isMutating: true
                )
            )
        }

        declaredTypes[type.typeRef] = type
        scopes[scopes.count - 1].bindings[decl.name] = Binding(value: .object(type), mutable: false)

        // Bound first, so a static value can be made of the class itself.
        try evaluateStaticValues(members.staticProperties, in: type.members, named: decl.name)
    }

    // MARK: Making instances

    /// Every initializer an instance of the class may be made by: its own, or, if it declares no
    /// designated one, those it inherits.
    func initializers(of type: ClassType) -> [Function] {
        let own = type.members.initializers?.candidates ?? []
        if own.contains(where: { !$0.isConvenience }) { return own }
        return own + (type.superclass.map(initializers(of:)) ?? [])
    }

    /// What a stored property starts as: its default, or nil if an optional `var`.
    func initialValue(of property: PropertyDecl) throws -> Value? {
        if property.isLazy { return nil }
        // The checker proved the default is of the property's type.
        if case .literal(let value)? = property.defaultValue, !property.isWeak { return value }
        if let defaultValue = property.defaultValue {
            return wrapped(try evaluate(defaultValue, expecting: property.type), property)
        }
        if property.mutable, property.type?.optionalWrapped != nil { return .nothing }
        return nil
    }

    /// A `weak` property holds its value weakly.
    private func wrapped(_ value: Value, _ property: PropertyDecl) -> Value {
        if property.isWeak, case .object(let instance as ClassInstance) = value.storage {
            return .object(WeakReference(instance))
        }
        return value
    }

    func read(_ value: Value) -> Value {
        if case .object(let reference as WeakReference) = value.storage {
            return reference.target.map { .object($0) } ?? .nothing
        }
        return value
    }

    /// `Dog(name: "Rex")`: an instance, made by the initializer the arguments choose.
    func construct(_ type: ClassType, _ arguments: [Argument], overload: Int? = nil) throws -> Value
    {
        let values = try arguments.map { argument -> Argument in
            if case .caseLiteral = argument.value { return argument }
            return Argument(label: argument.label, value: .literal(try evaluate(argument.value)))
        }
        let instance = ClassInstance(
            type: type,
            storage: FieldTable(capacity: type.allStored.count)
        )
        for property in type.allStored {
            if let value = try initialValue(of: property) {
                instance.storage[property.name] = value
            }
        }
        if type.chain.contains(where: { $0.deinitializer != nil }) {
            instance.onRelease = { [weak self] released in self?.release(released) }
        }
        // The class's own or inherited initializers, then those its extensions add, as the checker
        // numbers them.
        let candidates =
            initializers(of: type) + (typeExtensions[type.name]?.initializers?.candidates ?? [])
        if candidates.isEmpty {
            guard values.isEmpty else {
                throw RuntimeError("\(type.name) has no initializer that takes arguments")
            }
        } else {
            let (initializer, bindings) = try choose(
                candidates,
                overload,
                name: "\(type.name).init"
            ) { try self.bind(values, to: $0) }
            task.failedInit = false
            try initialize(instance, with: initializer) { receiver in
                _ = try self.invoke(initializer, with: bindings, receiver: receiver)
            }
            if task.failedInit {
                task.failedInit = false
                return .nothing
            }
        }
        for property in type.allStored
        where instance.storage[property.name] == nil && !property.isLazy {
            throw RuntimeError("\(type.name).init must set '\(property.name)'")
        }
        return .object(instance)
    }

    /// Runs one initializer on an instance; a designated one then makes sure the superclass is
    /// initialized.
    /// `run` is what runs the initializer, given the receiver it runs on.
    func initialize(
        _ instance: ClassInstance,
        with initializer: Function,
        run: (Receiver) throws -> Void
    ) throws {
        let saved = task.calledSuperInit
        task.calledSuperInit = false
        defer { task.calledSuperInit = saved }
        let receiver = Receiver(.object(instance), mutable: true, initializing: true)
        try run(receiver)
        try completeInitialization(of: instance, by: initializer)
    }

    /// What follows an initializer's body: without a `super.init(…)` in it, the superclass's `init()`
    /// runs on the instance.
    func completeInitialization(of instance: ClassInstance, by initializer: Function) throws {
        // A class that comes from none has no superclass's `init()` to run.
        guard instance.plan.hasSuperclass else { return }
        if !initializer.isConvenience, !task.calledSuperInit, let owner = initializer.owner,
            let parent = owner.superclass, !task.failedInit
        {
            let inherited = self.initializers(of: parent)
            if let zero = inherited.first(where: {
                $0.parameters.allSatisfy { $0.hasDefault || $0.variadic }
            }) {
                let zeroBindings = try bind([], to: zero)
                try initialize(instance, with: zero) { receiver in
                    _ = try self.invoke(zero, with: zeroBindings, receiver: receiver)
                }
            } else if !inherited.isEmpty {
                throw RuntimeError("\(owner.name).init must call super.init")
            }
        }
    }

    /// `self.init(…)` in a convenience initializer, `super.init(…)` in a designated one.
    func delegateInitializer(
        of instance: ClassInstance,
        in type: ClassType,
        _ arguments: [Argument],
        overload: Int?,
        isSuper: Bool
    ) throws {
        let values = try arguments.map {
            Argument(label: $0.label, value: .literal(try evaluate($0.value)))
        }
        // Numbered as the checker numbers them, as `construct` has them.
        let candidates =
            initializers(of: type) + (typeExtensions[type.name]?.initializers?.candidates ?? [])
        guard !candidates.isEmpty else {
            guard values.isEmpty else {
                throw RuntimeError("\(type.name) has no initializer that takes arguments")
            }
            if isSuper { task.calledSuperInit = true }
            return
        }
        let (initializer, bindings) = try choose(
            candidates,
            overload,
            name: "\(type.name).init"
        ) { try self.bind(values, to: $0) }
        if isSuper { task.calledSuperInit = true }
        try initialize(instance, with: initializer) { receiver in
            _ = try self.invoke(initializer, with: bindings, receiver: receiver)
        }
    }

    // MARK: Releasing

    /// An instance went away: its `deinit` runs at the next statement, not here, where the
    /// interpreter may be in the middle of changing its scopes. One whose initializer failed before
    /// every stored property was set runs none, as in Swift.
    func release(_ released: ClassInstance) {
        guard released.plan.required.allSatisfy({ released.storage[$0] != nil }) else { return }
        let clone = ClassInstance(type: released.type, storage: released.storage)
        pendingDeinits.withLock {
            $0.append(clone)
            hasPendingDeinits = true
        }
    }

    func runPendingDeinits() {
        let pending = pendingDeinits.withLock { instances in
            defer { instances = []; hasPendingDeinits = false }
            return instances
        }
        for instance in pending {
            for type in instance.type.chain {
                guard let deinitializer = type.deinitializer else { continue }
                do {
                    _ = try invoke(
                        deinitializer,
                        with: [:],
                        receiver: Receiver(.object(instance), mutable: true)
                    )
                } catch {
                    report("error: \(error)")
                }
            }
        }
    }

    // MARK: Members

    /// A property, a computed property or a method of an instance, as a value; nil if it has none
    /// by that name.
    func classMember(_ name: String, of instance: ClassInstance) throws -> Value? {
        if let stored = instance.storage[name] { return read(stored) }
        // A `lazy var`, read for the first time: worked out now, with `self`.
        if let lazy = instance.type.allStored.first(where: { $0.name == name && $0.isLazy }),
            let expr = lazy.defaultValue
        {
            let function = Function(
                name: name,
                parameters: [],
                returnType: lazy.type,
                body: .swiit(Program(statements: [.returnStatement(expr)])),
                captured: captureScopes(NamesUsed())
            )
            let value = try invoke(
                function,
                with: [:],
                receiver: Receiver(.object(instance), mutable: true)
            )
            instance.storage[name] = wrapped(value, lazy)
            return value
        }
        if let getter = instance.type.computedProperty(name) {
            return try invoke(
                getter,
                with: [:],
                receiver: Receiver(.object(instance), mutable: true)
            )
        }
        let methods = instance.type.allMethods(name)
        guard !methods.isEmpty else { return nil }
        // `let f = obj.describe`: the method with `obj` as `self`.
        let bound = methods.map { method in
            Function(
                name: method.name,
                parameters: method.parameters,
                returnType: method.returnType,
                body: .native { interpreter, _, values in
                    try interpreter.invoke(
                        method,
                        with: Arguments(method.parameters, values),
                        receiver: Receiver(.object(instance), mutable: true)
                    )
                },
                documentation: method.documentation,
                attributes: method.attributes
            )
        }
        return .function(OverloadSet(name: name, candidates: bound))
    }

    /// `Counter.shared`, `Counter.make`: what a class has as static members, its superclasses'
    /// included.
    func classStaticMember(_ name: String, of type: ClassType) throws -> Value? {
        for next in type.chain {
            if let getter = next.members.staticComputed[name] {
                return try invoke(getter, with: [:])
            }
            if let slot = next.members.statics[name] { return slot.value }
            if let methods = next.members.staticMethods[name] { return .function(methods) }
        }
        return nil
    }

    /// `obj.move(by: 1)`: the method the instance's own class (or the nearest above it) gives.
    func callClassMethod(
        _ instance: ClassInstance,
        _ name: String,
        _ arguments: [Argument],
        overload: Int?
    ) throws -> Value? {
        let methods = instance.type.allMethods(name)
        guard !methods.isEmpty else { return nil }
        let set = narrowed(OverloadSet(name: name, candidates: methods), overload)
        return try callClassMethod(instance, set, arguments)
    }

    /// `obj.move(by: 1)` with the method one of `methods`.
    func callClassMethod(
        _ instance: ClassInstance,
        _ methods: OverloadSet,
        _ arguments: [Argument]
    ) throws -> Value {
        let values = try arguments.map { argument -> Argument in
            if case .caseLiteral = argument.value { return argument }
            return Argument(label: argument.label, value: .literal(try evaluate(argument.value)))
        }
        let (method, bindings) = try resolve(methods) { try self.bind(values, to: $0) }
        return try invoke(
            method,
            with: bindings,
            receiver: Receiver(.object(instance), mutable: true)
        )
    }

    /// `super.name(…)`: the method the class above the one whose body this is gives, on the same
    /// instance.
    func callSuperMethod(_ name: String, _ arguments: [Argument], overload: Int?) throws -> Value {
        guard let owner = task.owners.last, let parent = owner.superclass else {
            throw RuntimeError("'super' needs a superclass")
        }
        guard case .object(let instance as ClassInstance)? = lookup("self")?.value.storage else {
            throw RuntimeError("'super' is only in a method")
        }
        if name == "init" {
            try delegateInitializer(
                of: instance,
                in: parent,
                arguments,
                overload: overload,
                isSuper: true
            )
            return .nothing
        }
        let methods = parent.allMethods(name)
        guard !methods.isEmpty else { throw RuntimeError("\(parent.name) has no method '\(name)'") }
        let values = try arguments.map {
            Argument(label: $0.label, value: .literal(try evaluate($0.value)))
        }
        let (method, bindings) = try resolve(
            narrowed(OverloadSet(name: name, candidates: methods), overload)
        ) {
            try self.bind(values, to: $0)
        }
        return try invoke(
            method,
            with: bindings,
            receiver: Receiver(.object(instance), mutable: true)
        )
    }

    /// `super.name`: a property of the class above.
    func superProperty(_ name: String) throws -> Value {
        guard let owner = task.owners.last, let parent = owner.superclass else {
            throw RuntimeError("'super' needs a superclass")
        }
        guard case .object(let instance as ClassInstance)? = lookup("self")?.value.storage else {
            throw RuntimeError("'super' is only in a method")
        }
        if let stored = instance.storage[name] { return read(stored) }
        if let getter = parent.computedProperty(name) {
            return try invoke(
                getter,
                with: [:],
                receiver: Receiver(.object(instance), mutable: true)
            )
        }
        throw RuntimeError("\(parent.name) has no property '\(name)'")
    }

    // MARK: Assigning

    /// `obj.name = value` (or a change deeper in it, which `updated` makes): in place, since every
    /// holder sees it.
    func updatedInstance(
        _ instance: ClassInstance,
        _ name: String,
        rest: ArraySlice<Assignment.Step>,
        initializing: Bool,
        _ change: (Value, TypeExpression?) throws -> Value
    ) throws {
        if let setter = instance.type.setter(name), rest.isEmpty {
            let current = try classMember(name, of: instance) ?? .nothing
            let newValue = try change(current, instance.type.computedProperty(name)?.returnType)
            let parameter = setter.parameters[0]
            _ = try invoke(
                setter,
                with: [parameter.name: newValue],
                receiver: Receiver(.object(instance), mutable: true)
            )
            return
        }
        guard let property = instance.type.property(name) else {
            let what =
                instance.type.computedProperty(name) != nil
                ? "it's a computed property" : "\(instance.type.name) has no property '\(name)'"
            throw RuntimeError("cannot assign to '\(name)': \(what)")
        }
        guard property.mutable || initializing else {
            throw RuntimeError(
                "cannot assign to '\(name)': it's a 'let' property of \(instance.type.name)"
            )
        }
        let current = read(instance.storage[name] ?? .nothing)
        let value =
            rest.isEmpty
            ? try change(current, property.type)
            : try updated(current, rest, type: property.type, change)
        let stored = value
        if let observers = instance.type.observer(name), !initializing {
            let receiver = Receiver(.object(instance), mutable: true)
            if let willSet = observers.willSet {
                _ = try invoke(
                    willSet,
                    with: [willSet.parameters[0].name: stored],
                    receiver: receiver
                )
            }
            let old = instance.storage[name] ?? .nothing
            instance.storage[name] = wrapped(stored, property)
            if let didSet = observers.didSet {
                _ = try invoke(
                    didSet,
                    with: [didSet.parameters[0].name: read(old)],
                    receiver: receiver
                )
            }
            return
        }
        instance.storage[name] = wrapped(stored, property)
    }
}
