import Foundation

extension TypeChecker {
    // MARK: Protocols

    func protocolInfo(_ decl: ProtocolDecl) -> TypeProfile {
        func signatures(_ declared: [FunctionDecl]) -> [String: [Signature]] {
            var result: [String: [Signature]] = [:]
            for method in declared {
                var signature = Signature(
                    name: method.name,
                    parameters: method.parameters,
                    returns: method.returnType ?? .void,
                    isMutating: method.isMutating,
                    isThrowing: method.isThrowing,
                    effect: method.effect,
                    generics: method.generics
                )
                signature.index = result[method.name]?.count ?? 0
                result[method.name, default: []].append(signature)
            }
            return result
        }
        var info = TypeProfile(name: decl.name, kind: .protocol)
        info.inherited = decl.inherited
        info.associatedTypes = decl.associatedTypes
        info.declared.methods = signatures(decl.methods)
        info.declared.staticMethods = signatures(decl.staticMethods)
        for property in decl.properties {
            info.declared.properties[property.name] = MemberProperty(
                type: property.type,
                isSettable: property.settable,
                stored: nil
            )
        }
        for property in decl.staticProperties {
            info.declared.staticProperties[property.name] = MemberProperty(
                type: property.type,
                isSettable: false,
                stored: nil
            )
        }
        info.declared.initializers = decl.initializers.enumerated()
            .map { index, initializer in
                Signature(
                    name: "init",
                    parameters: initializer.parameters,
                    returns: .named(decl.name),
                    isMutating: true,
                    isThrowing: initializer.isThrowing,
                    index: index
                )
            }
        return info
    }

    /// A protocol of Swift's, from what it asks as a host or the bridge describes it.
    func protocolInfo(_ type: ImplementedType) -> TypeProfile {
        var info = TypeProfile(name: type.name, kind: .protocol)
        info.inherited = type.conformanceNames.sorted()
        var requirements: [Symbol.GenericParameter] = []
        for member in type.members {
            guard case .associatedType(let associated) = member.symbol else { continue }
            info.associatedTypes.append(member.name)
            if case .requirement(let constraints) = associated.role {
                requirements.append(
                    Symbol.GenericParameter(name: member.name, constraints: constraints)
                )
            }
        }
        info.requirements = requirements + type.genericParameters
        let settable = Set(type.lowered.filter { $0.kind == .setter }.map(\.name))
        for member in type.lowered {
            var signature = Signature(
                name: member.kind == .initializer ? "init" : member.name,
                parameters: member.parameters,
                returns: member.returns,
                isMutating: member.isMutating,
                isThrowing: member.isThrowing,
                isRethrowing: member.isRethrowing,
                effect: member.effect,
                generics: member.generics
            )
            let property = MemberProperty(
                type: member.returns,
                isSettable: settable.contains(member.name),
                stored: nil
            )
            switch (member.kind, member.isStatic) {
            case (.method, false):
                signature.index = info.declared.methods[member.name]?.count ?? 0
                info.declared.methods[member.name, default: []].append(signature)
            case (.method, true):
                signature.index = info.declared.staticMethods[member.name]?.count ?? 0
                info.declared.staticMethods[member.name, default: []].append(signature)
            case (.property, false): info.declared.properties[member.name] = property
            case (.property, true): info.declared.staticProperties[member.name] = property
            case (.initializer, _):
                signature.index = info.declared.initializers.count
                info.declared.initializers.append(signature)
            case (.setter, _): break
            }
        }
        return info
    }

    func protocolInfo(named name: String) -> TypeProfile? {
        if case .protocolType(let info)? = lookup(name) { return info }
        // `A & B`: what both ask.
        if name.contains(" & ") {
            var composition = TypeProfile(name: name, kind: .protocol)
            composition.inherited = name.components(separatedBy: " & ")
            return composition
        }
        return nil
    }

