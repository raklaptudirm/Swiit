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
        // What its extensions give is what they add, not what a type that conforms must write.
        let given = type.members
            .filter { if case .defaultImplementation = $0.body { true } else { false } }
            .flatMap { BridgedMember.members(of: $0, in: type.name, from: .bridged) }
        for member in type.lowered {
            let isGiven = given.contains {
                $0.kind == member.kind && $0.name == member.name && $0.isStatic == member.isStatic
                    && $0.parameters.map(\.label) == member.parameters.map(\.label)
            }
            if isGiven { add(member, to: &info.extended) } else { add(member, to: &info.declared) }
        }
        return info

        func add(_ member: BridgedMember, to members: inout MemberSet) {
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
                signature.index = members.methods[member.name]?.count ?? 0
                members.methods[member.name, default: []].append(signature)
            case (.method, true):
                signature.index = members.staticMethods[member.name]?.count ?? 0
                members.staticMethods[member.name, default: []].append(signature)
            case (.property, false): members.properties[member.name] = property
            case (.property, true): members.staticProperties[member.name] = property
            case (.initializer, _):
                signature.index = members.initializers.count
                members.initializers.append(signature)
            case (.setter, _): break
            }
        }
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

    /// Swift's protocols whose requirements the compiler writes for a struct or an enum that says
    /// it conforms, when what it holds conforms too: its stored properties, or its cases'
    /// associated values. A rule of the language's, as Swift's compiler has it; an enum's
    /// Comparable is derived as well.
    static let derivedConformances: Set = ["Equatable", "Hashable", "Encodable", "Decodable"]

    /// Checks the protocols a type says it conforms to, with those they take in, each once: one in
    /// `derived` asks it of what the type holds (`checkHeld`), any other asks what it requires.
    func checkConformances(
        of typeName: String,
        to declared: [String],
        derived: Set<String>,
        checkHeld: (String) throws -> Void
    ) throws {
        var seen: Set<String> = []
        for proto in declared {
            for required in protocolClosure(proto) where seen.insert(required).inserted {
                if derived.contains(required) {
                    try checkHeld(required)
                } else {
                    try checkRequirements(of: typeName, to: required, saying: proto)
                }
            }
        }
    }

    /// Whether a value of `type` may be used as the protocol: it conforms.
    func conformsToProtocol(_ type: TypeExpression, _ name: String) -> Bool {
        guard protocolInfo(named: name) != nil else { return false }
        return conforms(type, to: name)
    }

    /// A type that says it conforms to a protocol has what the protocol itself asks, or a default
    /// for it; `declared` is the protocol it said, which takes this one in.
    private func checkRequirements(
        of typeName: String,
        to protocolName: String,
        saying declared: String
    ) throws {
        guard let required = protocolInfo(named: protocolName) else { return }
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
        for (name, signatures) in required.declared.methods.sorted(by: { $0.key < $1.key }) {
            for signature in signatures
            where !has(method: name, labels: signature.parameters.map(\.label)) {
                throw TypeError(
                    "\(typeName) doesn't conform to \(declared): it needs \(name)(\(signature.parameters.map { ($0.label ?? "_") + ":" }.joined()))"
                )
            }
        }
        for (name, property) in required.declared.properties.sorted(by: { $0.key < $1.key })
        where !has(property: name, settable: property.isSettable) {
            throw TypeError(
                "\(typeName) doesn't conform to \(declared): it needs the \(property.isSettable ? "settable " : "")property '\(name)'"
            )
        }
        for (name, signatures) in required.declared.staticMethods.sorted(by: { $0.key < $1.key }
        ) {
            for signature in signatures
            where !has(staticMethod: name, labels: signature.parameters.map(\.label)) {
                throw TypeError(
                    "\(typeName) doesn't conform to \(declared): it needs static \(name)(\(signature.parameters.map { ($0.label ?? "_") + ":" }.joined()))"
                )
            }
        }
        for (name, property) in required.declared.staticProperties.sorted(by: {
            $0.key < $1.key
        }) {
            // `Self` is the type; an associated type (`AllCases`) is whatever the type has for it.
            let wanted = substitute(property.type, ["Self": .named(typeName)])
            guard case .property(let found)? = description.staticMember(name),
                wanted.mentionsParameters || found.type == wanted
            else {
                throw TypeError(
                    "\(typeName) doesn't conform to \(declared): it needs a static '\(name)' of \(property.type): static let \(name): \(property.type) = …"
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
                    "\(typeName) doesn't conform to \(declared): it needs init(\(labels.map { ($0 ?? "_") + ":" }.joined()))"
                )
            }
        }
    }
}
