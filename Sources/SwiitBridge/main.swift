// Reads a Swift module's symbol graph and writes the Swift that bridges its types' members to
// Swiit: each member's signature, for the checker, and glue that converts Swiit values, calls
// Swift and converts back.
//
//   swiit-bridge --package <dir> --module <Target> --output <file> [--config swiit-bridge.json]
//   swiit-bridge <Module.symbols.json> <output.swift> [<Other@Module.symbols.json>...] [flags]
//
// The first builds from a package's target: the generator makes the symbol graphs itself (with a
// stub in place of the output, which is part of the module), and bridges what the module has for
// scripts: each struct or enum that is `BridgedValue` and has a public member, and the enums
// that convert themselves. The configuration names the rest (`Configuration`): types and functions
// that are not found that way, a type another module defines that this one extends (`Date`), the
// types other bridges describe, renames. The second is given a graph and everything else in flags;
// it is how the standard library, Foundation and swift-system are bridged.
//
// The flags: `--manifest <file>` writes what this platform has, and `--also <file>` another
// platform's, so that only what both have is bridged; `--report <file>` writes each member left
// out, with the reason. `--name <Name>` names the output's enum (`<Name>Bridge`), `--type <Type>`
// each type to bridge (`Dictionary`, `FilePath.Component`; the graph says what it is generic over),
// `--function <name>` a top-level function with all its overloads (the output lists them as
// `functions`), `--access <level>` the access of what it declares (`public`, the default, or
// `internal`), `--in-module <Module>` the module the output is a file of, which it does not import
// (`Swiit` for Swiit's own files). `--boxed` names the types another bridge describes (held as Swift
// values, `Date`), `--convertible` those that convert themselves (`BridgedValue`, as an enum
// does), `--import` a module whose types the glue spells, and `--rename Type.member=name` gives a
// member another name for scripts (`Date.shown=description`). `--preconditions` names the table of
// members that trap on some arguments (`Bridges/preconditions.json`), which the glue checks first. A member is bridged if it is declared
// `public`, whatever the access of its type.
//
// The output is a description of the types, `ImplementedType` and `ImplementedSymbol`, which compiles in any
// package that imports Swiit. A member is bridged only if every type in its signature is one Swiit
// can pass or hold (see `supported`); the rest are left out, and counted on stderr.
//
// The pieces: SymbolGraph reads the graph; SwiftTypes and Declarations parse
// a declaration's text; Bridging says what Swiit can hold, and Conversions
// how a value crosses; Members makes one member's glue; Description writes the
// types as `ImplementedType`s. This file is the program that uses them.
import Foundation

// MARK: Main

