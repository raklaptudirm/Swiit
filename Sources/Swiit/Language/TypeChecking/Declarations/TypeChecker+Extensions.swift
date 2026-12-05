import Foundation

/// What extensions add to a type: members, and the protocols it conforms to by them.
struct ExtensionLayer {
    var members = MemberSet()
    var conformances: [String] = []

    /// Adds what `other` adds, after this: methods of one name go on as further overloads.
    mutating func merge(_ other: ExtensionLayer) {
        members.merge(other.members)
        conformances += other.conformances
    }
}

extension TypeChecker {
    // MARK: Extensions

    /// What names a type extensions can add to: `Int`, `Array`, a struct's own name.
    func extensionKey(of type: TypeExpression) -> String? {
        if let name = ImplementedType.Representation(type)?.name { return name }
        return type.swiftType?.name
    }

    /// What the type parameters of `base`'s type stand for in it: a generic type's are its type
    /// arguments, in order (`Stack<Int>` binds `Element` to `Int`, `[String: Int]` binds `Key` and
    /// `Value`).
    func typeArguments(of base: TypeExpression) -> [String: TypeExpression] {
        if let element = base.arrayElement { return ["Element": element] }
        if let (key, value) = base.dictionaryTypes { return ["Key": key, "Value": value] }
        guard let (name, arguments) = base.genericParts else { return [:] }
        if let parameters = describe(named: name)?.typeParameters, !parameters.isEmpty {
            return Dictionary(zip(parameters, arguments), uniquingKeysWith: { first, _ in first })
        }
        return bridged(base)?.1 ?? [:]
    }

    /// What extensions add to a type, and what the extensions of the protocols it conforms to give
    /// as defaults. A conformance of Swift's that asks something of the type's `arguments` is
    /// one it has when they meet it; what they don't bind asks nothing.
    func extensionLayer(
        forKey key: String,
        arguments: [String: TypeExpression] = [:]
    ) -> ExtensionLayer? {
        var info = ownExtensionLayer(forKey: key)
        for proto in conformedProtocols(ofKey: key, arguments: arguments) {
            guard let defaults = ownExtensionLayer(forKey: proto) else { continue }
            if var existing = info {
                existing.merge(defaults); info = existing
            } else {
                info = defaults
            }
        }
        // A subclass has what the extensions of its superclasses add, and the defaults of the
        // protocols they conform to.
        if let parent = structInfo(named: key)?.superclass, parent != key,
            let inherited = extensionLayer(forKey: parent)
        {
            if var existing = info {
                existing.merge(inherited); info = existing
            } else {
                info = inherited
            }
        }
        return info
    }

    /// The protocols the type named `key` conforms to, by its declaration, its extensions or Swift's,
    /// with those they take in, each once.
    func conformedProtocols(
        ofKey key: String,
        arguments: [String: TypeExpression] = [:]
    ) -> [String] {
        let declared =
            (structInfo(named: key)?.conformances ?? enumInfo(named: key)?.conformances ?? [])
            + (ownExtensionLayer(forKey: key)?.conformances ?? [])
            + bridgedProtocols(named: key, arguments: arguments)
        var seen: Set<String> = [key]
        return declared.flatMap(protocolClosure).filter { seen.insert($0).inserted }
    }

    /// What a member of a value of `written` has for the type parameters it is written with: the
    /// type's own arguments (`Element` of `[Int]`), `Self`, and the associated types of the
    /// protocols it conforms to, whose extensions write their members with them (`Element` of a
    /// String is Character).
    func memberBindings(of written: TypeExpression) -> [String: TypeExpression] {
        var bindings = typeArguments(of: written)
        let base = erased(written)
        if bindings["Self"] == nil { bindings["Self"] = base }
        guard let key = extensionKey(of: base) else { return bindings }
        for proto in conformedProtocols(ofKey: key) {
            for name in protocolInfo(named: proto)?.associatedTypes ?? []
            where bindings[name] == nil {
                if let type = associatedType(name, of: base) { bindings[name] = type }
            }
        }
        return bindings
    }

    /// The protocols of Swift's that a type of Swift's conforms to, which extensions of those give
    /// it members for; a type the program declares is not one of those.
    func bridgedProtocols(
        named key: String,
        arguments: [String: TypeExpression] = [:]
    ) -> [String] {
        guard structInfo(named: key) == nil, enumInfo(named: key) == nil,
            protocolInfo(named: key) == nil, let type = interpreter.bridged[key]
        else { return [] }
        return type.conformanceNames.filter { bridgedConforms(type, arguments, to: $0) }.sorted()
    }

