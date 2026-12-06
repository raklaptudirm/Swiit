import Foundation

// Calling a method from the loop: finding it for the receiver, and what its frame does with `self` as it
// begins and ends.

/// What a method's or an initializer's frame begins with: where it is in the stack, where the caller
/// resumes, how `self` is held, and what returning gives.
struct MethodFrame {
    let function: Function
    let code: Code
    /// The register, counted from the stack's start, of the first argument, which is the frame's first.
    let argumentBase: Int
    /// The instruction the caller resumes at.
    let resumeAt: Int
    /// The register, counted from the stack's start, the result goes to.
    let destination: Int
    /// The caller's scopes, kept to be put back, when the call runs in scopes of its own.
    let savedScopes: [Scope]?
    let held: HeldSelf
    let ending: MethodExit.Ending
}

/// How a frame holds `self`: what the register of `self` starts with, and where `self` is held, which
/// what the body changes is read back from.
struct HeldSelf {
    /// What the register of `self` starts with; nil for a body that has none.
    let register: Value?
    let holder: MethodExit.SelfHolder

    /// The receiver of a method, as its body holds it.
    static func receiver(_ receiver: Value, as storage: Code.SelfStorage) -> HeldSelf {
        switch storage {
        case .none:
            return HeldSelf(register: nil, holder: .none)
        case .value:
            return HeldSelf(register: receiver, holder: .none)
        case .inPlace:
            return HeldSelf(register: receiver, holder: .register)
        case .cell, .initializing:
            let cell = Binding.Cell(receiver)
            return HeldSelf(register: .object(cell), holder: .cell(cell))
        }
    }

    /// The value an initializer makes, which is read back as it returns: held in its register or a
    /// cell, or kept as it starts by a body that does not name `self`. A body that looks names up
    /// binds `self` in a scope of its own instead (`bindSelfInScope`).
    static func made(_ start: Value, as storage: Code.SelfStorage) -> HeldSelf {
        switch storage {
        case .inPlace: return HeldSelf(register: start, holder: .register)
        case .none: return HeldSelf(register: nil, holder: .unchanged(start))
        case .value, .cell, .initializing: break
        }
        let cell = Binding.Cell(start)
        return HeldSelf(
            register: storage.register == nil ? nil : .object(cell),
            holder: .cell(cell)
        )
    }
}

/// The registers a `callMethod` instruction names.
struct CallOperands {
    let dst: Register
    let receiver: Register
    let arguments: Register
    let offset: Int32
}

/// A method the loop is to call: what the site found, and whether its receiver is a class's instance.
struct MethodTarget {
    let method: MethodSite.Method
    let isClass: Bool

    var function: Function { method.function }
    var code: Code { method.code }
}

extension Interpreter {
    /// A struct's plain method called on `receiver` with the arguments in the registers from
    /// `arguments` on, when the site has found it to be one and the arguments are plainly of the types
    /// it takes; nil, with nothing done, otherwise. What the tree evaluator's call of it does, in the
    /// same steps, without finding the method again by name or binding its arguments in a table.
    func methodTarget(
        _ site: MethodSite,
        receiver: Value,
        arguments: Int,
        caller: Function
    ) throws -> MethodTarget? {
        let method: MethodSite.Method?
        let isClass: Bool
        switch site.lookup {
        case .superclass:
            guard let parent = caller.owner?.superclass, case .object = receiver.storage else {
                return nil
            }
            isClass = true
            method = found(site, .instance(ObjectIdentifier(parent)), from: caller) {
                plainMethod(site, of: parent, from: caller)
            }
        case .extensionMethod(let owner, let overload):
            if case .object(let object) = receiver.storage {
                isClass = object is ClassInstance
            } else {
                isClass = false
            }
            method = found(site, .any, from: caller) {
                chosenMethod(site, owner: owner, overload: overload, from: caller)
            }
        case .member, .getter, .stored, .signature:
            switch receiver.storage {
            case .structure(let structure):
                guard let receiver = structure.typeRefIfAny.flatMap(ReceiverType.init) else {
                    return nil
                }
                isClass = false
                method = found(site, receiver, from: caller) {
                    plainMethod(site, of: structure.record, from: caller)
                }
            case .object(let object):
                guard let instance = object as? ClassInstance else { return nil }
                isClass = true
                method = found(site, .instance(ObjectIdentifier(instance.type)), from: caller) {
                    plainMethod(site, of: instance.type, from: caller)
                }
            default:
                return nil
            }
        }
        guard let method else { return nil }
        let maxCallDepth = task.run.maxCallDepth
        guard task.callDepth < maxCallDepth else {
            throw RuntimeError("maximum call depth (\(maxCallDepth)) exceeded")
        }
        return MethodTarget(method: method, isClass: isClass)
    }