let arguments: [String]
do {
    arguments = try preparedArguments()
} catch {
    FileHandle.standardError.write(Data("swiit-bridge: \(error)\n".utf8))
    exit(2)
}
guard arguments.count >= 3 else {
    FileHandle.standardError.write(
        Data(
            "usage: swiit-bridge <Module.symbols.json> <output.swift> [<Other@Module.symbols.json>...] [--manifest <file>] [--also <file>...] [--report <file>] --name <Name> --type <Type>... [--access <level>] [--in-module <Module>] [--boxed <Type>...] [--convertible <Type>...] [--function <name>...] [--rename Type.member=name...] [--import <Module>...] [--as-array <Type>...] [--preconditions <file>]\n"
                .utf8
        )
    )
    exit(2)
}
/// After the output: the graphs of other modules that add to this one's
/// types; `--manifest <file>`, where to write what this platform has; and
/// `--also <file>`, another platform's, so that only what both have is bridged.
nonisolated(unsafe) var extraGraphs: [String] = []  // safe: the generator runs on one thread
nonisolated(unsafe) var manifestPath: String?  // safe: the generator runs on one thread
nonisolated(unsafe) var otherPlatformPaths: [String] = []  // safe: the generator runs on one thread
/// `--report <file>`: where to write each member left out, with the reason it was.
nonisolated(unsafe) var reportPath: String?  // safe: the generator runs on one thread
/// `--name <Name>`: the output declares `<Name>Bridge`.
nonisolated(unsafe) var bridgeName: String?  // safe: the generator runs on one thread
/// `--type <Type>`: the types to bridge, by the name the module gives them.
nonisolated(unsafe) var typeNames: [String] = []  // safe: the generator runs on one thread
/// `--boxed <Type>`: types another bridge describes, held as they are.
nonisolated(unsafe) var boxedNames: [String] = []  // safe: the generator runs on one thread
/// `--convertible <Type>`: types that are `BridgedValue`, and cross as their own value.
nonisolated(unsafe) var convertibleNames: [String] = []  // safe: the generator runs on one thread
/// `--function <name>`: the top-level functions to bridge, every overload of each.
nonisolated(unsafe) var functionNames: [String] = []  // safe: the generator runs on one thread
/// The functions named, as opposed to found: all their overloads are bridged, whatever their access;
/// of a found one, the public overloads.
nonisolated(unsafe) var namedFunctions: Set<String> = []  // safe: the generator runs on one thread
/// `--as-array <Type>`: lazy sequence types held as the array they give (`HeldSequences.swift`).
nonisolated(unsafe) var asArrayNames: [String] = []  // safe: the generator runs on one thread
/// `--preconditions <file>`: when a member would trap, and what a script is told (`Preconditions.swift`).
nonisolated(unsafe) var preconditionsPath: String?  // safe: the generator runs on one thread
/// `--own-subscripts <Type>`: types whose subscripts the interpreter has of its own (a list's).
nonisolated(unsafe) var ownSubscripts: Set<String> = []  // safe: the generator runs on one thread
/// `--specialize Protocol=Type,Type` (`Specialization.swift`).
/// `--import <Module>`: modules the glue names types of, besides the one it bridges.
nonisolated(unsafe) var importNames: [String] = []  // safe: the generator runs on one thread
/// `--rename Type.member=name`: a member scripts know under another name than Swift's.
nonisolated(unsafe) var renames: [String: String] = [:]  // safe: the generator runs on one thread
/// `--config <file>`: settings the flags would give.
nonisolated(unsafe) var configurationPath: String?  // safe: the generator runs on one thread
/// Types the module has that scripts do not (the configuration's `skip`).
nonisolated(unsafe) var skipNames: [String] = []  // safe: the generator runs on one thread
/// The configuration's `discover` setting.
nonisolated(unsafe) var discoversByAccess = false  // safe: the generator runs on one thread
/// `--access <level>`: the access level of what the output declares.
nonisolated(unsafe) var access = "public"  // safe: the generator runs on one thread
/// `--in-module <Module>`: the module the output is a file of, if it is one of a module's own.
nonisolated(unsafe) var outputModule: String?  // safe: the generator runs on one thread
do {
    let rest = Array(arguments.dropFirst(3))
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--manifest" where i + 1 < rest.count: manifestPath = rest[i + 1]; i += 2
        case "--also" where i + 1 < rest.count: otherPlatformPaths.append(rest[i + 1]); i += 2
        case "--report" where i + 1 < rest.count: reportPath = rest[i + 1]; i += 2
        case "--name" where i + 1 < rest.count: bridgeName = rest[i + 1]; i += 2
        case "--type" where i + 1 < rest.count: typeNames.append(rest[i + 1]); i += 2
        case "--boxed" where i + 1 < rest.count: boxedNames.append(rest[i + 1]); i += 2
        case "--convertible" where i + 1 < rest.count:
            convertibleNames.append(rest[i + 1]); i += 2
        case "--function" where i + 1 < rest.count: functionNames.append(rest[i + 1]); i += 2
        case "--as-array" where i + 1 < rest.count: asArrayNames.append(rest[i + 1]); i += 2
        case "--preconditions" where i + 1 < rest.count:
            preconditionsPath = rest[i + 1]; i += 2
        case "--own-subscripts" where i + 1 < rest.count:
            ownSubscripts.insert(rest[i + 1]); i += 2
        case "--specialize" where i + 1 < rest.count: addSpecialization(rest[i + 1]); i += 2
        case "--import" where i + 1 < rest.count: importNames.append(rest[i + 1]); i += 2
        case "--rename" where i + 1 < rest.count:
            let pair = rest[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { renames[pair[0]] = pair[1] }
            i += 2
        case "--config" where i + 1 < rest.count: configurationPath = rest[i + 1]; i += 2
        case "--access" where i + 1 < rest.count: access = rest[i + 1]; i += 2
        case "--in-module" where i + 1 < rest.count: outputModule = rest[i + 1]; i += 2
        default: extraGraphs.append(rest[i]); i += 1
        }
    }
}
if let configurationPath {
    let configuration: Configuration
    do {
        configuration = try Configuration.read(configurationPath)
    } catch {
        FileHandle.standardError.write(Data("swiit-bridge: \(configurationPath): \(error)\n".utf8))
        exit(2)
    }
    bridgeName = bridgeName ?? configuration.name
    outputModule = outputModule ?? configuration.inModule
    if access == "public", let level = configuration.access { access = level }
    typeNames += configuration.types ?? []
    functionNames += configuration.functions ?? []
    boxedNames += configuration.boxed ?? []
    convertibleNames += configuration.convertible ?? []
    skipNames += configuration.skip ?? []
    discoversByAccess = configuration.discover == "public"
    importNames += configuration.imports ?? []
    asArrayNames += configuration.asArray ?? []
    renames.merge(configuration.rename ?? [:]) { flag, _ in flag }
}
/// What the other platforms declare, by module: a member is bridged only if
/// every one of them has it.
let otherPlatforms: [Set<String>] = try otherPlatformPaths.map {
    Set(try Manifest(contentsOf: $0).members)
}
/// What this platform declares, whatever the others have and whatever the
/// generator can make of it.
nonisolated(unsafe) var thisPlatform: Set<String> = []  // safe: the generator runs on one thread
func readGraph(_ path: String) throws -> Graph {
    try JSONDecoder().decode(Graph.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
}
/// The module's graph, with what other modules add to its types and
/// protocols (`_StringProcessing`'s `contains(_:)` on Collection).
nonisolated(unsafe) var addedByOthers: Set<String> = []  // safe: the generator runs on one thread
nonisolated(unsafe) var extraModules: [String] = []  // safe: the generator runs on one thread
let graph: Graph = try {
    var graph = try readGraph(arguments[1])
    for path in extraGraphs {
        let extra = try readGraph(path)
        if !extraModules.contains(extra.module.name) { extraModules.append(extra.module.name) }
        addedByOthers.formUnion(extra.symbols.map(\.identifier.precise))
        graph = Graph(
            module: graph.module,
            symbols: graph.symbols + extra.symbols,
            relationships: graph.relationships + extra.relationships
        )
    }
    return graph
}()

do {
    if let preconditionsPath { try loadPreconditions(preconditionsPath) }
    try loadHeldSequences(asArrayNames, in: graph)
} catch {
    FileHandle.standardError.write(Data("swiit-bridge: \(error)\n".utf8))
    exit(2)
}
guard let bridgeName else {
    FileHandle.standardError.write(Data("swiit-bridge: --name is needed\n".utf8))
    exit(2)
}
// Given settings: the types and functions the module has for scripts, and those they name.
if configurationPath != nil {
    convertibleNames += selfConvertingEnums(in: graph)
    typeNames =
        discoveredTypes(
            in: graph,
            // Not the enum this writes, which the module has for the registration of the rest.
            skipping: Set(skipNames + convertibleNames + typeNames + ["\(bridgeName ?? "")Bridge"]),
            byAccess: discoversByAccess
        )
        + typeNames
    namedFunctions = Set(functionNames)
    functionNames = discoveredFunctions(in: graph, skipping: Set(skipNames)) + functionNames
}
/// The types the module being bridged defines, which it can say are `BridgedValue`: what the output
/// writes for them is their `implementation`, and the conformance where they have none.
let ownedTypeNames: [String] =
    configurationPath != nil && graph.module.name == outputModule
    ? discoveredTypes(
        in: graph,
        skipping: Set(skipNames + convertibleNames + ["\(bridgeName ?? "")Bridge"]),
        byAccess: discoversByAccess
    )
    : []
let alreadyBridgedTypes = bridgedTypesDeclaredIn(graph)
// safe: the generator runs on one thread
nonisolated(unsafe) var hostTypeNames: [String: String] = [:]
/// The types to bridge, with the generic parameters the graph gives each.
let bridgedTypeNames: [(String, [String])] = try typeNames.map { name in
    let path = name.split(separator: ".").map(String.init)
    // A type another module defines is known here by the extensions this module gives it.
    guard
        let symbol = graph.symbols.first(where: {
            $0.pathComponents == path
                && ["swift.struct", "swift.enum", "swift.extension"].contains($0.kind.identifier)
        })
    else {
        FileHandle.standardError.write(
            Data(
                "swiit-bridge: \(graph.module.name) has no struct, enum or extension of \(name)\n"
                    .utf8
            )
        )
        exit(2)
    }
    return (name, symbol.swiftGenerics?.parameters?.map(\.name) ?? [])
}
for symbol in graph.symbols
where symbol.kind.identifier == "swift.typealias" && symbol.pathComponents.count == 1 {
    let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
    guard let equals = text.range(of: "=") else { continue }
    var reader = Reader(String(text[equals.upperBound...]))
    if let target = try? reader.type() { topLevelAliases[symbol.pathComponents[0]] = target }
}
for name in boxedNames { leaves[name] = boxedLeaf(name) }
for name in convertibleNames {
    leaves[name] = Leaf({ "try \(name)(\($0))" }, { "\($0).value" })
}

// Other types that aren't generic, Swiit having no value of its own for
// them (Date, FilePath), are held as they are, boxed.
for (name, parameters) in bridgedTypeNames where parameters.isEmpty && leaves[name] == nil {
    leaves[name] = boxedLeaf(name)
}
/// Members Swiit has its own way: the textual form of the types it
/// formats, and a dictionary's keys and values, which are arrays rather
/// than Swift's views.
let swiitOwn: [String: Set<String>] = [
    "Array": ["description", "debugDescription"],
    "Optional": ["description", "debugDescription"],
    "Dictionary": ["description", "debugDescription", "keys", "values"],
]

var typeIDs: [[String]: String] = [:]
for symbol in graph.symbols
where symbol.kind.identifier == "swift.struct" || symbol.kind.identifier == "swift.enum" {
    typeIDs[symbol.pathComponents] = symbol.identifier.precise
}
let symbolsByID = Dictionary(
    graph.symbols.map { ($0.identifier.precise, $0) },
    uniquingKeysWith: { first, _ in first }
)

/// The protocols the module declares: where their members are listed.
let protocolNames = Set(
    graph.symbols.filter { $0.kind.identifier == "swift.protocol" }.map(\.pathComponents[0])
)

// The protocols of the module, which its types conform to and scripts conform to, extend and are
// generic over (`Protocols.swift`).
let protocolsToDescribe = describedProtocolNames(in: graph)
let describedProtocols = Set(protocolsToDescribe)

/// Whether the protocol named is one a description has: not the standard library's plumbing.
func isDescribable(_ name: String) -> Bool { !name.hasPrefix("_") }

/// `name` and the protocols it takes in, as the graph relates them.
func protocolClosure(of name: String) -> [String] {
    var found: [String] = []
    var queue = [name]
    while let next = queue.popLast() {
        guard !found.contains(next) else { continue }
        found.append(next)
        queue += inheritedProtocols(of: next, in: graph)
    }
    return found
}

// safe: the generator runs on one thread
nonisolated(unsafe) var types: [String: LoweredHostType] = [:]
for (name, parameters) in bridgedTypeNames {
    var type = LoweredHostType(name: name, parameters: parameters)
    let path = name.split(separator: ".").map(String.init)
    for symbol in graph.symbols
    where symbol.pathComponents.dropLast() == path[...]
        && symbol.kind.identifier == "swift.typealias"
    {
        let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
        guard let equals = text.range(of: "=") else { continue }
        var reader = Reader(String(text[equals.upperBound...]))
        if let target = try? reader.type() { type.associated[symbol.pathComponents.last!] = target }
    }
    types[name] = type
}
for (name, _) in bridgedTypeNames {
    var type = types[name]!
    let id = typeIDs[name.split(separator: ".").map(String.init)]
    for relationship in graph.relationships
    where relationship.kind == "conformsTo" && relationship.source == id {
        let proto =
            relationship.targetFallback.map { String($0.split(separator: ".").last!) }
            ?? symbolsByID[relationship.target]?.pathComponents.last ?? ""
        type.allConformances.insert(proto)
        // A conformance to a protocol is one to those it takes in, which the graph may not name.
        // Those of another module (Foundation's `Date` is Equatable) are described with it.
        let protocols = protocolClosure(of: proto).filter(isDescribable)
        guard !protocols.isEmpty else { continue }
        // What the generic parameters must be for it, if Swiit can say.
        var needs: [String: [String]] = [:]
        var sayable = true
        for constraint in relationship.swiftConstraints ?? []
        where !alwaysMet.contains(constraint.rhs) {
            if strideFix(constraint) { needs["Bound"] = ["=Int"]; continue }
            if constraint.lhs.contains(".") { continue }  // Bound.Stride, with Bound an Int
            if isDescribable(constraint.rhs) {
                if needs[constraint.lhs] != ["=Int"] {
                    needs[constraint.lhs, default: []].append(constraint.rhs)
                }
            } else {
                sayable = false
            }
        }
        guard sayable else { continue }
        // Of a conformance declared more than once, the least demanding.
        for proto in protocols {
            if let existing = type.conformances[proto],
                existing.values.map(\.count).reduce(0, +) <= needs.values.map(\.count).reduce(0, +)
            {
                continue
            }
            type.conformances[proto] = needs.mapValues { Array(Set($0)).sorted() }
        }
    }
    types[name] = type
}

/// The modules the output imports: the one it bridges (unless the output is a file of it, or it
/// is the standard library) and those that add to its types.
let moduleImports =
    ((graph.module.name == "Swift" || graph.module.name == outputModule ? [] : [graph.module.name])
    + extraModules + importNames)
    .filter { $0 != outputModule }
    .map { "import \($0)\n" }.joined()
var output = """
    // swift-format-ignore-file
    // Generated by swiit-bridge from the \(graph.module.name) module's symbol graph.
    // Don't edit: the bridge generator (swiit-bridge) remakes it.
    import Foundation
    \(moduleImports)
    \(outputModule == "Swiit" ? "" : "import Swiit\n")
    \(access) enum \(bridgeName)Bridge {
        \(access) static let types: [ImplementedType] = [


    """
var skipped: [String: Int] = [:]
/// Each member the generator could not bridge, as `reason`, the type it is of and its name, for
/// `--report`. (A reason names what was unsupported, so the same kind of gap groups together.)
struct LeftOut {
    let reason: String
    let owner: String
    let member: String
}
nonisolated(unsafe) var leftOut: [LeftOut] = []  // safe: the generator runs on one thread
var counts: [String: Int] = [:]
/// Each member is a declaration of its own, not an element of one big
/// array: Swift checks an expression at a time, and 80 closures in a literal
/// take gigabytes to check together.
nonisolated(unsafe) var declarations: [String] = []  // safe: the generator runs on one thread
func declare(_ expression: String) -> String {
    let name = "member\(declarations.count)"
    declarations.append(
        "    private static let \(name): ImplementedSymbol = \(expression)\n"
    )
    return name
}

for (name, _) in bridgedTypeNames {
    // A type of another module is known to the generator as it is: what is made is only what this
    // module adds to it.
    let owner = types[name] ?? LoweredHostType(name: name, parameters: [])
    var members: [String] = []
    let kinds = [
        "swift.method", "swift.property", "swift.init", "swift.type.method", "swift.type.property",
        "swift.func.op", "swift.subscript",
    ]
    // Its own members, then those of the protocols it conforms to, whether
    // required or added by an extension (`Collection.contains`,
    // `Sequence.max`), which the graph lists under the protocol, not the
    // type. The type's own member of the same name and labels hides the
    // protocol's, as in Swift (`Set.union(_: Sequence)` over
    // `SetAlgebra.union(_: Self)`); if it can't be bridged, the protocol's is
    // what there is (String's `reversed` gives a ReversedCollection, which
    // Swiit has no value for, but Sequence's gives an array).
    let path = name.split(separator: ".").map(String.init)
    // A declaration written in terms of `Self` is a protocol's, which a newer graph lists under the
    // type too; the type's own, of the same shape, comes first and is the one that is kept.
    let ownSymbols = graph.symbols.filter { $0.pathComponents.dropLast() == path[...] }
        .partitioned(by: { symbol in
            !(symbol.declarationFragments ?? []).map(\.spelling).joined().contains("Self.")
        })
    var candidates = ownSymbols.map { ($0, [Constraint]()) }
    // A range is a sequence only when `Bound: Strideable` with a
    // SignedInteger stride: for Swiit, when Bound is Int.
    let conditions =
        name == "Range" || name == "ClosedRange"
        ? [
            Constraint(kind: "conformance", lhs: "Bound", rhs: "Strideable"),
            Constraint(kind: "conformance", lhs: "Bound.Stride", rhs: "SignedInteger"),
        ]
        : []
    candidates += graph.symbols
        .filter {
            // Not initializers: a protocol's is a requirement the type meets
            // with its own, which isn't the same call.
            $0.pathComponents.count == 2 && protocolNames.contains($0.pathComponents[0])
                && $0.kind.identifier != "swift.init"
                && owner.allConformances.contains($0.pathComponents[0])
        }
        .map { ($0, conditions) }
    var bridgedShapes: Set<String> = []
    // One member for each key, in the order first seen: of declarations with the same key, the one
    // a call may leave the most out of, which Swift picks for such a call and which does what the
    // others do with the argument given.
    var kept: [BridgedMember] = []
    var keptIndex: [String: Int] = [:]
    let ownCount = ownSymbols.count
    for (index, (symbol, conditions)) in candidates.enumerated() {
        guard kinds.contains(symbol.kind.identifier), symbol.accessLevel == "public",
            available(symbol)
        else {
            continue
        }
        let title = symbol.pathComponents.last!
        // Operators of a type from another module: the standard library's
        // (Int, String…) are the host's own, which doesn't ask Swift.
        let isOperator = symbol.kind.identifier == "swift.func.op"
        guard !title.hasPrefix("_"),
            title.first?.isLetter ?? false || isOperator && graph.module.name != "Swift"
        else {
            continue
        }
        // The interpreter's own, which a host does not call.
        if title.hasPrefix("swiit") { continue }
        if symbol.kind.identifier == "swift.subscript" && ownSubscripts.contains(name) { continue }
        if isOperator && graph.module.name == "Swift" { continue }
        if swiitOwn[name]?.contains(title) ?? false { continue }
        // What this platform declares, whether or not the generator can bridge
        // it (a graph's shape differs by platform, and so does what can be made
        // of it, but a name and its labels are the same); and what's bridged
        // is what all of them declare.
        let declared = "\(name)\t\(symbol.kind.identifier)\t\(title)"
        thisPlatform.insert(declared)
        guard otherPlatforms.allSatisfy({ $0.contains(declared) }) else {
            skipped["other-platform", default: 0] += 1
            continue
        }
        do {
            for bridged in try bridgeAll(symbol, of: owner, given: conditions) {
                let (key, shape) = (bridged.key, bridged.shape)
                if let position = keptIndex[key] {
                    if bridged.isWider(than: kept[position]) { kept[position] = bridged }
                    continue
                }
                // What another module adds is an overload, not a default.
                if index >= ownCount, bridgedShapes.contains(shape),
                    !addedByOthers.contains(symbol.identifier.precise)
                {
                    continue
                }
                if index < ownCount { bridgedShapes.insert(shape) }
                keptIndex[key] = kept.count
                kept.append(bridged)
                counts[name, default: 0] += 1
            }
        } catch let unsupported as Unsupported {
            // SWIIT_BRIDGE_DEBUG=Set: why each of a type's members is left out.
            if ProcessInfo.processInfo.environment["SWIIT_BRIDGE_DEBUG"] == name {
                FileHandle.standardError.write(Data("\(title): \(unsupported.reason)\n".utf8))
            }
            skipped[
                unsupported.reason.split(separator: " ").first.map(String.init) ?? "?",
                default: 0
            ] += 1
            leftOut.append(LeftOut(reason: unsupported.reason, owner: name, member: title))
        }
    }
    members += kept.map { declare($0.code) }
    let context = Context(owner: owner, generics: Set(owner.genericParameters))
    // A type read from text by a generic initializer (`Double.init?<S: StringProtocol>(_:)`) has no
    // initializer taking a `String` of its own, which a script's text is: write one.
    if owner.parameters.isEmpty {
        let selfType = SType.named(name, [])
        let path = name.split(separator: ".").map(String.init)
        let textInitializers = graph.symbols.filter {
            $0.pathComponents == path + [$0.pathComponents.last!]
                && $0.kind.identifier == "swift.init" && available($0) && isTextInitializer($0)
        }
        let takesString = textInitializers.contains { symbol in
            let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
            if case .named("String", [])? = (try? parseDeclaration(text))?.parameters.first?.type {
                return true
            }
            return false
        }
        if !textInitializers.isEmpty, !takesString {
            members.append(
                declare(
                    """
                    ImplementedSymbol.initializer(summary: "The value the text spells, or nil.", \
                    signature: Symbol.Signature(parameters: [Symbol.Parameter(name: "text", type: .string)], \
                    returns: .optional(\(typeExpression(selfType))))) { arguments in
                    guard case .string(let text) = arguments[0].storage else { return .nothing }
                    return \(name)(text).map { \(toValue("$0", selfType)) } ?? .nothing
                    }
                    """
                )
            )
            counts[name, default: 0] += 1
        }
    }
    do {
        let typeName = "type\(declarations.count)"
        let associatedTypes = owner.associated
            .compactMap { key, value -> String? in
                guard let resolved = resolve(value, context),
                    supported(resolved, generics: context.generics, asParameter: false)
                else { return nil }
                return ".associatedType(\(quoted(key)), binding: \(typeExpression(resolved)))"
            }
            .sorted()
        let conformanceCode = owner.conformances.sorted { $0.key < $1.key }
            .map { "TypeRef(nativeType: \(quoted($0))): \(genericParametersDescription($1))" }
        declarations.append(
            """
                fileprivate static let \(typeName): ImplementedType = {
                    var type = ImplementedType(name: \(quoted(name)), members: [\((members + associatedTypes).joined(separator: ", "))])
                    type.genericParameters = [\(owner.parameters.map { "Symbol.GenericParameter(name: \(quoted($0)))" }.joined(separator: ", "))]
                    type.conformances = [\(conformanceCode.isEmpty ? ":" : conformanceCode.joined(separator: ", "))]
                    return type
                }()

            """
        )
        output += "        \(typeName),\n"
        hostTypeNames[name] = typeName
    }
}
output += "    ]\n"
let protocolDescriptions = protocolsToDescribe.map {
    describedProtocol($0, in: graph, describing: describedProtocols)
}
output +=
    "    \(access) static let protocols: [ImplementedType] = [\n"
    + protocolDescriptions.map { "        \($0),\n" }.joined() + "    ]\n"
// The module's names for protocols together (`Codable` is `Decodable & Encodable`).
let compositions = graph.symbols
    .filter {
        $0.kind.identifier == "swift.typealias" && $0.pathComponents.count == 1
            && $0.accessLevel == "public" && isDescribable($0.pathComponents[0]) && available($0)
    }
    .compactMap { symbol -> String? in
        let text = (symbol.declarationFragments ?? []).map(\.spelling).joined()
        guard let equals = text.range(of: "=") else { return nil }
        let parts = text[equals.upperBound...].split(separator: "&")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count > 1, parts.allSatisfy(describedProtocols.contains) else { return nil }
        return "\(quoted(symbol.pathComponents[0])): [\(parts.map(quoted).joined(separator: ", "))]"
    }
    .sorted()
output +=
    "    \(access) static let protocolCompositions: [String: [String]] = [\n"
    + (compositions.isEmpty ? "        :\n" : compositions.map { "        \($0),\n" }.joined())
    + "    ]\n"
if !functionNames.isEmpty {
    var functions: [String] = []
    for name in functionNames {
        let candidates = graph.symbols.filter {
            $0.pathComponents.count == 1 && $0.pathComponents[0].hasPrefix("\(name)(")
                && $0.kind.identifier == "swift.func" && available($0)
                && (configurationPath == nil || namedFunctions.contains(name)
                    || $0.accessLevel == "public")
        }
        if candidates.isEmpty {
            FileHandle.standardError.write(
                Data("swiit-bridge: \(graph.module.name) has no function \(name)\n".utf8)
            )
            exit(2)
        }
        var seen: Set<String> = []
        for symbol in candidates {
            do {
                for bridged in try bridgeAll(
                    symbol,
                    of: LoweredHostType(name: "", parameters: []),
                    isFree: true
                ) {
                    guard seen.insert(bridged.key).inserted else { continue }
                    functions.append(declare(bridged.code))
                }
            } catch let unsupported as Unsupported {
                leftOut.append(LeftOut(reason: unsupported.reason, owner: "", member: name))
            }
        }
    }
    output +=
        "    \(access) static let functions: [ImplementedSymbol] = [\(functions.joined(separator: ", "))]\n"
}
output += declarations.joined(separator: "\n") + "}\n"
// A type of the module says what scripts see of it, and is `BridgedValue` if it did not say so.
for name in ownedTypeNames {
    guard let typeName = hostTypeNames[name], types[name]?.parameters.isEmpty ?? true else {
        continue
    }
    output += """

        extension \(name)\(alreadyBridgedTypes.contains(name) ? "" : ": BridgedValue") {
            \(access) static var implementation: ImplementedType { \(bridgeName)Bridge.\(typeName) }
        }

        """
}
try output.write(to: URL(fileURLWithPath: arguments[2]), atomically: true, encoding: .utf8)
if let manifestPath {
    try Manifest(
        platform: Manifest.current,
        module: graph.module.name,
        members: thisPlatform.sorted()
    )
    .write(to: manifestPath)
}
if let reportPath {
    let lines =
        leftOut.sorted { ($0.reason, $0.owner, $0.member) < ($1.reason, $1.owner, $1.member) }
        .map { line -> String in
            let kind = line.reason.split(separator: " ").first.map(String.init) ?? "?"
            return "\(kind)\t\(line.reason)\t\(line.owner)\t\(line.member)"
        }
    try (["kind\treason\ttype\tmember"] + lines).joined(separator: "\n")
        .appending("\n").write(toFile: reportPath, atomically: true, encoding: .utf8)
}
if let reportPath {
    let unchecked = reportPath.replacingOccurrences(of: ".tsv", with: "-unchecked.tsv")
    try (["type\tmember"] + uncheckedMembers.sorted()).joined(separator: "\n")
        .appending("\n").write(toFile: unchecked, atomically: true, encoding: .utf8)
}
let total = counts.values.reduce(0, +)
FileHandle.standardError.write(
    Data(
        "bridged \(total) members (\(bridgedTypeNames.map { "\($0.0) \(counts[$0.0] ?? 0)" }.joined(separator: ", "))); left out: \(skipped.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key) \($0.value)" }.joined(separator: ", "))\n"
            .utf8
    )
)

extension Array {
    /// The elements that satisfy `predicate`, then the rest, each in their order.
    func partitioned(by predicate: (Element) -> Bool) -> [Element] {
        filter(predicate) + filter { !predicate($0) }
    }
}
