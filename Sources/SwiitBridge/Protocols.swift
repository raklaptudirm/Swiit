import Foundation

// Swift's protocols, described for the checker: what each asks of the types that conform to it and
// what its extensions give them, written in terms of `Self` and its associated types. Nothing of a
// protocol's runs (a call reaches the member of the value it is made on), so a description has no
// glue: its members are `ImplementedSymbol.requirement`s.

/// The protocols of the module to describe: every public one that is not the standard library's
/// own plumbing (`_`).
func describedProtocolNames(in graph: Graph) -> [String] {
    Set(
        graph.symbols
            .filter {
                $0.kind.identifier == "swift.protocol" && $0.pathComponents.count == 1
                    && $0.accessLevel == "public" && !$0.pathComponents[0].hasPrefix("_")
                    && available($0)
            }
            .map { $0.pathComponents[0] }
    )
    .sorted()
}

/// The protocols `name` takes in, as the graph relates them.
func inheritedProtocols(of name: String, in graph: Graph) -> [String] {
    guard
        let id = graph.symbols.first(where: {
            $0.kind.identifier == "swift.protocol" && $0.pathComponents == [name]
        })?
        .identifier.precise
    else { return [] }
    let ids = Dictionary(
        graph.symbols.map { ($0.identifier.precise, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    return graph.relationships
        .filter { ($0.kind == "conformsTo" || $0.kind == "inheritsFrom") && $0.source == id }
        .compactMap {
            $0.targetFallback.map { String($0.split(separator: ".").last!) }
                ?? ids[$0.target]?.pathComponents.last
        }
        .filter { !alwaysMet.contains($0) && !$0.hasPrefix("_") }
}

/// A protocol's description: the expression of the `ImplementedType` the output declares for it.
func describedProtocol(
    _ name: String,
    in graph: Graph,
    describing described: Set<String>
)
    -> String
{
    let associated = graph.symbols.filter {
        $0.kind.identifier == "swift.associatedtype" && $0.pathComponents.count == 2
            && $0.pathComponents[0] == name
    }
    let associatedNames = Set(associated.map { $0.pathComponents[1] })
    var members = associated.sorted { $0.pathComponents[1] < $1.pathComponents[1] }
        .map { symbol -> String in
            let conformances = associatedConformances(of: symbol)
                .filter { described.contains($0) }
                .map { ".conforms(to: \(hostType($0)))" }
            return
                "ImplementedSymbol.associatedType(\(quoted(symbol.pathComponents[1])), summary: \(quoted(symbol.summary)), constraints: [\(conformances.joined(separator: ", "))])"
        }
    let kinds = [
        "swift.method", "swift.property", "swift.init", "swift.type.method", "swift.type.property",
        "swift.func.op",
    ]
    let own = graph.symbols.filter {
        $0.pathComponents.count == 2 && $0.pathComponents[0] == name
            && kinds.contains($0.kind.identifier) && $0.accessLevel == "public" && available($0)
    }
    func declaration(of symbol: Symbol) -> String {
        (symbol.declarationFragments ?? []).map(\.spelling).joined()
    }
    // What the protocol's extensions give every type that conforms to it: a requirement one of
    // them gives too (Comparable's `>`) has a default, which such a type need not write.
    let given = Set(
        own.filter { $0.swiftExtension != nil && $0.swiftExtension?.constraints?.isEmpty != false }
            .map(declaration)
    )
    var seen: Set<String> = []
    for symbol in own {
        let title = symbol.pathComponents[1]
        // An operator the protocol asks for (Comparable's `<`); one an extension adds is Swift's
        // own code, which a value of a script's type has no part in.
        let isOperator = symbol.kind.identifier == "swift.func.op"
        guard !title.hasPrefix("_"),
            title.first?.isLetter ?? false || isOperator && symbol.swiftExtension == nil
        else { continue }
        // What every platform declares, as for a type's members.
        let declared = "\(name)\t\(symbol.kind.identifier)\t\(title)"
        thisPlatform.insert(declared)
        guard otherPlatforms.allSatisfy({ $0.contains(declared) }) else { continue }
        do {
            // A default an extension gives only where more is known (`where Element: Equatable`)
            // is not what the protocol gives every type that conforms to it.
            guard (symbol.swiftExtension?.constraints ?? []).isEmpty else {
                throw Unsupported(reason: "constrained protocol extension member")
            }
            let declaration = declaration(of: symbol)
            let code = try describedRequirement(
                symbol,
                of: name,
                associated: associatedNames,
                described: described,
                isGiven: given.contains(declaration)
            )
            // A requirement and the default an extension gives for it are declared alike: one is
            // enough.
            guard seen.insert(declaration).inserted else { continue }
            members.append(declare(code))
        } catch let unsupported as Unsupported {
            leftOut.append(LeftOut(reason: unsupported.reason, owner: name, member: title))
        } catch {
            leftOut.append(LeftOut(reason: "\(error)", owner: name, member: title))
        }
    }
    let inherited = inheritedProtocols(of: name, in: graph).filter(described.contains).sorted()
    // What the where clauses of the protocol and of its associated types require.
    let protocolText = graph.symbols
        .first {
            $0.kind.identifier == "swift.protocol" && $0.pathComponents == [name]
        }
        .map { ($0.declarationFragments ?? []).map(\.spelling).joined() }
    var clauses = protocolText.map(whereClauses) ?? []
    for symbol in associated {
        clauses += whereClauses(of: (symbol.declarationFragments ?? []).map(\.spelling).joined())
    }
    // A clause may name an associated type a protocol it takes in declares (`Element` of
    // StringProtocol is Sequence's).
    var reachable = associatedNames
    var queue = inheritedProtocols(of: name, in: graph)
    var seenProtocols: Set<String> = [name]
    while let next = queue.popLast() {
        guard seenProtocols.insert(next).inserted else { continue }
        for symbol in graph.symbols
        where symbol.kind.identifier == "swift.associatedtype" && symbol.pathComponents.count == 2
            && symbol.pathComponents[0] == next
        {
            reachable.insert(symbol.pathComponents[1])
        }
        queue += inheritedProtocols(of: next, in: graph)
    }
    let requirements = protocolRequirements(
        clauses,
        of: name,
        associated: reachable,
        described: described
    )
    return
        "ImplementedType(protocol: \(quoted(name)), inheriting: [\(inherited.map(quoted).joined(separator: ", "))], requirements: \(requirements), members: [\(members.joined(separator: ", "))])"
}

/// The requirements of a declaration's `where` clause, as written: `Self.SubSequence : Collection`,
/// `Self.Element == Self.SubSequence.Element`.
private func whereClauses(of text: String) -> [String] {
    guard let range = text.range(of: " where ") else { return [] }
    var clauses: [String] = []
    var depth = 0
    var current = ""
    for character in text[range.upperBound...] {
        switch character {
        case "<", "(", "[": depth += 1
        case ">", ")", "]": depth -= 1
        default: break
        }
        if character == ",", depth == 0 {
            clauses.append(current.trimmingCharacters(in: .whitespaces))
            current = ""
        } else {
            current.append(character)
        }
    }
    clauses.append(current.trimmingCharacters(in: .whitespaces))
    return clauses.filter { !$0.isEmpty }
}

/// A protocol's where clauses as the requirements on each name they constrain, written as a
/// function's where clause is: `SubSequence.Element == Element` is a parameter named
/// `SubSequence.Element` equal to `Element`. Of two names a same-type requirement relates, the
/// longer is the one constrained. A clause Swiit can't write is left out and reported.
private func protocolRequirements(
    _ clauses: [String],
    of protocolName: String,
    associated: Set<String>,
    described: Set<String>
) -> String {
    // `Self.Indices.Element` as the path `Indices.Element`; nil if it isn't one of the protocol's.
    func path(_ text: String) -> String? {
        var parts = text.trimmingCharacters(in: .whitespaces).split(separator: ".").map(String.init)
        if parts.first == "Self" { parts.removeFirst() }
        guard let first = parts.first, associated.contains(first),
            parts.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } })
        else { return nil }
        return parts.joined(separator: ".")
    }
    var constraints: [String: [String]] = [:]
    var order: [String] = []
    func add(_ name: String, _ constraint: String) {
        if constraints[name] == nil { order.append(name) }
        if constraints[name]?.contains(constraint) != true {
            constraints[name, default: []].append(constraint)
        }
    }
    for clause in clauses {
        if let equals = clause.range(of: " == ") {
            let left = String(clause[..<equals.lowerBound])
            let right = String(clause[equals.upperBound...])
            if let leftPath = path(left), let rightPath = path(right) {
                let (constrained, other) =
                    rightPath.split(separator: ".").count > leftPath.split(separator: ".").count
                    ? (rightPath, leftPath) : (leftPath, rightPath)
                add(constrained, ".equals(.parameter(\(quoted(other))))")
            } else if let leftPath = path(left), leaves[right] != nil {
                add(leftPath, ".equals(\(typeExpression(.named(right, []))))")
            } else {
                leftOut.append(
                    LeftOut(
                        reason: "protocol requirement \(clause)",
                        owner: protocolName,
                        member: ""
                    )
                )
            }
        } else if let colon = clause.range(of: " : ") {
            let conformed = String(clause[colon.upperBound...])
            guard let constrained = path(String(clause[..<colon.lowerBound])),
                described.contains(conformed)
            else {
                leftOut.append(
                    LeftOut(
                        reason: "protocol requirement \(clause)",
                        owner: protocolName,
                        member: ""
                    )
                )
                continue
            }
            add(constrained, ".conforms(to: \(hostType(conformed)))")
        }
    }
    return "["
        + order.map {
            "Symbol.GenericParameter(name: \(quoted($0)), constraints: [\(constraints[$0]!.joined(separator: ", "))])"
        }
        .joined(separator: ", ") + "]"
}

