import Foundation

extension TypeChecker {
    // MARK: Names

    func lookup(_ name: String) -> ScopeEntry? {
        for scope in scopes.reversed() {
            if let symbol = scope[name] { return symbol }
        }
        guard let binding = interpreter.lookup(name) else { return nil }
        if binding.isComputed {
            return .variable(
                interpreter.checkerMemory.globalTypes[name] ?? .unknown,
                mutable: false
            )
        }
        switch binding.value.storage {
        case .object(let type as StructType):
            let key = ObjectIdentifier(type)
            if let profile = typeProfiles[key] { return .structType(profile) }
            let profile = structInfo(type)
            typeProfiles[key] = profile
            return .structType(profile)
        case .object(let type as ClassType):
            // What an earlier program declared is read as it was declared.
            guard let declaration = type.source else {
                return .variable(.unknown, mutable: false)
            }
            var parent: TypeProfile?
            if let superclass = type.superclass,
                case .structType(let info)? = lookup(superclass.name)
            {
                parent = info
            }
            let key = ObjectIdentifier(type)
            if let profile = typeProfiles[key] { return .structType(profile) }
            guard
                let info = try? classInfo(
                    declaration,
                    superclass: parent,
                    conformances: type.conformances
                )
            else { return .variable(.unknown, mutable: false) }
            typeProfiles[key] = info
            return .structType(info)
        case .object(let type as Value.EnumCase.Enumeration):
            let key = ObjectIdentifier(type)
            if let profile = typeProfiles[key] { return .enumType(profile) }
            let profile = enumInfo(type)
            typeProfiles[key] = profile
            return .enumType(profile)
        case .object(let type as ProtocolType):
            let key = ObjectIdentifier(type)
            if let profile = typeProfiles[key] { return .protocolType(profile) }
            let profile = protocolInfo(type.source)
            typeProfiles[key] = profile
            return .protocolType(profile)
        case .object(let type as NativeTypeName):
            return .swiftType(type.name)
        // Declared with `func`: a `let` that holds a function is a value, whose type has no labels.
        case .function(let set as OverloadSet) where binding.isFunction:
            return .functions(
                set.candidates.enumerated()
                    .map { index, function in
                        var signature = signature(function)
                        signature.index = index
                        return signature
                    }
            )
        // A function a host bound with `set`: it is called as the function it is, with its
        // signature checked, as one a script declares. (A `var` holding a closure may be assigned
        // another, so it stays a value.)
        case .function(let function as Function)
        where !binding.mutable && interpreter.checkerMemory.globalTypes[name] == nil
            && function.name == name:
            return .functions([signature(function)])
        default:
            return .variable(
                interpreter.checkerMemory.globalTypes[name] ?? type(of: binding.value),
                mutable: binding.mutable
            )
        }
    }

    /// Whether `name` is a protocol, which is how a host describes the type of its objects.
    func isProtocolType(_ name: String) -> Bool {
        if case .protocolType? = lookup(name) { true } else { false }
    }

    func signature(_ function: Function) -> Signature {
        // A builtin made in code that hasn't declared its result isn't known; a function written
        // as Swift without `->` returns nothing, a declaration a host gives a body to included.
        let returns =
            function.returnType ?? (function.isBuiltin && !function.isPrelude ? .unknown : .void)
        var made = Signature(
            name: function.name ?? "closure",
            parameters: function.parameters,
            returns: returns,
            isMutating: function.isMutating,
            isThrowing: function.isThrowing,
            isRethrowing: function.isRethrowing,
            effect: function.effect,
            generics: function.generics
        )
        made.typeParameters = function.typeParameters
        made.flattensResult = function.flattensResult
        made.attributes = function.attributes
        made.documentation = function.documentation
        return made
    }

    func structInfo(named name: String) -> TypeProfile? {
        if case .structType(let info)? = lookup(name) { return info }
        return nil
    }

    func enumInfo(named name: String) -> TypeProfile? {
        if case .enumType(let info)? = lookup(name) { return info }
        return nil
    }