    /// The method a site found for receivers of this type from this caller, while the scopes are as
    /// they were; else what `find` finds, which the site keeps.
    @inline(__always)
    private func found(
        _ site: MethodSite,
        _ receiver: ReceiverType,
        from caller: Function,
        _ find: () -> MethodSite.Method?
    ) -> MethodSite.Method? {
        if let known = site.found, known.version == scopeVersion,
            known.caller == ObjectIdentifier(caller), known.receiver == receiver
        {
            return known.method
        }
        let method = find()
        var dropped = site.found?.method?.function
        site.found = MethodSite.Found(
            version: scopeVersion,
            caller: ObjectIdentifier(caller),
            receiver: receiver,
            method: method
        )
        if dropped !== method?.function { retire(&dropped) }
        return method
    }

    /// The method `site` calls on an instance of `type`: the one method of that name it has or
    /// inherits, which takes these arguments as written and is one the loop can run.
    private func plainMethod(
        _ site: MethodSite,
        of type: ClassType,
        from caller: Function
    ) -> MethodSite.Method? {
        if site.lookup.readsProperty {
            guard !Interpreter.namesSpecialMember(site.name),
                !type.allStored.contains(where: { $0.name == site.name }),
                let getter = type.computedProperty(site.name), !getter.isThrowing,
                getter.parameters.isEmpty, let code = compiled(getter), code.takesArgumentsAsWritten
            else { return nil }
            return method(getter, code, .asWritten, from: caller)
        }
        let methods: [Function]
        if case .signature(let key) = site.lookup {
            methods = type.method(site.name, signatureKey: key).map { [$0] } ?? []
        } else {
            let all = OverloadSet(name: site.name, candidates: type.allMethods(site.name))
            methods = narrowed(all, site.lookup.overload).candidates
        }
        guard methods.count == 1, case let method = methods[0], !method.isThrowing,
            let mapping = argumentMapping(of: method, labels: site.labels),
            let code = compiled(method), code.takesArgumentsAsWritten
        else { return nil }
        return self.method(method, code, mapping, from: caller)
    }

    /// The method `site` calls on a struct of the type of `record`, if it is the only one of that
    /// name, takes these arguments as written, and is one the loop can run (`Code.takesArgumentsAsWritten`).
    private func plainMethod(
        _ site: MethodSite,
        of record: Value.Record,
        from caller: Function
    ) -> MethodSite.Method? {
        if site.lookup.readsProperty {
            guard !Interpreter.namesSpecialMember(site.name), record[site.name] == nil,
                let type = structType(of: record), let getter = type.members.computed[site.name],
                !getter.isThrowing, getter.parameters.isEmpty, let code = compiled(getter),
                code.takesArgumentsAsWritten
            else { return nil }
            return method(getter, code, .asWritten, from: caller)
        }
        guard record[site.name] == nil, let type = structType(of: record),
            let all = type.members.methods[site.name],
            case let methods = narrowed(all, site.lookup.overload), methods.candidates.count == 1,
            case let method = methods.candidates[0], !method.isMutating || site.mayMutate,
            !method.isThrowing,
            let mapping = argumentMapping(of: method, labels: site.labels),
            let code = compiled(method), code.takesArgumentsAsWritten
        else { return nil }
        return self.method(method, code, mapping, from: caller)
    }

    /// The method the checker chose for `site` among those of its name an extension of `owner` adds,
    /// if it does not change its receiver, takes these arguments as written, and is one the loop can
    /// run. The receiver's type is no matter: the checker chose the method for it.
    private func chosenMethod(
        _ site: MethodSite,
        owner: String,
        overload: Int,
        from caller: Function
    ) -> MethodSite.Method? {
        guard let methods = typeExtensions[owner]?.methods[site.name],
            methods.candidates.indices.contains(overload),
            case let method = methods.candidates[overload], !method.isMutating, !method.isThrowing,
            let mapping = argumentMapping(of: method, labels: site.labels),
            let code = compiled(method), code.takesArgumentsAsWritten
        else { return nil }
        return self.method(method, code, mapping, from: caller)
    }