/// The protocols an associated type must conform to, from `associatedtype Index : Comparable`.
private func associatedConformances(of symbol: Symbol) -> [String] {
    let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
    guard let colon = text.firstIndex(of: ":") else { return [] }
    let rest = text[text.index(after: colon)...]
    // Up to a default (`= Slice<Self>`) or a where clause, whichever comes first.
    let end = [rest.range(of: " where ")?.lowerBound, rest.range(of: "=")?.lowerBound]
        .compactMap { $0 }.min()
    return (end.map { rest[..<$0] } ?? rest)
        .split(separator: "&")
        .map { $0.trimmingCharacters(in: .whitespaces) }
}

/// A member of a protocol as a requirement, or as a default implementation where an extension
/// gives it (`isGiven`): its signature, with `Self` and the protocol's associated types
/// (`Self.Element`, `Element`) its type parameters.
private func describedRequirement(
    _ symbol: Symbol,
    of protocolName: String,
    associated: Set<String>,
    described: Set<String>,
    isGiven: Bool
) throws -> String {
    let made = isGiven ? "ImplementedSymbol.defaultImplementation" : "ImplementedSymbol.requirement"
    let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
    let declaration = try parseDeclaration(text)
    if declaration.isSubscript { throw Unsupported(reason: "protocol subscript") }
    let parameterNames = associated.union(declaration.generics.keys).union(["Self"])

    // A type as the requirement writes it, or nil if Swiit can't say it.
    func written(_ type: SType) throws -> SType {
        switch type {
        case .named(let name, let arguments):
            let arguments = try arguments.map(written)
            if parameterNames.contains(name), arguments.isEmpty { return type }
            // A lazy sequence Swift gives back (`PrefixSequence<Self>`), as the array it would
            // give, as for a type's members.
            if let held = heldSequences[name], held.parameters.count == arguments.count {
                let bindings = Dictionary(uniqueKeysWithValues: zip(held.parameters, arguments))
                return .held(try written(substitute(held.element, bindings)))
            }
            if ["Int", "Double", "Bool", "String"].contains(name) || leaves[name] != nil
                || types[name] != nil && !arguments.isEmpty
            {
                return .named(name, arguments)
            }
            throw Unsupported(reason: "protocol member type \(name)")
        case .member(.named("Self", []), let name) where associated.contains(name):
            return .named(name, [])
        case .member: throw Unsupported(reason: "protocol member type \(type)")
        case .array(let element): return .array(try written(element))
        case .dictionary(let key, let value):
            return .dictionary(try written(key), try written(value))
        case .optional(let wrapped): return .optional(try written(wrapped))
        case .function(let parameters, let result, let throwing, let isAsync):
            return .function(
                try parameters.map(written),
                try written(result),
                throwing: throwing,
                async: isAsync
            )
        case .inOut(let inner): return .inOut(try written(inner))
        case .held(let element): return .held(try written(element))
        case .someSequence(let element): return .someSequence(try written(element))
        case .tuple(let elements):
            return .tuple(try elements.map { .init(label: $0.label, type: try written($0.type)) })
        }
    }

    let parameters = try declaration.parameters.map {
        try describedParameter($0, try written($0.type))
    }
    let returns = try written(declaration.returns ?? .tuple([]))
    let throwing =
        declaration.rethrowing ? ".rethrowing" : declaration.throwing ? ".any" : ".no"
    let signature =
        "Symbol.Signature(parameters: [\(parameters.joined(separator: ", "))], returns: \(typeExpression(returns)), throwing: \(throwing), isAsync: \(declaration.isAsync), generics: \(genericParametersDescription(declaration.generics)))"
    let head =
        "name: \(quoted(declaration.name)), summary: \(quoted(symbol.summary)), \(attributesCode(of: text))"
    switch declaration.kind {
    case .initializer:
        return
            "\(made)(.initializer(Symbol.Initializer(summary: \(quoted(symbol.summary)), \(attributesCode(of: text))signature: \(signature))))"
    case .property:
        let settable = text.contains("set }") || text.contains("set}")
        return
            "\(made)(.property(Symbol.Property(\(head)type: \(typeExpression(returns)), isSettable: \(settable), isStatic: \(declaration.isStatic))))"
    case .method:
        return
            "\(made)(.method(Symbol.Method(\(head)signature: \(signature), isMutating: \(declaration.isMutating), isStatic: \(declaration.isStatic))))"
    }
}
