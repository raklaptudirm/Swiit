import Foundation

extension TypeChecker {
    /// A generic type of the program's own is told apart by its name: its type arguments say what
    /// its members hold, and its values are its name.
    func erasedName(_ type: TypeExpression) -> String? {
        if let name = (erased(type).plainName) { name } else { nil }
    }

    func erased(_ type: TypeExpression) -> TypeExpression {
        if let (name, _) = type.genericParts,
            enumInfo(named: name) ?? structInfo(named: name) != nil
        {
            return .named(name)
        }
        if let element = type.arrayElement { return .list(erased(element)) }
        if let wrapped = type.optionalWrapped { return .optional(erased(wrapped)) }
        if let (key, value) = type.dictionaryTypes {
            return .dictionary(erased(key), erased(value))
        }
        return type
    }

    // MARK: Fitting

    /// Whether a value of type `actual` can be used where `expected` is.
    func fits(_ actual: TypeExpression, _ expected: TypeExpression) -> Bool {
        let actual = erased(fixingParameters(actual)), expected = erased(fixingParameters(expected))
        if actual == expected || actual.isHole || expected.isHole || expected == .any {
            return true
        }
        // A protocol's type is any type that conforms to it.
        if let protocolName = expected.plainName, protocolInfo(named: protocolName) != nil {
            // A host type with what it holds is that type (`Job<Int>` is a `Job`).
            if actual.genericParts?.name == protocolName { return true }
            if actual.isNominal { return conforms(actual, to: protocolName) }
        }
        if let a = actual.optionalWrapped, let b = expected.optionalWrapped { return fits(a, b) }
        if case .metatype(let a) = actual, case .metatype(let b) = expected {
            return fits(a.instance, b.instance)
        }
        if let wrapped = expected.optionalWrapped { return fits(actual, wrapped) }
        if let a = actual.arrayElement, let b = expected.arrayElement { return fits(a, b) }
        if let (ak, av) = actual.dictionaryTypes, let (bk, bv) = expected.dictionaryTypes {
            return fits(ak, bk) && fits(av, bv)
        }
        if let (a, aa) = actual.genericParts, let (b, ba) = expected.genericParts {
            return a == b && aa.count == ba.count && zip(aa, ba).allSatisfy { fits($0, $1) }
        }
        // An Error is any of the types that conform to it, as a protocol's type is.
        if let a = actual.plainName, expected.plainName == "Error",
            conforms(.named(a), to: "Error")
        {
            return true
        }
        // A host type with what it holds is one of that type, which the host described as a
        // protocol: a `Job<Int>` is a `Job`.
        if let (a, _) = actual.genericParts, let b = expected.plainName, a == b,
            isProtocolType(a)
        {
            return true
        }
        // Any sequence of the right elements, for a Swift `S: Sequence`.
        if let element = expected.sequenceElement {
            guard let actualElement = anySequenceElement(actual) else { return false }
            return fits(actualElement, element)
        }
        if case .tuple(let a) = actual, case .tuple(let b) = expected, !a.elements.isEmpty {
            return a.elements.count == b.elements.count
                && zip(a.elements, b.elements)
                    .allSatisfy { x, y in
                        (x.label == nil || y.label == nil || x.label == y.label)
                            && fits(x.type, y.type)
                    }
        }
        if case .parameter(let parameter) = actual, parameter.role == .declared {
            return parameterFits(parameter.name, expected)
        }
        if case .parameter = expected { return true }
        if let (ar, av) = actual.keyPathTypes, let (br, bv) = expected.keyPathTypes {
            return fits(br, ar) && fits(av, bv)
        }
        if let (root, value) = actual.keyPathTypes, case .function(let function) = expected {
            return function.parameters.count == 1 && fits(function.parameters[0].type, root)
                && fits(value, function.returns)
        }
        if case .function(let a) = actual, case .function(let b) = expected {
            // A function that throws can't be passed where one that doesn't is
            // wanted, nor an `async` one where a sync one is.
            return a.parameters.count == b.parameters.count
                && zip(b.parameters, a.parameters).allSatisfy { fits($0.type, $1.type) }
                && (b.returns.isVoid || fits(a.returns, b.returns))
                && (!a.isThrowing || b.isThrowing) && (!a.isAsync || b.isAsync)
        }
        // A Swift generic type with its arguments is the type named without them (`Set<Int>` where
        // a `Set` is written).
        if let (a, _) = actual.genericParts, let b = expected.plainName, a == b,
            interpreter.bridged[a] != nil
        {
            return true
        }
        if let a = actual.plainName, let (b, _) = expected.genericParts, a == b,
            interpreter.bridged[a] != nil
        {
            return true
        }
        // A class is its superclass too.
        if let a = actual.plainName, let b = expected.plainName, isSubclass(a, of: b) {
            return true
        }
        return false
    }
}

