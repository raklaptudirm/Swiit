import Foundation

// Swift's protocols, described for the checker: what each asks of the types that conform to it and
// what its extensions give them, written in terms of `Self` and its associated types. Nothing of a
// protocol's runs (a call reaches the member of the value it is made on), so a description has no
// glue: its members are `ImplementedSymbol.requirement`s.

/// The protocols of the module to describe: those a bridged type conforms to, and those they take
/// in, that are public and not the standard library's own plumbing (`_`) or what every value meets.
func describedProtocolNames(in graph: Graph, conformedTo names: Set<String>) -> [String] {
    let declared = Dictionary(
        graph.symbols
            .filter {
                $0.kind.identifier == "swift.protocol" && $0.pathComponents.count == 1
                    && $0.accessLevel == "public" && !$0.pathComponents[0].hasPrefix("_")
                    && !alwaysMet.contains($0.pathComponents[0]) && available($0)
            }
            .map { ($0.pathComponents[0], $0.identifier.precise) },
        uniquingKeysWith: { first, _ in first }
    )
    var found: Set<String> = []
    var queue = Array(names.filter { declared[$0] != nil })
    while let name = queue.popLast() {
        guard found.insert(name).inserted else { continue }
        queue += inheritedProtocols(of: name, in: graph).filter { declared[$0] != nil }
    }
    return found.sorted()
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
    ]
    var seen: Set<String> = []
    for symbol in graph.symbols
    where symbol.pathComponents.count == 2 && symbol.pathComponents[0] == name
        && kinds.contains(symbol.kind.identifier) && symbol.accessLevel == "public"
        && available(symbol)
    {
        let title = symbol.pathComponents[1]
        guard !title.hasPrefix("_"), title.first?.isLetter ?? false else { continue }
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
            let code = try describedRequirement(
                symbol,
                of: name,
                associated: associatedNames,
                described: described
            )
            // A requirement and the default an extension gives for it are declared alike: one is
            // enough.
            let declaration = (symbol.declarationFragments ?? []).map(\.spelling).joined()
            guard seen.insert(declaration).inserted else { continue }
            members.append(declare(code))
        } catch let unsupported as Unsupported {
            leftOut.append(LeftOut(reason: unsupported.reason, owner: name, member: title))
        } catch {
            leftOut.append(LeftOut(reason: "\(error)", owner: name, member: title))
        }
    }
    let inherited = inheritedProtocols(of: name, in: graph).filter(described.contains).sorted()
    return
        "ImplementedType(protocol: \(quoted(name)), inheriting: [\(inherited.map(quoted).joined(separator: ", "))], members: [\(members.joined(separator: ", "))])"
}

/// The protocols an associated type must conform to, from `associatedtype Index : Comparable`.
private func associatedConformances(of symbol: Symbol) -> [String] {
    let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
    guard let colon = text.firstIndex(of: ":") else { return [] }
    let rest = text[text.index(after: colon)...]
    let end = rest.range(of: " where ")?.lowerBound ?? rest.range(of: "=")?.lowerBound
    return (end.map { rest[..<$0] } ?? rest)
        .split(separator: "&")
        .map { $0.trimmingCharacters(in: .whitespaces) }
}

/// A member of a protocol as a requirement: its signature, with `Self` and the protocol's associated
/// types (`Self.Element`, `Element`) its type parameters.
private func describedRequirement(
    _ symbol: Symbol,
    of protocolName: String,
    associated: Set<String>,
    described: Set<String>
) throws -> String {
    let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
    let declaration = try parseDeclaration(text)
    if declaration.isSubscript || declaration.isOperator {
        throw Unsupported(reason: "protocol subscript or operator")
    }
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
            "ImplementedSymbol.requirement(.initializer(Symbol.Initializer(summary: \(quoted(symbol.summary)), \(attributesCode(of: text))signature: \(signature))))"
    case .property:
        let settable = text.contains("set }") || text.contains("set}")
        return
            "ImplementedSymbol.requirement(.property(Symbol.Property(\(head)type: \(typeExpression(returns)), isSettable: \(settable), isStatic: \(declaration.isStatic))))"
    case .method:
        return
            "ImplementedSymbol.requirement(.method(Symbol.Method(\(head)signature: \(signature), isMutating: \(declaration.isMutating), isStatic: \(declaration.isStatic))))"
    }
}