    /// The protocol and every one it takes in, directly or not.
    func protocolClosure(_ name: String) -> [String] {
        var result: [String] = []
        var queue = [name]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard !result.contains(next) else { continue }
            result.append(next)
            queue += protocolInfo(named: next)?.inherited ?? []
        }
        return result
    }

    /// What every protocol in the closure asks.
    private func requirements(_ name: String) -> [TypeProfile] {
        protocolClosure(name).compactMap(protocolInfo(named:))
    }

    /// Whether `name` is one of Swift's protocols that Swiit has rules of its own for
    /// (`Lowering.protocols`: Equatable from the fields, Collection on trust), which say whether a
    /// type conforms in place of what the protocol requires.
    func hasOwnConformanceRules(_ name: String) -> Bool {
        Bridge.protocols[name] != nil && Lowering.protocols.contains(name)
    }

    /// Whether a value of `type` may be used as the protocol: it conforms.
    func conformsToProtocol(_ type: TypeExpression, _ name: String) -> Bool {
        guard protocolInfo(named: name) != nil else { return false }
        return conforms(type, to: name)
    }

    /// A type that says it conforms to a protocol of the program's has what the protocol asks, or a
    /// default for it.
    func checkConformance(of typeName: String, to protocolName: String) throws {
        guard protocolInfo(named: protocolName) != nil else { return }
        let description = describe(named: typeName) ?? TypeProfile(name: typeName, kind: nil)
        func has(method name: String, labels: [String?]) -> Bool {
            ((description.declared.methods[name] ?? []) + (description.extended.methods[name] ?? []))
            .contains { $0.parameters.map(\.label) == labels }
        }
        func has(staticMethod name: String, labels: [String?]) -> Bool {
            description.staticMethods(named: name).contains { $0.parameters.map(\.label) == labels }
        }
        func has(property name: String, settable: Bool) -> Bool {
            guard case .property(let property)? = description.instanceMember(name) else {
                return false
            }
            return settable ? property.isSettable : true
        }
        for required in requirements(protocolName) where !hasOwnConformanceRules(required.name) {
            for (name, signatures) in required.declared.methods.sorted(by: { $0.key < $1.key }) {
                for signature in signatures
                where !has(method: name, labels: signature.parameters.map(\.label)) {
                    throw TypeError(
                        "\(typeName) doesn't conform to \(protocolName): it needs \(name)(\(signature.parameters.map { ($0.label ?? "_") + ":" }.joined()))"
                    )
                }
            }
            for (name, property) in required.declared.properties.sorted(by: { $0.key < $1.key })
            where !has(property: name, settable: property.isSettable) {
                throw TypeError(
                    "\(typeName) doesn't conform to \(protocolName): it needs the \(property.isSettable ? "settable " : "")property '\(name)'"
                )
            }
            for (name, signatures) in required.declared.staticMethods.sorted(by: { $0.key < $1.key }
            ) {
                for signature in signatures
                where !has(staticMethod: name, labels: signature.parameters.map(\.label)) {
                    throw TypeError(
                        "\(typeName) doesn't conform to \(protocolName): it needs static \(name)(\(signature.parameters.map { ($0.label ?? "_") + ":" }.joined()))"
                    )
                }
            }
            for (name, property) in required.declared.staticProperties.sorted(by: {
                $0.key < $1.key
            }) {
                guard case .property(let found)? = description.staticMember(name),
                    found.type == property.type
                else {
                    throw TypeError(
                        "\(typeName) doesn't conform to \(protocolName): it needs a static '\(name)' of \(property.type): static let \(name): \(property.type) = …"
                    )
                }
            }
            for initializer in required.declared.initializers {
                let labels = initializer.parameters.map(\.label)
                guard
                    description.initializers.contains(where: {
                        $0.parameters.map(\.label) == labels
                    })
                else {
                    throw TypeError(
                        "\(typeName) doesn't conform to \(protocolName): it needs init(\(labels.map { ($0 ?? "_") + ":" }.joined()))"
                    )
                }
            }
        }
    }
}