extension TypeChecker {
    // MARK: Protocols

    /// Whether `type` conforms to `proto`: as in Swift for the builtin types;
    /// a struct or enum by declaring it (an enum without associated values
    /// is Equatable and Hashable anyway, as in Swift).
    /// Whether `type` is what a type parameter's constraint asks for.
    func satisfies(_ type: TypeExpression, _ constraint: Swiit.Symbol.Constraint) -> Bool {
        switch constraint {
        case .conforms(let proto): conforms(type, to: proto.description)
        case .equals(let exact): type.isHole || type.description == exact.description
        }
    }

    func conforms(_ type: TypeExpression, to proto: String) -> Bool {
        // `=String`: a bridged member for one element type only
        // (`joined(separator:)` where Element == String).
        if TypeChecker.looseProtocols.contains(proto) { return true }
        if proto.contains(" & ") {
            return proto.components(separatedBy: " & ").allSatisfy { conforms(type, to: $0) }
        }
        if proto.hasPrefix("=") {
            return type.isHole || type.description == String(proto.dropFirst())
        }
        // A Swift type conforms as it declares: Int, [T] where T does,
        // ClosedRange<Int>.
        if let (bridgedType, bindings) = bridged(type) {
            if bridgedConforms(bridgedType, bindings, to: proto) { return true }
            // Or an extension says so: `extension Int: Fooable {}`.
            if let declared = describe(type)?.conformances {
                return declared.flatMap(protocolClosure).contains(proto)
            }
            return false
        }
        if proto == "CustomStringConvertible" { return true }
        // Swiit's own kinds, which aren't Swift types yet (foundations
        // step 4 makes them so, and these rules go).
        if type.isHole { return true }
        if case .parameter = type { return true }
        if type.keyPathTypes != nil { return proto == "Equatable" || proto == "Hashable" }
        if case .metatype = type { return proto == "Equatable" || proto == "Hashable" }
        // Tuples compare with `==`, but aren't Hashable or Encodable, as in Swift.
        if case .tuple(let tuple) = type, !tuple.elements.isEmpty {
            return proto == "Equatable"
                && tuple.elements.allSatisfy { conforms($0.type, to: proto) }
        }
        guard let name = erasedName(type) else { return false }
        if name == "Error" && proto == "Error" { return true }
        // A class is its superclass too (`T: Base`).
        if isSubclass(name, of: proto) { return true }
        // A struct or enum conforms by declaring it; Hashable is Equatable too.
        // A protocol is its own and what it takes in.
        if protocolInfo(named: name) != nil, protocolClosure(name).contains(proto) {
            return true
        }
        let description = describe(named: name)
        let declared = (description?.conformances ?? []).flatMap(protocolClosure)
        let withoutPayloads =
            description?.kind == .enumeration
            && description?.cases.allSatisfy { $0.payload.isEmpty } == true
        if declared.contains(proto) || proto == "Equatable" && declared.contains("Hashable") {
            // Swift only makes a Comparable enum's `<` without associated values.
            return proto == "Comparable" && description?.kind == .enumeration
                ? withoutPayloads : true
        }
        // Without associated values, an enum is Equatable and Hashable already.
        return withoutPayloads && (proto == "Equatable" || proto == "Hashable")
    }
}

