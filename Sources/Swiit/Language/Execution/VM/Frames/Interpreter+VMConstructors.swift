import Foundation

// Making a struct or an instance from the registers, or by entering the frame of its initializer
// (`Docs/vm.md`).

/// A call of a name that may make a value: the site, the register its result goes to, and where its
/// arguments are, counted from the stack's start.
struct ConstructCall {
    let site: CallSite
    let dst: Register
    let argumentBase: Int
}

/// What a call that may make a value did: nothing, made it from the registers, or entered the frame of
/// an initializer that will.
enum Construction {
    case none
    case made(Value)
    case entered
}

/// The initializer a constructor enters, the value it runs on, and what it makes when it returns.
struct ConstructorFrame {
    let initializer: Function
    let code: Code
    /// It captured the scopes the caller did.
    let sharesScopes: Bool
    let receiver: Value
    let completion: MethodExit.Completion
}

/// What a struct's memberwise initializer does with each argument: which stored property takes it.
final class MemberwisePlan {
    /// The labels of the parameters, in the order a call gives its arguments.
    let labels: [String?]
    /// For each stored property, in declaration order, the argument it takes.
    let slots: [Int]
    let keys: [String]

    init(labels: [String?], slots: [Int], keys: [String]) {
        self.labels = labels
        self.slots = slots
        self.keys = keys
    }
}

