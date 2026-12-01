import Foundation

// Reading and setting the stored fields of structs and instances where they are, as the loop does
// itself.

extension Interpreter {
    /// Sets the field a site names of the struct `local` holds, in place, when its type allows that
    /// and `value` is of the kind the field holds. False, with nothing changed, otherwise.
    @inline(__always)
    func setMember(
        _ site: MemberSite,
        _ local: inout Value,
        _ op: BinaryOperator?,
        _ value: Value
    ) -> Bool {
        if site.initializing { return setInitialMember(site, &local, op, value) }
        // Nothing here holds the struct while it is set, so that it is set where it is.
        if let typeRef = local.structTypeRef {
            guard site.mutatesStruct, let receiver = ReceiverType(typeRef) else { return false }
            // Found from the value where it is: a copy would make the set copy the struct.
            let field = field(of: site, receiver) {
                local.record.map { isDirectlySettable($0, site.name) } == true ? .direct : .general
            }
            guard case .direct = field else { return false }
            return local.setField(site.name, op, value)
        }
        if case .object(let object) = local.storage, let instance = object as? ClassInstance {
            return setField(site, of: instance, op, value)
        }
        return false
    }

    /// `setMember` of the value a cell holds.
    func setMember(
        _ site: MemberSite,
        in cell: Binding.Cell,
        _ op: BinaryOperator?,
        _ value: Value
    ) -> Bool {
        var held = cell.value
        // A class's instance is changed where it is, and not moved out of the cell.
        if case .object = held.storage { return setMember(site, &held, op, value) }
        cell.value = .nothing
        defer { cell.value = held }
        return setMember(site, &held, op, value)
    }

    /// Sets a stored field of a class's instance where it is, when the class has no setter or observer
    /// for it, it is a `var`, and `value` is of the kind it holds.
    private func setField(
        _ site: MemberSite,
        of instance: ClassInstance,
        _ op: BinaryOperator?,
        _ value: Value
    ) -> Bool {
        let type = instance.type
        let field = field(of: site, .instance(ObjectIdentifier(type))) {
            type.setter(site.name) == nil && type.observer(site.name) == nil
                && type.property(site.name)?.mutable == true ? .direct : .general
        }
        guard case .direct = field, let old = instance.storage[site.name],
            let new = Value.combined(old, op, value)
        else { return false }
        instance.storage[site.name] = new
        return true
    }
}

extension Value {
    /// Sets the stored field `name` of this struct to `value`, or to the result of `op` on what it
    /// holds and `value`, when the field holds a number, a Bool or a string and `value` is of that
    /// kind. The struct is changed where it is, not copied. False, with nothing changed, otherwise.
    mutating func setField(_ name: String, _ op: BinaryOperator?, _ value: Value) -> Bool {
        guard case .structure(var structure) = storage, let old = structure[name],
            let result = Value.combined(old, op, value)
        else { return false }
        storage = .nothing
        structure[name] = result
        storage = .structure(structure)
        return true
    }
}

extension Interpreter {
    /// Whether the field `name` of a value of the struct type of `record` may be set where it is: the
    /// tree evaluator's own conditions for changing a place in place (`plainPlace`).
    private func isDirectlySettable(_ record: Value.Record, _ name: String) -> Bool {
        guard let type = structType(of: record), type.members.setters[name] == nil,
            type.observers[name] == nil, let property = type.property(name), property.mutable
        else { return false }
        return extensionChain(of: Value(Value.Storage.structure(Value.Structure(record))))
            .allSatisfy { $0.setters[name] == nil }
    }
}