extension TypeChecker {
    // MARK: Generics

    /// What `substitute` makes of a type parameter that nothing binds.
    enum Unbound {
        /// The parameter it is: `Result` of a method on `[Int]`, whose `Element` alone is bound.
        case kept
        /// A variable for it, solved while one call is checked.
        case opened(call: Int)
    }

    /// `type` with its type parameters replaced by what `bindings` binds them to, and an associated
    /// type of one (`S.Element`) by what the type it is bound to has. A type variable is left as it
    /// is: it is no declaration's parameter.
    func substitute(
        _ type: TypeExpression,
        _ bindings: [String: TypeExpression],
        unbound: Unbound = .kept
    ) -> TypeExpression {
        if case .parameter(let parameter) = type {
            guard parameter.role == .declared else { return type }
            if let bound = bindings[parameter.name] { return bound }
            let left: TypeExpression =
                switch unbound {
                case .kept: type
                case .opened(let call): .variable(parameter.name, call: call)
                }
            guard let dot = parameter.name.lastIndex(of: ".") else { return left }
            // `S.Element` where `S` is bound: what that type has for it.
            let root = String(parameter.name[..<dot])
            let base = substitute(.parameter(.init(root)), bindings, unbound: .kept)
            if base.isHole { return left }
            if case .parameter(let same) = base, same.role == .declared, same.name == root {
                return left
            }
            return associatedType(
                String(parameter.name[parameter.name.index(after: dot)...]),
                of: base
            )
                ?? left
        }
        return type.mapping { substitute($0, bindings, unbound: unbound) }
    }

    /// What a type has for an associated type of a protocol it conforms to: a type argument of that
    /// name (an array's `Element`, a dictionary's `Key`), what a Swift type says it is, or for a
    /// sequence's `Element`, what iterating it gives.
    func associatedType(_ name: String, of type: TypeExpression) -> TypeExpression? {
        if let argument = typeArguments(of: type)[name] { return argument }
        if let typeName = type.plainName,
            let associated = interpreter.bridged[typeName]?.checkedAssociatedTypes[name]
        {
            return associated
        }
        if name == "Element" { return try? elementType(of: type) }
        return nil
    }

    /// Binds the type parameters in `pattern` by matching it with `actual`,
    /// the type an argument turned out to have.
    func unify(
        _ pattern: TypeExpression,
        _ actual: TypeExpression,
        _ bindings: inout [String: TypeExpression]
    ) {
        if actual.isHole { return }
        if case .parameter(let parameter) = pattern, parameter.role == .declared {
            let name = parameter.name
            if bindings[name]?.isHole ?? true { bindings[name] = actual }
            return
        }
        if let p = pattern.arrayElement {
            if let a = actual.arrayElement { unify(p, a, &bindings) }
        } else if let p = pattern.optionalWrapped {
            unify(p, actual.optionalWrapped ?? actual, &bindings)
        } else if case .metatype(let p) = pattern {
            if case .metatype(let a) = actual { unify(p.instance, a.instance, &bindings) }
        } else if let (pk, pv) = pattern.dictionaryTypes {
            if let (ak, av) = actual.dictionaryTypes {
                unify(pk, ak, &bindings)
                unify(pv, av, &bindings)
            }
        } else if let (p, ps) = pattern.genericParts {
            if let (a, as_) = actual.genericParts, p == a, ps.count == as_.count {
                for (p, a) in zip(ps, as_) { unify(p, a, &bindings) }
            }
        } else if case .tuple(let ps) = pattern {
            if case .tuple(let as_) = actual, ps.elements.count == as_.elements.count {
                for (p, a) in zip(ps.elements, as_.elements) { unify(p.type, a.type, &bindings) }
            }
        } else if let p = pattern.sequenceElement {
            if let element = anySequenceElement(actual) { unify(p, element, &bindings) }
        } else if let (pr, pv) = pattern.keyPathTypes {
            if let (ar, av) = actual.keyPathTypes {
                unify(pr, ar, &bindings)
                unify(pv, av, &bindings)
            } else if case .function(let function) = actual, function.parameters.count == 1 {
                unify(pr, function.parameters[0].type, &bindings)
                unify(pv, function.returns, &bindings)
            }
        } else if case .function(let p) = pattern {
            if case .function(let a) = actual, p.parameters.count == a.parameters.count {
                for (p, a) in zip(p.parameters, a.parameters) { unify(p.type, a.type, &bindings) }
                unify(p.returns, a.returns, &bindings)
            } else if let (root, value) = actual.keyPathTypes, p.parameters.count == 1 {
                // A key path is a function from its root to its value: `map(\.name)`.
                unify(p.parameters[0].type, root, &bindings)
                unify(p.returns, value, &bindings)
            }
        }
    }