extension Interpreter {
    /// `Point(x: 1, y: 2)`: a value of a struct, made from the registers from `arguments` on as its
    /// site resolved to make it, by the memberwise initializer or by the one initializer the loop
    /// enters. `.none`, with nothing done, where the arguments are not what that takes, which the tree
    /// evaluator's call then makes.
    func construct(
        _ made: CallSite.ConstructedStruct,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Construction {
        let caller = ObjectIdentifier(cursor.function)
        switch made.making {
        case .memberwise(let plan):
            call.site.noteConstruct(
                .memberwise(.passUnretained(made.type), .passUnretained(plan)),
                by: caller
            )
            return .made(constructMemberwise(made.type, plan, call.argumentBase))
        case .initializer(let initializer, let code, let sharesScopes):
            let entered = try constructWithInitializer(
                made.type,
                ConstructorStart(initializer, code, sharesScopes: sharesScopes),
                call,
                &cursor,
                stack
            )
            if sharesScopes, code.entersWithoutScope, case .literals = made.type.start {
                let making = CallSite.LoopConstruct.Making.structure(
                    .passUnretained(made.type),
                    CallSite.LoopConstruct.Entered(initializer, code)
                )
                call.site.noteConstruct(making, by: caller)
            }
            return entered
        }
    }

    /// The value a site found for the loop makes (`CallSite.LoopConstruct`): made from the registers,
    /// or nil where the frame of its initializer was entered, as `pushConstructor` enters it, in the
    /// scopes the caller runs in.
    @inline(__always)
    func construct(
        _ making: CallSite.LoopConstruct.Making,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Value? {
        switch making {
        case .memberwise(let type, let plan):
            return constructMemberwise(
                type.takeUnretainedValue(),
                plan.takeUnretainedValue(),
                call.argumentBase
            )
        case .structure(let type, let entered):
            try enterInitializer(entered, of: type, call, &cursor, stack)
            return nil
        case .instance(let type, let entered):
            try enterInitializer(entered, of: type, call, &cursor, stack)
            return nil
        }
    }

    /// The frame of a struct's initializer a site found for the loop, on a value that starts as the
    /// type's defaults.
    @inline(never)
    private func enterInitializer(
        _ entered: CallSite.LoopConstruct.Entered,
        of type: Unmanaged<StructType>,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws {
        unowned(unsafe) let type = type.takeUnretainedValue()
        try checkFrameDepth()
        let start = Value(record: try startingRecord(of: type))
        task.failedInit = false
        try checkInterrupt()
        enterInitializer(entered, start, .structValue(type), call, &cursor, stack)
    }

    /// The frame of a class's initializer a site found for the loop, on a new instance.
    @inline(never)
    private func enterInitializer(
        _ entered: CallSite.LoopConstruct.Entered,
        of type: Unmanaged<ClassType>,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws {
        unowned(unsafe) let type = type.takeUnretainedValue()
        try checkFrameDepth()
        let instance = try newInstance(of: type)
        task.failedInit = false
        try checkInterrupt()
        let saved = task.calledSuperInit
        task.calledSuperInit = false
        let completion = MethodExit.Completion.classInstance(
            instance,
            entered.initializer.takeUnretainedValue(),
            savedSuperInit: saved
        )
        enterInitializer(entered, .object(instance), completion, call, &cursor, stack)
    }

    /// A frame may be entered: the call depth is below the run's limit.
    @inline(__always)
    private func checkFrameDepth() throws {
        let maxCallDepth = task.run.maxCallDepth
        guard task.callDepth < maxCallDepth else {
            throw RuntimeError("maximum call depth (\(maxCallDepth)) exceeded")
        }
    }

    /// Pushes the frame of an initializer the loop entered before, on `start`, in the scopes the
    /// caller runs in, and moves the cursor to its first instruction.
    @inline(__always)
    // swiftlint:disable:next function_parameter_count - the start and the completion are moved in
    private func enterInitializer(
        _ entered: CallSite.LoopConstruct.Entered,
        _ start: consuming Value,
        _ completion: consuming MethodExit.Completion,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) {
        unowned(unsafe) let initializer = entered.initializer.takeUnretainedValue()
        unowned(unsafe) let code = entered.code.takeUnretainedValue()
        // The class is pushed for `super`, which only a body that names it asks for.
        let owner = superclassOwner(of: initializer, code)
        if let owner { task.owners.append(owner) }

        var caller = VMCaller(
            codeRef: .passUnretained(cursor.code),
            functionRef: .passUnretained(cursor.function),
            calleeRef: entered.initializer,
            // The initializer the site found, which its resolution holds.
            keeper: .caller,
            pc: cursor.pc,
            base: cursor.base,
            destination: cursor.base + Int(call.dst),
            // A body with a register of `self` may make the scope that binds it by name
            // (`makeSelfScope`), for `super` or what looks names up: returning lets go of it by
            // giving the caller its scopes again.
            sameScopes: code.selfRegister == nil
        )
        caller.exit = .method
        stack.push(caller)
        task.callDepth += 1

        let frameEnd = call.argumentBase + code.frameSize
        stack.ensure(frameEnd)
        stack.top = frameEnd
        cursor = VMCursor(function: initializer, code: code, base: call.argumentBase, pc: 0)

        // `self` is held as `HeldSelf.made` holds it.
        let holder: MethodExit.SelfHolder
        switch code.selfStorage {
        case .none:
            holder = .unchanged(consume start)
        case .inPlace(let register, _):
            holder = .register
            stack.base[call.argumentBase + Int(register)] = consume start
        case .value(let register), .cell(let register), .initializing(let register):
            let cell = Binding.Cell(consume start)
            holder = .cell(cell)
            stack.base[call.argumentBase + Int(register)] = .object(cell)
        }
        stack.methodExits.append(
            MethodExit(
                holder: holder,
                popsOwner: owner != nil,
                ending: .initializer(consume completion)
            )
        )
    }

    /// The struct or class a call makes a value of, as the loop makes it: by the memberwise
    /// initializer that takes the call's labels, or one initializer the loop enters; `.elsewhere`
    /// where it is neither.
    func constructed(
        _ type: StructType,
        by site: CallSite,
        from caller: Function
    ) -> CallSite.Target {
        guard let initializers = type.members.initializers else {
            guard typeExtensions[type.name]?.initializers == nil,
                let plan = memberwisePlan(of: type), plan.labels == site.labels
            else { return .elsewhere }
            return .structure(CallSite.ConstructedStruct(type, .memberwise(plan)))
        }
        // The one it has, or the one the checker chose among several, as `narrowed` takes it; not
        // where an extension adds more, which the tree evaluator's call chooses among.
        guard typeExtensions[type.name]?.initializers == nil,
            let initializer = chosen(initializers, by: site),
            let code = enterable(initializer, by: site)
        else { return .elsewhere }
        let making = CallSite.ConstructedStruct.Making.initializer(
            initializer,
            code,
            sharesScopes: shares(initializer, with: caller)
        )
        return .structure(CallSite.ConstructedStruct(type, making))
    }

    /// What a site that makes an instance of `type` runs: its one initializer, when it has just one
    /// that is designated, not failable and takes the call's arguments as written, or none when the
    /// call has no arguments.
    func constructed(
        _ type: ClassType,
        by site: CallSite,
        from caller: Function
    ) -> CallSite.Target {
        let candidates = initializers(of: type)
        if candidates.isEmpty {
            return site.labels.isEmpty
                ? .instance(CallSite.ConstructedClass(type, .none)) : .elsewhere
        }
        guard candidates.count == 1, let code = enterable(candidates[0], by: site) else {
            return .elsewhere
        }
        let initializer = CallSite.ConstructedClass.Initializer.one(
            candidates[0],
            code,
            sharesScopes: shares(candidates[0], with: caller)
        )
        return .instance(CallSite.ConstructedClass(type, initializer))
    }

    /// The code of an initializer the loop enters for a site: designated, not failable, taking the
    /// call's labels and its arguments as written.
    private func enterable(_ initializer: Function, by site: CallSite) -> Code? {
        guard !initializer.isFailable, !initializer.isConvenience,
            initializer.parameters.count == site.labels.count,
            zip(initializer.parameters, site.labels).allSatisfy({ $0.label == $1 }),
            let code = compiled(initializer), code.takesArgumentsAsWritten
        else { return nil }
        return code
    }

    private func clearArguments(_ call: ConstructCall) {
        let stack = task.vm
        for index in 0..<call.site.labels.count { stack.base[call.argumentBase + index] = .nothing }
    }

    /// The value of a memberwise initializer: the arguments, which are left holding nothing, are the
    /// fields.
    private func constructMemberwise(
        _ type: StructType,
        _ plan: MemberwisePlan,
        _ arguments: Int
    ) -> Value {
        Value(
            record: Value.Record(
                typeRef: type.typeRef,
                keys: plan.keys,
                taking: task.vm.base + arguments,
                at: plan.slots
            )
        )
    }

    /// The plan of the memberwise initializer of `type`, or nil when it is not one that takes each
    /// stored property once, by its name.
    private func memberwisePlan(of type: StructType) -> MemberwisePlan? {
        if type.hasMemberwisePlan { return type.memberwisePlan }
        type.hasMemberwisePlan = true
        let parameters = type.memberwise.parameters
        guard parameters.count == type.stored.count else { return nil }
        var slots: [Int] = []
        for property in type.stored {
            guard let index = parameters.firstIndex(where: { $0.name == property.name }) else {
                return nil
            }
            slots.append(index)
        }
        guard Set(slots).count == slots.count else { return nil }
        type.memberwisePlan = MemberwisePlan(
            labels: parameters.map(\.label),
            slots: slots,
            keys: type.stored.map(\.name)
        )
        return type.memberwisePlan
    }

    /// The record a new value of `type` starts as, before an initializer sets the rest: the defaults.
    /// When they are all literals they are the same each time, and every value starts as the one
    /// record, which an initializer's first change copies, with room for every stored property.
    @inline(__always)
    private func startingRecord(of type: StructType) throws -> Value.Record {
        switch type.start {
        case .literals(let fields): fields
        case .unknown, .evaluated: try workedOutStart(of: type)
        }
    }

    /// `startingRecord` for a type whose start is not known yet, or whose defaults are evaluated for
    /// each value.
    @inline(never)
    private func workedOutStart(of type: StructType) throws -> Value.Record {
        if case .unknown = type.start {
            type.start = start(of: type)
            if case .literals(let fields) = type.start { return fields }
        }
        var record = Value.Record(typeRef: type.typeRef, capacity: type.stored.count)
        for property in type.stored {
            if let defaultValue = property.defaultValue {
                record[property.name] = try storedValue(defaultValue, for: property, of: type)
            }
        }
        return record
    }

    /// What the values of `type` start as: the fields of the literal defaults, when every default is
    /// one.
    private func start(of type: StructType) -> StructType.Start {
        var fields = Value.Record(typeRef: type.typeRef, capacity: type.stored.count)
        for property in type.stored {
            switch property.defaultValue {
            case nil: continue
            case .literal(let literal)?: fields.appendDistinct(property.name, literal)
            default: return .evaluated
            }
        }
        return .literals(fields)
    }

    /// An initializer of the type's own, entered as a frame of the loop: the defaults are the start of the
    /// value, the initializer sets the rest, and the fields are put in declaration order when it
    /// returns (`finishMethod`).
    private func constructWithInitializer(
        _ type: StructType,
        _ start: ConstructorStart,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Construction {
        let (initializer, code) = (start.initializer, start.code)
        try checkFrameDepth()
        let fields = try startingRecord(of: type)
        task.failedInit = false
        try checkInterrupt()
        pushConstructor(
            ConstructorFrame(
                initializer: initializer,
                code: code,
                sharesScopes: start.sharesScopes,
                receiver: Value(record: fields),
                completion: .structValue(type)
            ),
            call,
            &cursor,
            stack
        )
        return .entered
    }
}

extension Interpreter {
    /// An instance of `type`, made as `construct` makes one: its properties start as they are declared,
    /// the initializer is entered as a frame of the loop on it, and each property must be set when it
    /// returns (`finishMethod`).
    private func constructClass(
        _ made: CallSite.ConstructedClass,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Construction {
        let type = made.type
        try checkFrameDepth()
        let instance = try newInstance(of: type)
        guard case .one(let initializer, let code, let sharesScopes) = made.initializer else {
            try checkAllSet(instance)
            clearArguments(call)
            return .made(.object(instance))
        }
        task.failedInit = false
        try checkInterrupt()
        let saved = task.calledSuperInit
        task.calledSuperInit = false
        if sharesScopes, code.entersWithoutScope, type.instancePlan.startsAsLiterals {
            let making = CallSite.LoopConstruct.Making.instance(
                .passUnretained(type),
                CallSite.LoopConstruct.Entered(initializer, code)
            )
            call.site.noteConstruct(making, by: ObjectIdentifier(cursor.function))
        }
        pushConstructor(
            ConstructorFrame(
                initializer: initializer,
                code: code,
                sharesScopes: sharesScopes,
                receiver: .object(instance),
                completion: .classInstance(instance, initializer, savedSuperInit: saved)
            ),
            call,
            &cursor,
            stack
        )
        return .entered
    }

    /// A new instance of `type`, its properties as they are declared, which an initializer then sets.
    private func newInstance(of type: ClassType) throws -> ClassInstance {
        let plan = type.instancePlan
        let instance = ClassInstance(type: type, storage: FieldTable(capacity: plan.names.count))
        for index in plan.names.indices {
            switch plan.starts[index] {
            case .absent: continue
            case .value(let value): instance.storage[plan.names[index]] = value
            case .evaluated:
                if let value = try initialValue(of: type.allStored[index]) {
                    instance.storage[plan.names[index]] = value
                }
            }
        }
        if plan.hasDeinit {
            instance.onRelease = { [weak self] released in self?.release(released) }
        }
        return instance
    }

    /// Every stored property of an instance must have been set, but a `lazy` one.
    func checkAllSet(_ instance: ClassInstance) throws {
        for name in instance.plan.required where instance.storage[name] == nil {
            throw RuntimeError("\(instance.type.name).init must set '\(name)'")
        }
    }

    /// Pushes the frame of an initializer, run on `receiver` with `self` bound as it is made, and moves
    /// the cursor to its first instruction. Returning from it gives what `completion` makes.
    private func pushConstructor(
        _ frame: ConstructorFrame,
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) {
        let (initializer, code, receiver, completion) =
            (frame.initializer, frame.code, frame.receiver, frame.completion)
        // An initializer whose body looks names up but has no register for `self` keeps the scope of
        // its own that it always had; any other runs in the scopes it captured, and the scope that
        // binds `self` by name is made when something looks for it (`ensureSelfScope`).
        let ownScope = !code.entersWithoutScope
        let extended = task.scopes.count != cursor.code.capturedCount
        let saved: [Scope]? = ownScope || extended ? task.scopes : nil
        let held: HeldSelf
        if ownScope {
            held = bindSelfInScope(receiver, of: initializer, mutable: true, special: .initializing)
        } else {
            held = .made(receiver, as: code.selfStorage)
            if !frame.sharesScopes || extended {
                setScopes(of: initializer, from: cursor.function, task)
            }
        }
        enterMethodFrame(
            MethodFrame(
                function: initializer,
                code: code,
                argumentBase: call.argumentBase,
                resumeAt: cursor.pc,
                destination: cursor.base + Int(call.dst),
                savedScopes: saved,
                held: held,
                ending: .initializer(completion)
            ),
            &cursor,
            stack
        )
    }
}

extension Interpreter {
    /// A member name `member(_:of:)` answers before it looks at the type's own computed properties.
    static func namesSpecialMember(_ name: String) -> Bool {
        name == "description" || name == "debugDescription" || name == "localizedDescription"
    }
}

extension Interpreter {
    /// `constructOrCall` from the loop, which may look names up (`self`, for one): a function of its
    /// own, so that what that needs is not in the loop. A struct's initializer the site found for
    /// this caller (`CallSite.LoopConstruct`) is made first, with no name looked up.
    @inline(never)
    func constructOrCallLookingUp(
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Value? {
        let (function, code, base) = (cursor.function, cursor.code, cursor.base)
        // A value this caller made before, made as it was, in the scopes it runs in.
        if let known = call.site.loopConstruct, known.version == globalsVersion,
            known.caller == ObjectIdentifier(function),
            task.scopes.count == code.capturedCount
        {
            return try construct(known.making, call, &cursor, stack)
        }
        return try withSelfInScope(function, code, base: base, on: stack) {
            try constructOrCall(call, &cursor, stack)
        }
    }

    /// A call of a name that is not a function the loop enters: the value of a struct or a class made
    /// from the registers, or by the tree evaluator's call; nil where an initializer's frame was entered,
    /// which makes it when it returns.
    func constructOrCall(
        _ call: ConstructCall,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Value? {
        let construction: Construction
        switch resolution(of: call.site, from: cursor.function) {
        case .structure(let made): construction = try construct(made, call, &cursor, stack)
        case .instance(let made): construction = try constructClass(made, call, &cursor, stack)
        case .native(let plan): return try callNative(plan, call, on: stack)
        case .function, .variable, .elsewhere: construction = .none
        }
        switch construction {
        case .made(let value): return value
        case .entered: return nil
        case .none: return try evaluateCall(call.site, call.site.callee, call.argumentBase)
        }
    }
}

/// An initializer a site enters, its code, and whether it captured the scopes the caller did.
private struct ConstructorStart {
    let initializer: Function
    let code: Code
    let sharesScopes: Bool

    init(_ initializer: Function, _ code: Code, sharesScopes: Bool) {
        (self.initializer, self.code, self.sharesScopes) = (initializer, code, sharesScopes)
    }
}