extension Interpreter {
    /// `self.name = value` in an initializer, of a struct or a class's instance: the field is set where
    /// it is, made if it is not there yet, with the value conformed to the type it is declared with, as
    /// the general assignment of an initializer does. A compound assignment is for a field that holds a
    /// number of the kind already. False, with nothing changed, where the general one is needed.
    func setInitialMember(
        _ site: MemberSite,
        _ local: inout Value,
        _ op: BinaryOperator?,
        _ value: Value
    ) -> Bool {
        // The struct is not held here while it is set, so that it is set where it is.
        if let typeRef = local.structTypeRef {
            guard let receiver = ReceiverType(typeRef) else { return false }
            let field = field(of: site, receiver) {
                let type = local.record.flatMap { structType(of: $0) }
                guard let type, type.members.setters[site.name] == nil,
                    let property = type.property(site.name),
                    extensionChain(of: local).allSatisfy({ $0.setters[site.name] == nil })
                else { return .general }
                return MemberSite.Field(declaring: property.type)
            }
            guard let stored = initialValue(field, op, value) else { return false }
            return local.setStoredField(site.name, stored)
        }
        switch local.storage {
        case .object(let object):
            guard let instance = object as? ClassInstance else { return false }
            let type = instance.type
            let field = field(of: site, .instance(ObjectIdentifier(type))) {
                guard type.setter(site.name) == nil, let property = type.property(site.name),
                    !property.isWeak, !property.isLazy
                else { return .general }
                return MemberSite.Field(declaring: property.type)
            }
            guard let stored = initialValue(field, op, value) else { return false }
            if op != nil, instance.storage[site.name] == nil { return false }
            instance.storage[site.name] = stored
            return true
        default:
            return false
        }
    }

    /// What a field an initializer sets holds after `op` and `value`, conformed to its declared type;
    /// nil where the general assignment sets it.
    private func initialValue(
        _ field: MemberSite.Field,
        _ op: BinaryOperator?,
        _ value: Value
    ) -> Value? {
        guard op == nil else { return nil }
        switch field {
        case .direct: return value
        case .declared(let declared):
            return declared.kind.accepts(value) ? value : conform(value, to: declared.type)
        case .general: return nil
        }
    }

    /// How a site sets the field in values of this type, found while the names stay as they were;
    /// else what `find` finds, which the site keeps.
    @inline(__always)
    private func field(
        of site: MemberSite,
        _ receiver: ReceiverType,
        _ find: () -> MemberSite.Field
    ) -> MemberSite.Field {
        // Each part read where it is: a copy of the whole would count its field's reference.
        if site.found?.version == scopeVersion, site.found?.receiver == receiver,
            let field = site.found?.field
        {
            return field
        }
        let field = find()
        site.found = MemberSite.Found(version: scopeVersion, receiver: receiver, field: field)
        return field
    }
}

extension Value {
    /// Sets the field `name` of this struct to `value`, adding it if it is not there. In place.
    mutating func setStoredField(_ name: String, _ value: Value) -> Bool {
        guard case .structure(var structure) = storage else { return false }
        storage = .nothing
        structure[name] = value
        storage = .structure(structure)
        return true
    }
}

extension Value {
    /// The type of the struct this is, if it is one: found without holding the struct.
    var structTypeRef: TypeRef? {
        if case .structure(let structure) = storage { return structure.typeRefIfAny }
        return nil
    }
}

extension Interpreter {
    /// `value.name` when it is a stored field of a struct or of a class's instance, read where it is as
    /// `member(_:of:)` reads it first.
    @inline(__always)
    func storedField(_ name: String, of value: Value) -> Value? {
        switch value.storage {
        case .structure(let structure):
            return structure[name]
        case .object(let object):
            if let instance = object as? ClassInstance, let stored = instance.storage[name] {
                return read(stored)
            }
            return nil
        default:
            return nil
        }
    }
}

extension Value {
    /// What a field or an element holding `old` is set to by `value`, or by `old op value`: `value`, or
    /// what the operator gives, when both are of one plain kind and the result is of that kind too.
    /// Nil for any other, which needs the conversion or the operator the general assignment has, and
    /// for an operation that fails, which the general assignment then fails as it does.
    static func combined(_ old: Value, _ op: BinaryOperator?, _ value: Value) -> Value? {
        switch (old.storage, value.storage) {
        case (.int, .int), (.double, .double), (.bool, .bool), (.string, .string):
            guard let op else { return value }
            guard let done = (try? plainOperation(op, old, value)) ?? nil,
                done.isOfPlainKind(of: old)
            else { return nil }
            return done
        default:
            return nil
        }
    }

    /// Whether this is of the plain kind `other` is: an Int, a Double, a Bool or a String.
    private func isOfPlainKind(of other: Value) -> Bool {
        switch (storage, other.storage) {
        case (.int, .int), (.double, .double), (.bool, .bool), (.string, .string): true
        default: false
        }
    }
}

extension MemberSite.Field {
    /// A field an initializer sets where it is: conformed to the type it is declared with, if any.
    init(declaring type: TypeExpression?) {
        self = type.map { .declared(MemberSite.Declared($0)) } ?? .direct
    }
}
