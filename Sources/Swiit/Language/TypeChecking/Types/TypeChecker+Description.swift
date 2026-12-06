import Foundation

// What the checker knows of a type, in one place. A type's members are declared in one of several
// places (a struct, class or actor; an enum; a protocol; the extensions on any of them, and on
// Swift's own types) and each kept its own description, so every question about a member (its type,
// how to call it, whether it can be set) was asked of each in turn. A `TypeProfile` gathers them:
// ask it once.

/// A property of a type: stored or computed.
struct MemberProperty {
    var type: TypeExpression
    /// A `var` or a computed property with a setter; a protocol's `{ get set }`.
    var isSettable: Bool
    /// The declaration, if it is a stored property.
    var stored: PropertyDecl?
}

/// MemberSet of one kind of place: what the type declares, or what extensions add.
struct MemberSet {
    var properties: [String: MemberProperty] = [:]
    var methods: [String: [TypeChecker.Signature]] = [:]
    var staticProperties: [String: MemberProperty] = [:]
    var staticMethods: [String: [TypeChecker.Signature]] = [:]
    var initializers: [TypeChecker.Signature] = []
    /// What `value[…]` reads that an extension adds, with whether each can be written.
    var subscripts: [TypeChecker.Signature] = []
    var subscriptSettable: [Bool] = []
}

/// Which set of overloads a method is among, as the interpreter keeps them: the type's own, or the
/// extensions'. A call the checker resolved says which of that set it chose, so the two can't be
/// mixed in one list.
enum MemberOrigin { case declaration, extensions }

/// What `name` is on a type.
enum FoundMember {
    case property(MemberProperty)
    case methods([TypeChecker.Signature], from: MemberOrigin)
    /// A case of an enum, on the type.
    case enumCase
}

extension MemberProperty {
    /// A `static let` or `static var`, stored or computed; nil for a stored one without a written
    /// type until its value is checked, which gives it one (the value may use the type itself).
    init?(staticDeclaration property: PropertyDecl) {
        guard let type = property.type else { return nil }
        self.init(
            type: type,
            isSettable: property.mutable && (property.getter == nil || property.setter != nil),
            stored: property
        )
    }
}

extension MemberSet {
    /// Adds what `other` has, after this: the methods of a name go on as further overloads,
    /// numbered on from this one's.
    mutating func merge(_ other: MemberSet) {
        properties.merge(other.properties) { $1 }
        for (name, signatures) in other.methods {
            let start = methods[name]?.count ?? 0
            methods[name, default: []] += signatures.enumerated()
                .map { offset, signature in
                    var copy = signature; copy.index = start + offset; return copy
                }
        }
        staticProperties.merge(other.staticProperties) { first, _ in first }
        for (name, signatures) in other.staticMethods {
            let start = staticMethods[name]?.count ?? 0
            staticMethods[name, default: []] += signatures.enumerated()
                .map { offset, signature in
                    var copy = signature; copy.index = start + offset; return copy
                }
        }
        initializers += other.initializers
        subscripts += other.subscripts.map {
            var copy = $0; copy.index = subscripts.count + $0.index; return copy
        }
        subscriptSettable += other.subscriptSettable
    }
}

struct TypeProfile {
    var name: String
    /// What the program declared it as; nil for a type it did not declare (a Swift type an
    /// extension adds to).
    var kind: Symbol.Nominal.Kind?
    /// A struct's stored properties, in declaration order: where a value of it holds each.
    var storedNames: [String] = []
    var superclass: String?
    var conformances: [String] = []
    /// The protocols a protocol takes in.
    var inherited: [String] = []
    /// A protocol's associated types, by name.
    var associatedTypes: [String] = []
    /// What a protocol asks of its associated types, by the name each constrains (`SubSequence`,
    /// `SubSequence.Element`), in its terms: `Self` and its associated types.
    var requirements: [Symbol.GenericParameter] = []
    /// An enum's cases, and the type of its raw values.
    var cases: [(name: String, payload: [AssociatedValue])] = []
    var rawType: TypeExpression?
    var typeParameters: [String] = []
    /// What the type declares itself (for a class, with what its superclass gives), and what
    /// extensions add: those of the type, of the protocols it conforms to, and of its superclasses.
    var declared = MemberSet()
    var extended = MemberSet()
    /// A struct with no initializer of its own is made by its memberwise one.
    var memberwise: TypeChecker.Signature?
    /// What `value[…]` reads, with whether each can also be written.
    var subscripts: [TypeChecker.Signature] = []
    var subscriptSettable: [Bool] = []
    /// `@dynamicMemberLookup`: a member it has no declaration for is `self[dynamicMember: name]`.
    var isDynamicMemberLookup = false
    /// Of a class: which of its initializers are `convenience`, and which of its methods say
    /// `override`, by name.
    var convenienceInitializers: [Bool] = []
    var overrides: Set<String> = []
    /// The members an actor gives without `await`.
    var nonisolated: Set<String> = []

    func payload(of name: String) -> [AssociatedValue]? { cases.first { $0.name == name }?.payload }

    /// What Swift synthesizes for an enum: `rawValue` and the `RawRepresentable` conformance where it
    /// has raw values, `allCases` where no
    /// case has associated values. (A Swiit enum isn't a Swift type the bridge could describe, so
    /// they are made here.)
    mutating func addSynthesizedEnumMembers() {
        if let rawType {
            conformances.append("RawRepresentable")
            declared.properties["rawValue"] = MemberProperty(
                type: rawType,
                isSettable: false,
                stored: nil
            )
        }
        if cases.allSatisfy({ $0.payload.isEmpty }) {
            declared.staticProperties["allCases"] = MemberProperty(
                type: .list(.named(name)),
                isSettable: false,
                stored: nil
            )
        }
    }