    private func method(
        _ function: Function,
        _ code: Code,
        _ mapping: [Int],
        from caller: Function
    ) -> MethodSite.Method {
        method(function, code, mapping.contains(-1) ? .placed(mapping) : .asWritten, from: caller)
    }

    private func method(
        _ function: Function,
        _ code: Code,
        _ arguments: CallSite.Arguments,
        from caller: Function
    ) -> MethodSite.Method {
        MethodSite.Method(
            function,
            code,
            arguments: arguments,
            sharesScopes: shares(function, with: caller)
        )
    }
}

extension Interpreter {
    /// Records at the site whether the next call by the same caller on the same type of struct is one the
    /// loop makes itself (`callMethod`): a method that undoes nothing as it returns, found for a struct,
    /// in the scopes the caller has.
    private func noteFastMethod(
        _ site: MethodSite,
        _ target: MethodTarget,
        from caller: Function,
        ownScope: Bool,
        extended: Bool
    ) {
        site.fast = nil
        // A method that changes a struct is one the loop calls where the receiver is a local or a global
        // that it can move into the cell of `self`, and not `self`.
        let changes = target.function.isMutating && !target.isClass
        // The receiver is moved into the cell of `self` or into its register.
        let holdsReceiver =
            switch target.code.selfStorage {
            case .cell, .inPlace(_, initializes: false): true
            default: false
            }
        switch site.lookup {
        case .superclass, .getter, .stored: return
        case .member, .extensionMethod, .signature: break
        }
        guard case .asWritten = target.method.arguments,
            !ownScope, target.method.sharesScopes, !extended,
            !target.code.usesSuper,
            changes
                ? !site.receiverIsSelf && holdsReceiver
                : !target.function.isMutating && !target.code.selfStorage.holdsCell,
            let found = site.found
        else { return }
        site.fast = MethodSite.FastMethod(
            version: found.version,
            caller: found.caller,
            receiver: found.receiver,
            function: .passUnretained(target.function),
            code: .passUnretained(target.code),
            changesReceiver: changes
        )
    }

    /// A call of a method the loop makes: when the site is one it can, the frame of the method is
    /// pushed and the cursor is that of its first instruction, and the caller's resumes after the code
    /// that makes the call the long way. False, with nothing done, otherwise.
    @inline(never)
    func enterMethod(
        _ site: MethodSite,
        _ operands: CallOperands,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Bool {
        let regs = stack.base + cursor.base
        let argumentBase = cursor.base + Int(operands.arguments)
        guard
            let target = try methodTarget(
                site,
                receiver: regs[Int(operands.receiver)],
                arguments: argumentBase,
                caller: cursor.function
            )
        else { return false }
        var storeIn: Binding.Cell?
        // A method of a global that changes it puts the struct back in the global's cell, if it is a `var`.
        if let global = site.global {
            guard
                case .cell(let cell, let isMutable) = variable(
                    of: global,
                    cursor.function,
                    cursor.code
                )
            else { return false }
            if target.function.isMutating && !target.isClass {
                guard isMutable else { return false }
                storeIn = cell
            }
        }
        try checkInterrupt()
        if case .placed(let mapping) = target.method.arguments {
            try placeArguments(mapping, of: target.function, at: argumentBase)
        }
        // A method whose body looks names up but has no register for `self` keeps the scope of its
        // own that it always had; any other runs in the scopes it captured.
        let ownScope = target.code.selfRegister == nil && target.code.looksUpNames
        let extended = task.scopes.count != cursor.code.capturedCount
        noteFastMethod(site, target, from: cursor.function, ownScope: ownScope, extended: extended)
        let saved: [Scope]? = ownScope || extended ? task.scopes : nil
        // A method of `self` that changes it puts the struct back in the cell of `self`.
        if site.receiverIsSelf, let register = cursor.code.selfRegister,
            case .object(let object) = stack.base[cursor.base + Int(register)].storage
        {
            storeIn = object as? Binding.Cell
        }
        let receiverValue = stack.base[cursor.base + Int(operands.receiver)]
        let back = writeBack(
            of: target,
            storeAt: cursor.base + Int(operands.receiver),
            storeIn: storeIn
        )
        let held: HeldSelf
        if ownScope {
            held = bindSelfInScope(
                receiverValue,
                of: target.function,
                mutable: target.isClass || target.function.isMutating,
                special: nil
            )
        } else {
            held = .receiver(receiverValue, as: target.code.selfStorage)
            if !target.method.sharesScopes || extended {
                setScopes(of: target.function, from: cursor.function, task)
            }
        }
        let ending = MethodExit.Ending.method(held.holder.holdsReceiver ? back : .none)
        // The cell of `self` holds the struct alone while the method changes it, so that it is changed
        // where it is; it goes back where it came from as the method returns or fails.
        if held.holder.holdsReceiver, back.changesReceiver {
            stack.base[cursor.base + Int(operands.receiver)] = .nothing
            back.store(.nothing, on: stack)
        }
        enterMethodFrame(
            MethodFrame(
                function: target.function,
                code: target.code,
                argumentBase: argumentBase,
                resumeAt: cursor.pc + Int(operands.offset),
                destination: cursor.base + Int(operands.dst),
                savedScopes: saved,
                held: held,
                ending: ending
            ),
            &cursor,
            stack
        )
        return true
    }
}

extension Interpreter {
    /// `value.name` that is not a stored field: a computed property's getter entered as a frame (nil),
    /// or what `member(_:of:)` gives.
    @inline(never)
    func readMember(
        _ site: MethodSite,
        _ name: String,
        _ operands: CallOperands,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) throws -> Value? {
        if try enterMethod(site, operands, &cursor, stack) { return nil }
        return try member(name, of: stack.base[cursor.base + Int(operands.receiver)])
    }
}

extension Interpreter {
    /// What returning from a method the loop called undoes, and, for an initializer, the value it gives:
    /// the class pushed for `super` is popped, and a struct the method changed goes back where the
    /// receiver came from.
    @inline(never)
    func finishMethod(_ exit: MethodExit, on stack: VMStack) throws -> Value? {
        if exit.popsOwner { task.owners.removeLast() }
        switch exit.ending {
        case .method(let back):
            if let value = exit.holder.value(on: stack) { back.store(value, on: stack) }
            return nil
        case .initializer(.structValue(let type)):
            guard let made = exit.holder.value(on: stack) else { return nil }
            return try madeStruct(of: type, from: made)
        case .initializer(.classInstance(let instance, let initializer, let saved)):
            defer { task.calledSuperInit = saved }
            try completeInitialization(of: instance, by: initializer)
            try checkAllSet(instance)
            return .object(instance)
        }
    }