    func structInfo(_ type: StructType) -> TypeProfile {
        func signatures(_ sets: [String: OverloadSet]) -> [String: [Signature]] {
            sets.mapValues { set in
                set.candidates.enumerated()
                    .map { index, method in
                        var signature = signature(method)
                        signature.index = index
                        return signature
                    }
            }
        }
        var profile = TypeProfile(name: type.name, kind: .structure)
        profile.conformances = type.conformances
        profile.typeParameters = type.typeParameters
        profile.isDynamicMemberLookup = type.isDynamicMemberLookup
        profile.memberwise = Signature(
            name: type.name,
            parameters: type.memberwise.parameters,
            returns: .declared(type.name, generic: type.typeParameters)
        )
        for property in type.stored {
            profile.declared.properties[property.name] = MemberProperty(
                type: property.type ?? .unknown,
                isSettable: property.mutable,
                stored: property
            )
        }
        for (name, getter) in type.members.computed where profile.declared.properties[name] == nil {
            profile.declared.properties[name] = MemberProperty(
                type: getter.returnType ?? .unknown,
                isSettable: type.members.setters[name] != nil,
                stored: nil
            )
        }
        profile.declared.methods = signatures(type.members.methods)
        let made = TypeExpression.declared(type.name, generic: type.typeParameters)
        profile.declared.initializers =
            type.members.initializers?.candidates.enumerated()
            .map { index, initializer in
                Signature(
                    name: initializer.name ?? type.name,
                    parameters: initializer.parameters,
                    returns: initializer.isFailable ? .optional(made) : made,
                    isMutating: true,
                    isThrowing: initializer.isThrowing,
                    index: index
                )
            } ?? []
        for property in type.members.staticProperties {
            profile.declared.staticProperties[property.name] = MemberProperty(
                staticDeclaration: property
            )
        }
        profile.declared.staticMethods = signatures(type.members.staticMethods)
        for (index, getter) in type.members.subscriptGetters.enumerated() {
            profile.subscripts.append(
                Signature(
                    name: "subscript",
                    parameters: getter.parameters,
                    returns: getter.returnType ?? .unknown,
                    index: index
                )
            )
            profile.subscriptSettable.append(type.members.subscriptSetters[index] != nil)
        }
        return profile
    }

    func enumInfo(_ type: Value.EnumCase.Enumeration) -> TypeProfile {
        let payloads = type.payloadTypes
        var profile = TypeProfile(name: type.name, kind: .enumeration)
        profile.cases = type.cases.map { enumCase in
            (
                enumCase.name,
                zip(
                    enumCase.labels,
                    payloads[enumCase.name] ?? enumCase.labels.map { _ in .unknown }
                )
                .map { AssociatedValue(label: $0, type: $1) }
            )
        }
        profile.rawType =
            switch type.cases.first?.rawValue?.storage {
            case .int?: .int
            case .string?: .string
            case .double?: .double
            default: nil
            }
        // What a script's enum declares, or what a host's conforms to in Swift.
        profile.conformances = type.conformances
        profile.typeParameters = type.typeParameters
        if let members = interpreter.enumMembers(of: type) {
            func signatures(_ sets: [String: OverloadSet]) -> [String: [Signature]] {
                sets.mapValues { set in
                    set.candidates.enumerated()
                        .map { index, method in
                            var signature = signature(method)
                            signature.index = index
                            return signature
                        }
                }
            }
            for (name, function) in members.computed {
                profile.declared.properties[name] = MemberProperty(
                    type: function.returnType ?? .unknown,
                    isSettable: false,
                    stored: nil
                )
            }
            profile.declared.methods = signatures(members.methods)
            for property in members.staticProperties {
                profile.declared.staticProperties[property.name] = MemberProperty(
                    staticDeclaration: property
                )
            }
            profile.declared.staticMethods = signatures(members.staticMethods)
            profile.declared.initializers =
                members.initializers?.candidates.enumerated()
                .map { index, initializer in
                    Signature(
                        name: initializer.name ?? type.name,
                        parameters: initializer.parameters,
                        returns: initializer.isFailable
                            ? .optional(.named(type.name)) : .named(type.name),
                        isMutating: true,
                        isThrowing: initializer.isThrowing,
                        index: index
                    )
                } ?? []
        }
        profile.addSynthesizedEnumMembers()
        return profile
    }
}