    /// The type of each item when iterating `type`.
    /// What a declared type gives a `for` loop, as Swift's protocols say: its `makeIterator()`'s
    /// `next()` (or `makeAsyncIterator()`'s, for `for await`) returns an optional element. Also
    /// whether that `next()` throws; nil if the type has no such iterator.
    func iteratedElement(
        of type: TypeExpression,
        async: Bool
    ) -> (element: TypeExpression, throws: Bool)? {
        guard type.isNominal, !type.isPrimitive, type.arrayElement == nil,
            type.dictionaryTypes == nil
        else { return nil }
        guard
            case .function(let makeIterator)? = try? memberType(
                of: type,
                async ? "makeAsyncIterator" : "makeIterator"
            ),
            case .function(let next)? = try? memberType(of: makeIterator.returns, "next"),
            let element = next.returns.optionalWrapped
        else {
            return nil
        }
        return (element, next.isThrowing)
    }

    func elementType(of type: TypeExpression, async: Bool = false) throws -> TypeExpression {
        if let element = type.sequenceElement, !async { return element }
        // A type parameter that is a sequence has the elements its `Element` says.
        if case .parameter(let parameter) = type, parameter.role == .declared, !async,
            constraints(of: parameter.name).contains(where: isSequenceConstraint)
        {
            return resolvedParameter(parameter.name + ".Element")
        }
        if let name = type.plainName,
            let element = interpreter.bridged[name]?.checkedAssociatedTypes["Element"]
        {
            return element
        }
        if let (element, _) = iteratedElement(of: type, async: async) { return element }
        if type.genericParts != nil {
            // What `for await` reads: an AsyncSequence of the bridged types (a task group).
            if let (bridgedType, bindings) = bridged(type),
                bridgedType.conformance(named: "AsyncSequence") != nil,
                let element = bridgedType.checkedAssociatedTypes["Element"]
            {
                return substitute(element, bindings)
            }
            guard let element = bridgedElement(type) else {
                throw TypeError("can't iterate over \(type): it isn't a Sequence")
            }
            return element
        }
        if let element = type.arrayElement { return element }
        if type == .string { return .named("Character") }
        if let (key, value) = type.dictionaryTypes {
            return .tuple([.init(label: "key", type: key), .init(label: "value", type: value)])
        }
        if type.isHole { return type }
        // A value of a protocol that takes in Sequence (`any Collection`) holds a value of any type
        // that conforms, so its elements are of any type.
        if !async, let name = type.plainName, protocolInfo(named: name) != nil,
            protocolClosure(name).contains("Sequence")
        {
            return .any
        }
        throw TypeError("can't iterate over \(type)")
    }
}

extension TypeChecker {
    /// What the innermost generic declaration that has the type parameter `name` asks of it.
    func constraints(of name: String) -> [Symbol.Constraint] {
        for context in genericContexts.reversed() {
            if let parameter = context.first(where: { $0.name == name }) {
                return parameter.constraints + requiredConstraints(of: name)
            }
        }
        return requiredConstraints(of: name)
    }