    /// The struct an initializer of `type` left in the cell of `self`: the fields set in the order the
    /// type declares them are the value as they are, and the rest are put in that order.
    private func madeStruct(of type: StructType, from value: Value) throws -> Value {
        guard let made = value.record else {
            throw RuntimeError("\(type.name).init must leave self a \(type.name)")
        }
        if made.hasKeys(type.storedNames) { return Value(record: made) }

        var record = Value.Record(typeRef: type.typeRef, capacity: type.stored.count)
        for property in type.stored {
            guard let value = made[property.name] else {
                throw RuntimeError("\(type.name).init must set '\(property.name)'")
            }
            record.appendDistinct(property.name, value)
        }
        return Value(record: record)
    }

    /// An error left a method's frame: what it pushed is undone, and what a method changed of its
    /// receiver before it failed is kept, as Swift keeps it. An initializer makes nothing.
    func abandonMethod(_ exit: MethodExit, on stack: VMStack) {
        if exit.popsOwner { task.owners.removeLast() }
        switch exit.ending {
        case .method(let back):
            if let value = exit.holder.value(on: stack) { back.store(value, on: stack) }
        case .initializer(.classInstance(_, _, let saved)):
            task.calledSuperInit = saved
        case .initializer(.structValue):
            _ = exit.holder.value(on: stack)
        }
    }

    /// Where what a method changed of a struct goes back to: the cell of the global or of the caller's
    /// `self` the receiver came from, or the register it was in. Nothing for a method that does not
    /// change it, or a class's.
    func writeBack(
        of target: MethodTarget,
        storeAt: Int,
        storeIn: Binding.Cell?
    ) -> MethodExit.WriteBack {
        guard target.function.isMutating, !target.isClass else { return .none }
        return storeIn.map(MethodExit.WriteBack.cell) ?? .register(storeAt)
    }

    /// In the frame of a method, the scope that binds `self` by name, which what looks names up
    /// (a tree node, a closure) finds it in: made the first time, and kept until the method returns.
    @inline(__always)
    func ensureSelfScope(_ function: Function, _ code: Code, base: Int, on stack: VMStack) {
        if code.selfRegister != nil { makeSelfScope(function, code, base: base, on: stack) }
    }