    var isActor: Bool { kind == .actor }
    var isClass: Bool { kind == .class || kind == .actor }

    /// How many of the initializers extensions add are those of the type's own extensions, which
    /// come first: the ones the interpreter keeps with the type.
    var ownExtensionInitializers = 0

    /// The initializers a call chooses among: the type's own (or its memberwise one, or for a
    /// class those it inherits), and those extensions add; each numbered by its place here, which
    /// is where the interpreter has it too.
    var initializers: [TypeChecker.Signature] {
        let own =
            declared.initializers.isEmpty ? memberwise.map { [$0] } ?? [] : declared.initializers
        return (own + extended.initializers).enumerated()
            .map { position, signature in
                var numbered = signature
                numbered.index = position
                return numbered
            }
    }

    /// Whether the interpreter finds `initializer`, one of `initializers`, by its number: one of
    /// the type's own or its own extensions'. A class with none of its own has no memberwise one.
    func names(_ initializer: TypeChecker.Signature) -> Bool {
        if isClass && declared.initializers.isEmpty { return false }
        let own = declared.initializers.isEmpty ? 1 : declared.initializers.count
        return initializer.index < own + ownExtensionInitializers
    }

    /// What `name` is on a value of the type: its own members first, then what extensions add.
    func instanceMember(_ name: String) -> FoundMember? {
        if let property = declared.properties[name] { return .property(property) }
        if let methods = declared.methods[name] { return .methods(methods, from: .declaration) }
        if let property = extended.properties[name] { return .property(property) }
        if let methods = extended.methods[name] { return .methods(methods, from: .extensions) }
        return nil
    }

    /// Every static method by that name, the type's own and those extensions add: for an operator,
    /// which the overloads of both are candidates of.
    func staticMethods(named name: String) -> [TypeChecker.Signature] {
        (declared.staticMethods[name] ?? []) + (extended.staticMethods[name] ?? [])
    }

    /// What `name` is on the type itself: a static property or method, or a case of an enum.
    func staticMember(_ name: String) -> FoundMember? {
        if let property = declared.staticProperties[name] ?? extended.staticProperties[name] {
            return .property(property)
        }
        if let methods = declared.staticMethods[name] {
            return .methods(methods, from: .declaration)
        }
        if let methods = extended.staticMethods[name] {
            return .methods(methods, from: .extensions)
        }
        if cases.contains(where: { $0.name == name }) { return .enumCase }
        return nil
    }
}

extension TypeChecker {
    /// What is known of `type`, if it names a type with members of its own or ones an extension
    /// adds: with the extensions of the protocols its arguments make it conform to
    /// (`ClosedRange<Int>` is a sequence, a `ClosedRange<Double>` isn't).
    func describe(_ type: TypeExpression) -> TypeProfile? {
        guard let key = extensionKey(of: type) else { return nil }
        return describe(named: key, arguments: bridged(type)?.1 ?? [:])
    }

    func describe(named key: String, arguments: [String: TypeExpression] = [:]) -> TypeProfile? {
        var description: TypeProfile
        switch lookup(key) {
        case .structType(let profile)?:
            description = profile
        case .enumType(let profile)?:
            description = profile
        case .protocolType(let profile)?:
            description = profile
            description.declared = requirementMembers(of: key)
        // `A & B`: what each asks.
        case nil where key.contains(" & "):
            guard let composition = protocolInfo(named: key) else { return nil }
            description = composition
            description.declared = requirementMembers(of: key)
        default:
            guard let ext = extensionLayer(forKey: key, arguments: arguments) else { return nil }
            description = TypeProfile(name: key, kind: nil)
            description.extended = ext.members
            description.conformances = ext.conformances
            return description
        }
        if let ext = extensionLayer(forKey: key, arguments: arguments) {
            description.extended = ext.members
            description.conformances += ext.conformances
        }
        description.ownExtensionInitializers =
            ownExtensionLayer(forKey: key)?.members.initializers.count ?? 0
        return description
    }

    /// What a value of a protocol has: what it asks, with what each protocol it takes in asks, and
    /// what Swift's extensions of them give.
    private func requirementMembers(of name: String) -> MemberSet {
        var members = MemberSet()
        let protocols = protocolClosure(name).compactMap { protocolInfo(named: $0) }
        // What each asks, then what Swift's extensions of each give.
        for required in protocols.map(\.declared) + protocols.map(\.extended) {
            for (property, requirement) in required.properties
            where members.properties[property] == nil {
                members.properties[property] = requirement
            }
            for (method, signatures) in required.methods {
                // A protocol restates what one it takes in asks, more precisely (`Collection`'s
                // `prefix(_:)` gives a SubSequence): the closer one is the member.
                let found = members.methods[method] ?? []
                members.methods[method, default: []] += signatures.filter { signature in
                    !found.contains {
                        $0.parameters.map(\.label) == signature.parameters.map(\.label)
                            && $0.parameters.map(\.type) == signature.parameters.map(\.type)
                    }
                }
            }
            for (property, requirement) in required.staticProperties
            where members.staticProperties[property] == nil {
                members.staticProperties[property] = requirement
            }
            for (method, signatures) in required.staticMethods {
                members.staticMethods[method, default: []] += signatures
            }
            members.initializers += required.initializers
        }
        for (method, signatures) in members.methods {
            members.methods[method] = signatures.enumerated()
                .map { index, signature in
                    var copy = signature; copy.index = index; return copy
                }
        }
        return members
    }
}