    /// What the protocols a type parameter conforms to ask of its associated types, for one of
    /// them (`C.SubSequence`, `C.SubSequence.Element`): what each protocol requires of that name,
    /// with its `Self` and associated types those of the parameter (`C.Element`).
    private func requiredConstraints(of name: String) -> [Symbol.Constraint] {
        let parts = name.split(separator: ".").map(String.init)
        guard parts.count > 1 else { return [] }
        var found: [Symbol.Constraint] = []
        for cut in 1..<parts.count {
            let root = parts[..<cut].joined(separator: ".")
            let rest = parts[cut...].joined(separator: ".")
            for case .conforms(to: let proto) in constraints(of: root) {
                guard let protocolName = proto.plainName else { continue }
                let closure = protocolClosure(protocolName).compactMap(protocolInfo(named:))
                let associated = Set(closure.flatMap(\.associatedTypes))
                for profile in closure {
                    for requirement in profile.requirements where requirement.name == rest {
                        found += requirement.constraints.map {
                            rebased($0, onto: root, associated: associated)
                        }
                    }
                }
            }
        }
        return found
    }

    /// A protocol's constraint said of the type parameter `root`: its `Self` is `root`, and its
    /// associated type `Element` is `root.Element`.
    private func rebased(
        _ constraint: Symbol.Constraint,
        onto root: String,
        associated: Set<String>
    ) -> Symbol.Constraint {
        func rebase(_ type: TypeExpression) -> TypeExpression {
            guard case .parameter(let parameter) = type, parameter.role == .declared else {
                return type.mapping(rebase)
            }
            var name = parameter.name
            if name == "Self" { return .parameter(.init(root)) }
            if name.hasPrefix("Self.") { name.removeFirst(5) }
            let first = String(name.prefix { $0 != "." })
            return associated.contains(first) ? .parameter(.init(root + "." + name)) : type
        }
        switch constraint {
        case .conforms(to: let type): return .conforms(to: rebase(type))
        case .equals(let type): return .equals(rebase(type))
        }
    }

    /// Whether a value of the type parameter `name` can be used where `expected` is. One of the
    /// declaration being checked is what its constraints say; one of a signature being matched is
    /// unbound yet, and fits.
    func parameterFits(_ name: String, _ expected: TypeExpression) -> Bool {
        guard isInGenericContext(name) else { return true }
        return constraints(of: name)
            .contains {
                switch $0 {
                case .equals(let type), .conforms(to: let type): fits(type, expected)
                }
            }
    }

    /// Whether `name` is a type parameter of a generic declaration being checked.
    func isInGenericContext(_ name: String) -> Bool {
        let root = name.split(separator: ".").first.map(String.init) ?? name
        return genericContexts.contains { $0.contains { $0.name == root } }
    }

    /// `type` with each type parameter of the declarations being checked that a same-type
    /// requirement fixes replaced by what it is fixed to: `[Element]` is `[Int]` where
    /// `Element == Int`.
    func fixingParameters(_ type: TypeExpression) -> TypeExpression {
        if genericContexts.allSatisfy(\.isEmpty) { return type }
        if case .parameter(let parameter) = type, parameter.role == .declared {
            return resolvedParameter(parameter.name)
        }
        return type.mapping(fixingParameters)
    }

    /// The type parameter `name`, or the type a same-type requirement makes it (`where Seq.Element
    /// == Int`).
    func resolvedParameter(_ name: String) -> TypeExpression {
        // A chain of them (`C.Indices.Index == C.SubSequence.Index == C.Index`) ends where none
        // says more.
        var name = name
        var seen: Set<String> = [name]
        while case .equals(let type)? = constraints(of: name)
            .first(where: {
                if case .equals = $0 { true } else { false }
            })
        {
            guard case .parameter(let next) = type, next.role == .declared,
                seen.insert(next.name).inserted
            else { return type }
            name = next.name
        }
        return .parameter(.init(name))
    }

    /// Whether a constraint makes a type parameter a sequence: it conforms to `Sequence`, or to a
    /// protocol that refines it.
    func isSequenceConstraint(_ constraint: Symbol.Constraint) -> Bool {
        guard case .conforms(to: let type) = constraint, let name = type.plainName else {
            return false
        }
        return protocolClosure(name).contains("Sequence")
    }
}