    func makeSelfScope(_ function: Function, _ code: Code, base: Int, on stack: VMStack) {
        guard let register = code.selfRegister, task.scopes.count == function.captured.count
        else { return }
        let held = stack.base[base + Int(register)]
        var binding: Binding
        if case .inPlace(_, let initializes) = code.selfStorage {
            // The struct stays in its register; `withSelfInScope` puts it in this cell while what looks
            // it up runs.
            binding = Binding(
                value: .nothing,
                mutable: true,
                special: initializes ? .initializing : nil
            )
        } else if !code.selfStorage.holdsCell {
            // The value of `self` was put in the register; a cell of its own is made for the scope.
            var mutable = false
            if case .object(is ClassInstance) = held.storage { mutable = true }
            binding = Binding(value: held, mutable: mutable)
        } else {
            guard case .object(let object) = held.storage, let cell = object as? Binding.Cell else {
                return
            }
            let initializing = if case .initializing = code.selfStorage { true } else { false }
            var mutable = function.isMutating || initializing
            if case .object(is ClassInstance) = cell.value.storage { mutable = true }
            binding = Binding(cell: cell, mutable: mutable)
            if initializing { binding.special = .initializing }
        }
        var table = BindingTable(capacity: 1)
        table["self"] = binding
        task.scopes = function.captured + [Scope(table: table)]
    }

    /// Runs `body`, which looks names up, with the scope that binds `self` made. For a struct held in
    /// its register (`Code.SelfStorage.inPlace`), the value is in that scope's cell while `body` runs
    /// and back in the register after, however `body` ends, so that what it changes by name is kept.
    @inline(__always)
    func withSelfInScope<Result>(
        _ function: Function,
        _ code: Code,
        base: Int,
        on stack: VMStack,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard case .inPlace(let register, _) = code.selfStorage else {
            ensureSelfScope(function, code, base: base, on: stack)
            return try body()
        }
        makeSelfScope(function, code, base: base, on: stack)
        guard let cell = task.scopes.last?.bindings["self"]?.cell else { return try body() }

        let slot = base + Int(register)
        cell.value = stack.base[slot]
        stack.base[slot] = .nothing
        defer {
            // The stack may have moved while `body` ran, so the register is found again by index.
            stack.base[slot] = cell.value
            cell.value = .nothing
        }
        return try body()
    }
}

extension Interpreter {
    /// Pushes the frame of a method or an initializer and moves the cursor to its first instruction:
    /// what every call of one the loop makes does, whatever made the receiver.
    @inline(__always)
    func enterMethodFrame(
        _ frame: consuming MethodFrame,
        _ cursor: inout VMCursor,
        _ stack: VMStack
    ) {
        // The class is pushed for `super`, which only a body that names it asks for.
        let owner = superclassOwner(of: frame.function, frame.code)
        if let owner { task.owners.append(owner) }
        task.callDepth += 1

        stack.push(
            VMCaller(
                code: cursor.code,
                function: cursor.function,
                callee: frame.function,
                pc: frame.resumeAt,
                base: cursor.base,
                destination: frame.destination,
                isMethod: true
            ),
            scopes: frame.savedScopes
        )
        stack.methodExits.append(
            MethodExit(holder: frame.held.holder, popsOwner: owner != nil, ending: frame.ending)
        )

        stack.ensure(frame.argumentBase + frame.code.frameSize)
        stack.top = frame.argumentBase + frame.code.frameSize
        cursor = VMCursor(
            function: frame.function,
            code: frame.code,
            base: frame.argumentBase,
            pc: 0,
        )
        if let register = frame.code.selfRegister, let value = frame.held.register {
            stack.base[frame.argumentBase + Int(register)] = value
        }
    }

    /// The class a call of `function` pushes for `super`: its own, for a body that names `super`.
    func superclassOwner(of function: Function, _ code: Code) -> ClassType? {
        code.usesSuper && code.hasOwner ? function.owner : nil
    }

    /// `self` bound by name in a scope of the call's own, after the scopes `function` captured: for a
    /// body that looks names up and has no register of `self`.
    func bindSelfInScope(
        _ receiver: Value,
        of function: Function,
        mutable: Bool,
        special: Binding.Special?
    ) -> HeldSelf {
        let binding = Binding(value: receiver, mutable: mutable, special: special)
        // A scope made for a call is seen by nothing made before it, so the names are not changed.
        var table = BindingTable(capacity: 1)
        table["self"] = binding
        var inside = function.captured
        inside.append(Scope(table: table))
        task.scopes = inside
        return HeldSelf(register: nil, holder: .cell(binding.cell))
    }
}
