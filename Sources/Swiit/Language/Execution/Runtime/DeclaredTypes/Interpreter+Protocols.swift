import Foundation

// safe: its state is touched only holding the interpreter lock
/// A protocol a program declares: what a value of a type conforming to it can be asked as.
final class ProtocolType: LanguageObject, DeclaredType, @unchecked Sendable {
    let name: String
    let typeRef: TypeRef
    /// The protocols it takes in: `protocol A: B`.
    let inherited: [String]
    /// What it asks of a conforming type, as it was declared in source.
    let source: ProtocolDecl
    /// What it asks of the types that conform: no value is of a protocol, so it has requirements and
    /// no storage.
    let representation = ImplementedType.Representation.requirements
    /// What is said of the type, apart from its conformances, which `Interpreter.typeSymbol` adds
    /// because extensions give them too.
    let symbol: Symbol.Nominal

    init(_ source: ProtocolDecl, typeRef: TypeRef? = nil) {
        self.name = source.name
        self.typeRef = typeRef ?? .declare(source.name)
        self.inherited = source.inherited
        self.source = source
        symbol = Symbol.Nominal(name: name, kind: .protocol, typeRef: self.typeRef)
    }

    var typeName: String { "protocol" }
    var memberNames: [String] { [] }
    func member(_ name: String) -> Value? { nil }
    var description: String { "protocol \(name)" }
}

extension Interpreter {
    // MARK: Protocols

    /// `protocol Shape { … }`: named, so a type can say it conforms and a value can be asked.
    func declare(_ decl: ProtocolDecl) throws {
        let type = ProtocolType(decl, typeRef: takeReservedRef(decl.name))
        declaredTypes[type.typeRef] = type
        scopes[scopes.count - 1].bindings[decl.name] = Binding(
            value: .object(type),
            mutable: false
        )
    }

    func protocolType(named name: String) -> ProtocolType? {
        guard case .object(let type as ProtocolType)? = lookup(name)?.value.storage else {
            return nil
        }
        return type
    }

    /// The protocols a value's type conforms to by saying so, and those those take in. A
    /// conformance of Swift's that holds for some generic arguments only is decided for the
    /// protocols `asked` names, when it names them: deciding it reads the value's elements.
    func conformanceList(of value: Value, asked: Set<String>? = nil) -> [String] {
        var declared: [String] = []
        switch value.storage {
        case .structure(let structure):
            if let type = structType(of: structure.record) { declared = type.conformances }
        case .enumValue(let enumValue):
            declared = enumValue.type.conformances
        case .object(let instance as ClassInstance):
            declared = instance.type.allConformances
        default:
            break
        }
        // A host's value conforms to the protocol the program declares under its type's name: that
        // is how the host describes it (`protocol Node { var label: String { get } }`).
        if case .object(let object as SwiftValue) = value.storage,
            protocolType(named: object.typeName) != nil
        {
            declared.append(object.typeName)
        }
        if case .object(let instance as ClassInstance) = value.storage {
            for type in instance.type.chain {
                declared += typeExtensions[type.name]?.conformances ?? []
            }
        } else if let key = typeKey(of: value) {
            declared += typeExtensions[key]?.conformances ?? []
        }
        declared += bridgedConformances(of: value, asked: asked)
        return conformances(taking: declared)
    }

    /// The protocols of Swift's that the value's type conforms to, as the bridge records them. A
    /// conformance that holds for some generic arguments only (`ClosedRange` is a sequence when
    /// its bounds are integers) holds when the value's own arguments meet it, as the checker
    /// decides; an argument the value doesn't record (an empty list's element) is read as meeting
    /// it, as Swift reads such a value by what it holds.
    private func bridgedConformances(of value: Value, asked: Set<String>?) -> [String] {
        switch value.storage {
        case .int, .double, .string, .bool, .list, .dictionary: break
        case .object(let box) where box is SwiftValue: break
        default: return []
        }
        guard let key = typeKey(of: value), let type = bridged[key] else { return [] }

        let checker = TypeChecker(interpreter: self)
        var bindings: [String: TypeExpression]?
        return type.conformances.compactMap { protocolRef, needs in
            if !needs.isEmpty, let asked, !asked.contains(protocolRef.name) { return nil }
            if !needs.isEmpty, bindings == nil {
                bindings = checker.bridged(checker.type(of: value))?.1 ?? [:]
            }
            let met = needs.allSatisfy { parameter in
                guard let bound = bindings?[parameter.name], bound != .any else { return true }
                return parameter.constraints.allSatisfy { checker.satisfies(bound, $0) }
            }
            return met ? protocolRef.name : nil
        }
    }

    /// What each of `declared` takes in, with them.
    private func conformances(taking declared: [String]) -> [String] {
        var result: [String] = []
        var queue = declared
        while !queue.isEmpty {
            let name = queue.removeFirst()
            guard !result.contains(name) else { continue }
            result.append(name)
            queue += inheritedProtocols(of: name)
        }
        return result
    }

    /// Whether `name` names a protocol: one the program declares, or one of Swift's.
    func isProtocol(named name: String) -> Bool {
        protocolType(named: name) != nil || bridgedProtocols[name] != nil
    }

    /// The protocols the protocol named takes in.
    func inheritedProtocols(of name: String) -> [String] {
        protocolType(named: name)?.inherited ?? bridgedProtocols[name]?.conformanceNames ?? []
    }

    /// Whether the type a type value stands for conforms to the protocol named.
    func typeValue(_ type: Value, conformsTo name: String) -> Bool {
        guard case .object(let object) = type.storage else { return false }
        var declared: [String] = []
        switch object {
        case let structType as StructType:
            declared =
                structType.conformances + (typeExtensions[structType.name]?.conformances ?? [])
        case let enumType as Value.EnumCase.Enumeration:
            declared = enumType.conformances + (typeExtensions[enumType.name]?.conformances ?? [])
        case let classType as ClassType:
            declared = classType.allConformances
            for above in classType.chain {
                declared += typeExtensions[above.name]?.conformances ?? []
            }
        case let named as NativeTypeName:
            declared = typeExtensions[named.name]?.conformances ?? []
        default:
            return false
        }
        return conformances(taking: declared).contains(name)
    }

    /// Whether a value's type conforms to the protocol named.
    func value(_ value: Value, conformsTo name: String) -> Bool {
        conformanceList(of: value, asked: [name]).contains(name)
    }

    /// What types and protocols add to a value's type, most specific first: what extensions of its
    /// type add, then the default members of each protocol it conforms to.
    func extensionChain(of value: Value) -> [TypeMembers] {
        guard !typeExtensions.isEmpty else { return [] }
        var chain: [TypeMembers] = []
        if case .object(let instance as ClassInstance) = value.storage {
            for type in instance.type.chain {
                if let own = typeExtensions[type.name] { chain.append(own) }
            }
        } else if let key = typeKey(of: value), let own = typeExtensions[key] {
            chain.append(own)
        }
        for name in conformanceList(of: value, asked: Set(typeExtensions.keys)) {
            if let members = typeExtensions[name] { chain.append(members) }
        }
        return chain
    }
}