    func ownExtensionLayer(forKey key: String) -> ExtensionLayer? {
        var info = localExtensions[key]
        if let members = interpreter.typeExtensions[key] {
            var runtime = ExtensionLayer()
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
                runtime.members.properties[name] = MemberProperty(
                    type: declaredType(function.returnType, of: name),
                    isSettable: members.setters[name] != nil,
                    stored: nil
                )
            }
            runtime.members.methods = signatures(members.methods)
            for property in members.staticProperties {
                runtime.members.staticProperties[property.name] = MemberProperty(
                    staticDeclaration: property
                )
            }
            runtime.members.staticMethods = signatures(members.staticMethods)
            if let initializers = members.initializers {
                runtime.members.initializers = initializers.candidates.enumerated()
                    .map { index, function in
                        var made = signature(function)
                        made.returns = initializedType(key, failable: function.isFailable)
                        made.index = index
                        return made
                    }
            }
            for (index, getter) in members.subscriptGetters.enumerated() {
                runtime.members.subscripts.append(
                    Signature(
                        name: "subscript",
                        parameters: getter.parameters,
                        returns: declaredType(getter.returnType, of: "subscript"),
                        index: index
                    )
                )
                runtime.members.subscriptSettable.append(false)
            }
            runtime.conformances = members.conformances
            // Those declared before come first, as the interpreter keeps them.
            if let local = info { runtime.merge(local) }
            info = runtime
        }
        // Each method where the interpreter keeps it: this extension's, at its position.
        guard var layer = info else { return nil }
        layer.members.methods = layer.members.methods.mapValues { signatures in
            signatures.map {
                var signature = $0
                signature.declarer = .extension(of: key, overload: signature.index)
                return signature
            }
        }
        return layer
    }

    /// Notes what an extension adds, so what is checked before its body can use it.
    func registerExtension(_ decl: ExtensionDecl) {
        var info = ExtensionLayer()
        let members = decl.members
        func signatures(_ declared: [FunctionDecl]) -> [String: [Signature]] {
            var result: [String: [Signature]] = [:]
            for method in declared {
                var signature = Signature(
                    name: method.name,
                    parameters: method.parameters,
                    returns: method.returnType ?? .void,
                    isMutating: method.isMutating,
                    isThrowing: method.isThrowing,
                    effect: method.effect
                )
                signature.index = result[method.name]?.count ?? 0
                result[method.name, default: []].append(signature)
            }
            return result
        }
        for property in members.properties where property.getter != nil {
            info.members.properties[property.name] = MemberProperty(
                type: declaredType(property.type, of: property.name),
                isSettable: property.setter != nil,
                stored: nil
            )
        }
        info.members.methods = signatures(members.methods)
        for property in members.staticProperties {
            info.members.staticProperties[property.name] = MemberProperty(
                staticDeclaration: property
            )
        }
        info.members.staticMethods = signatures(members.staticMethods)
        for (index, declared) in members.subscripts.enumerated() {
            info.members.subscripts.append(
                Signature(
                    name: "subscript",
                    parameters: declared.parameters,
                    returns: declared.returnType,
                    index: index
                )
            )
            info.members.subscriptSettable.append(false)
        }
        info.conformances = decl.conformances
        info.members.initializers = members.initializers.map { initializer in
            Signature(
                name: "\(decl.typeName).init",
                parameters: initializer.parameters,
                returns: initializedType(decl.typeName, failable: initializer.isFailable),
                isMutating: true,
                isThrowing: initializer.isThrowing,
                generics: initializer.generics
            )
        }
        if var existing = localExtensions[decl.typeName] {
            existing.merge(info); localExtensions[decl.typeName] = existing
        } else {
            localExtensions[decl.typeName] = info
        }
    }

    /// The type `self` is in an extension of the type named `key`: generic over its type parameters
    /// (`Stack<Element>`, `[Element]`), as in its declaration.
    func selfType(
        ofExtensionOf key: String,
        generics: [Symbol.GenericParameter]
    ) throws -> TypeExpression {
        let parameters = generics.map(\.name).filter { !$0.contains(".") }
            .map(TypeExpression.parameter)
        if interpreter.bridged[key] != nil, !parameters.isEmpty {
            return TypeExpression.spelled(key, parameters) ?? .named(key, parameters)
        }
        if let type = interpreter.bridged[key]?.representation.type { return type }
        if structInfo(named: key) != nil || enumInfo(named: key) != nil {
            return .declared(key, generic: describe(named: key)?.typeParameters ?? [])
        }
        // A protocol's: whatever type conforms, `Self`, which `extensionGenerics` declares.
        if protocolInfo(named: key) != nil { return .parameter("Self") }
        if interpreter.bridged[key] != nil { return .named(key) }
        throw TypeError("can't extend '\(key)': it isn't a type Swiit knows")
    }

    /// What an initializer an extension adds to the type named `key` makes: the type, over its
    /// own type parameters (`Result<Success, Failure>`), which a call binds.
    private func initializedType(_ key: String, failable: Bool) -> TypeExpression {
        let made = TypeExpression.declared(
            key,
            generic: (structInfo(named: key) ?? enumInfo(named: key))?.typeParameters ?? []
        )
        return failable ? .optional(made) : made
    }

    /// The type parameters an extension's bodies are generic over: its own, and in an extension of
    /// a protocol, `Self`, which conforms to it, whose associated types are the ones its members
    /// name (`Self.Element` is `Element`).
    func extensionGenerics(_ decl: ExtensionDecl) -> [Symbol.GenericParameter] {
        guard protocolInfo(named: decl.typeName) != nil else { return decl.generics }
        let conforming = Symbol.GenericParameter(
            name: "Self",
            constraints: [.conforms(to: .named(decl.typeName))]
        )
        let associated = decl.generics.filter { !$0.name.contains(".") }
            .map {
                Symbol.GenericParameter(
                    name: "Self." + $0.name,
                    constraints: [.equals(.parameter(.init($0.name)))]
                )
            }
        return decl.generics + [conforming] + associated
    }

    func checkExtension(_ decl: inout ExtensionDecl) throws {
        let selfType = try selfType(ofExtensionOf: decl.typeName, generics: decl.generics)
        genericContexts.append(extensionGenerics(decl))
        defer { genericContexts.removeLast() }
        var members = decl.members
        for index in members.staticProperties.indices {
            let property = members.staticProperties[index]
            if let getter = property.getter {
                var function = FunctionDecl(
                    name: property.name,
                    parameters: [],
                    returnType: property.type,
                    body: getter
                )
                try checkFunction(&function)
                members.staticProperties[index].getter = function.body
            } else if var value = property.defaultValue {
                if let type = property.type {
                    try expect(&value, type, "\(decl.typeName).\(property.name)'s value")
                } else {
                    // Its type is its value's, which the rest of the extension can now use.
                    members.staticProperties[index].type = try typeOf(&value)
                    localExtensions[decl.typeName]?.members.staticProperties[property.name] =
                        MemberProperty(staticDeclaration: members.staticProperties[index])
                }
                members.staticProperties[index].defaultValue = value
            }
        }
        for index in members.properties.indices {
            let property = members.properties[index]
            guard let getter = property.getter else { continue }
            var function = FunctionDecl(
                name: property.name,
                parameters: [],
                returnType: property.type,
                body: getter
            )
            try checkFunction(&function, self: selfType)
            members.properties[index].getter = function.body
            if let body = property.setter {
                var setter = FunctionDecl(
                    name: property.name,
                    parameters: [
                        Parameter(
                            name: property.setterName,
                            type: declaredType(property.type, of: property.name)
                        )
                    ],
                    returnType: nil,
                    body: body
                )
                try checkFunction(&setter, self: selfType, mutating: true)
                members.properties[index].setter = setter.body
            }
        }
        for index in members.methods.indices {
            var function = members.methods[index]
            try checkFunction(&function, self: selfType, mutating: function.isMutating)
            members.methods[index].body = function.body
        }
        for index in members.subscripts.indices {
            let declared = members.subscripts[index]
            var getter = FunctionDecl(
                name: "subscript",
                parameters: declared.parameters,
                returnType: declared.returnType,
                body: declared.getter
            )
            try checkFunction(&getter, self: selfType)
            members.subscripts[index].getter = getter.body
        }
        for index in members.staticMethods.indices {
            var function = members.staticMethods[index]
            try checkFunction(&function)
            members.staticMethods[index].body = function.body
        }
        for index in members.initializers.indices {
            var function = members.initializers[index]
            function.name = "init"
            try checkFunction(&function, self: selfType, initializing: true)
            members.initializers[index].body = function.body
        }
        decl.members = members
        // What Swift derives, an extension doesn't make again: the type's declaration did.
        try checkConformances(
            of: decl.typeName,
            to: decl.conformances,
            derived: TypeChecker.derivedConformances
        ) { _ in }
    }

    /// Whether the type has a member by that name, for a bare name inside it to mean `self`'s.
    func hasMember(_ type: TypeExpression, named name: String) -> Bool {
        // A type's own, or for a type parameter (`Self` in an extension of a protocol), what its
        // constraints give it.
        if describedTypes(of: type).contains(where: { $0.instanceMember(name) != nil }) {
            return true
        }
        if type.plainName != nil { return false }
        if let (bridgedType, _) = bridged(type) {
            return bridgedType.lowered.contains { !$0.isStatic && $0.name == name }
        }
        return false
    }
}
