import Foundation

// MARK: Bridging

/// Swiit's own values, and how Swift's are held in them.
struct Leaf {
    /// The Swift to make the Swift value from a Swiit `Value`, and the reverse.
    let from: (String) -> String
    let to: (String) -> String

    init(_ from: @escaping (String) -> String, _ to: @escaping (String) -> String) {
        self.from = from
        self.to = to
    }
}

/// A Swift type Swiit holds as it is, boxed: a `Date`, a `FilePath`.
func boxedLeaf(_ name: String) -> Leaf {
    Leaf(
        { "try \($0).unboxing(\(name).self)" },
        { "Value(boxing: \($0), as: .init(nativeType: \(quoted(name))))" }
    )
}

nonisolated(unsafe) var leaves: [String: Leaf] = [  // safe: the generator runs on one thread
    "Int": Leaf({ "try Int(\($0))" }, { "\($0).value" }),
    "Double": Leaf({ "try Double(\($0))" }, { "\($0).value" }),
    "Bool": Leaf({ "try Bool(\($0))" }, { "\($0).value" }),
    "String": Leaf({ "try String(\($0))" }, { "\($0).value" }),
    "Character": Leaf({ "try Character(\($0))" }, { "\($0).value" }),
    "Substring": Leaf({ "try Substring(\($0))" }, { "\($0).value" }),
]

// safe: the generator runs on one thread
/// A module's own top-level typealiases (`TimeInterval` is `Double`), which
/// a signature may use.
nonisolated(unsafe) var topLevelAliases: [String: SType] = [:]

/// Generic types Swiit holds as they are, boxed (`SwiftValue`), with Swiit's
/// values for their generic parameters: a `Set<Int>` is a `Set<Value>`.
let boxes: Set = ["Set", "ArraySlice", "Range", "ClosedRange"]

/// The protocols that refine `Sequence` in ways Swiit does not tell apart: a type that conforms to
/// one is a sequence to it.
let collectionProtocols: Set = [
    "Collection", "BidirectionalCollection", "RandomAccessCollection",
]

/// The protocols a type conforms to, as far as the checker needs to know.
let knownProtocols: Set = [
    "Equatable", "Hashable", "Comparable", "CustomStringConvertible", "Encodable", "Sequence",
    "Collection", "BidirectionalCollection", "RandomAccessCollection", "StandsForText",
    "ExpressibleByStringLiteral",
]
/// What Swiit's values (the stand-in for every generic parameter) can be.
let valueProtocols: Set = ["Equatable", "Hashable", "Comparable"]
/// Constraints every Swiit value meets, so they say nothing.
let alwaysMet: Set = ["Copyable", "Escapable", "Sendable", "SendableMetatype"]

struct LoweredHostType {
    /// `String`, `Set`.
    let name: String
    /// Its generic parameters, all of them.
    let parameters: [String]
    /// Those not fixed to a type (by `where Element == String`).
    var genericParameters: [String]
    var fixed: [String: SType] = [:]
    var associated: [String: SType] = [:]
    /// The protocols it conforms to that the checker knows, each with what
    /// its generic parameters must be for it.
    var conformances: [String: [String: [String]]] = [:]
    /// Every protocol it conforms to, for constraints like `Self: FixedWidthInteger`.
    var allConformances: Set<String> = []

    init(name: String, parameters: [String]) {
        self.name = name
        self.parameters = parameters
        self.genericParameters = parameters
    }
}

/// What a member's types are resolved against.
struct Context {
    var owner: LoweredHostType
    /// The member's own generic parameters, and the owner's.
    var generics: Set<String>
    /// Its parameters that are sequences, with their elements.
    var sequences: [String: SType] = [:]
}

/// The type a member's `Self` is.
func selfType(_ owner: LoweredHostType) -> SType {
    let arguments = owner.parameters.map { owner.fixed[$0] ?? .named($0, []) }
    switch owner.name {
    case "Array": return .array(arguments[0])
    case "Optional": return .optional(arguments[0])
    case "Dictionary": return .dictionary(arguments[0], arguments[1])
    default: return .named(owner.name, arguments)
    }
}

/// A type as a member of the context's owner sees it: `Self`, associated
/// types and sequence parameters replaced. Nil when it can't be bridged.
func resolve(_ type: SType, _ context: Context) -> SType? {
    let owner = context.owner
    switch type {
    case .named("Self", []):
        return selfType(owner)
    case .named(let name, let arguments):
        // A lazy sequence type that is held as the array it gives.
        if let held = resolveHeld(name, arguments, context) { return held }
        if arguments.isEmpty, let element = context.sequences[name] {
            return resolve(element, context).map(SType.someSequence)
        }
        if arguments.isEmpty, let target = topLevelAliases[name] { return resolve(target, context) }
        if context.generics.contains(name) || owner.genericParameters.contains(name) {
            return arguments.isEmpty ? type : nil
        }
        if arguments.isEmpty, let target = owner.associated[name] {
            return resolve(target, context)
        }
        if name == "Void" { return .tuple([]) }
        let resolved = arguments.compactMap { resolve($0, context) }
        guard resolved.count == arguments.count else { return nil }
        if name == "Array", resolved.count == 1 { return .array(resolved[0]) }
        if name == "Optional", resolved.count == 1 { return .optional(resolved[0]) }
        if name == "Dictionary", resolved.count == 2 {
            return .dictionary(resolved[0], resolved[1])
        }
        return .named(name, resolved)
    case .member(let base, let name): return resolveMember(base, name, context)
    case .array(let element): return resolve(element, context).map(SType.array)
    case .optional(let wrapped): return resolve(wrapped, context).map(SType.optional)
    case .dictionary(let key, let value):
        guard let key = resolve(key, context), let value = resolve(value, context) else {
            return nil
        }
        return .dictionary(key, value)
    case .tuple(let elements):
        let resolved = elements.compactMap { element in
            resolve(element.type, context).map { SType.Element(label: element.label, type: $0) }
        }
        return resolved.count == elements.count ? .tuple(resolved) : nil
    case .function(let parameters, let result, let throwing, let isAsync):
        let resolved = parameters.compactMap { resolve($0, context) }
        guard resolved.count == parameters.count, let result = resolve(result, context) else {
            return nil
        }
        return .function(resolved, result, throwing: throwing, async: isAsync)
    case .inOut(let inner):
        return resolve(inner, context).map(SType.inOut)
    case .held(let element):
        return resolve(element, context).map(SType.held)
    case .someSequence:
        return type
    }
}

/// `Base.name` as a member of the context's owner sees it: a sequence parameter's element, a
/// nested type, an associated type.
func resolveMember(_ base: SType, _ name: String, _ context: Context) -> SType? {
    let owner = context.owner
    // `S.Element`, for a sequence parameter S.
    if case .named(let parameter, []) = base, let element = context.sequences[parameter] {
        return name == "Element" ? resolve(element, context) : nil
    }
    // `FilePath.Component`: a nested type that's bridged too.
    if case .named(let outer, []) = base, types["\(outer).\(name)"] != nil {
        return .named("\(outer).\(name)", [])
    }
    guard let resolvedBase = resolve(base, context) else { return nil }
    // `Self.Element`: a generic parameter (on Array) or an associated type.
    if resolvedBase == selfType(owner) {
        if owner.genericParameters.contains(name) { return .named(name, []) }
        // `Self.Index` of a String, which has a type of its own to hold: `String.Index`.
        if types["\(owner.name).\(name)"] != nil { return .named("\(owner.name).\(name)", []) }
        if let target = owner.associated[name] { return resolve(target, context) }
    }
    // `Bound.Stride`, with Bound fixed to Int: Int's own.
    if case .named(let leaf, []) = resolvedBase, let other = types[leaf],
        let target = other.associated[name]
    {
        return resolve(target, Context(owner: other, generics: []))
    }
    return nil
}

/// A leaf type or a generic parameter: what can be in a box or a dictionary.
func isSimple(_ type: SType, generics: Set<String>) -> Bool {
    guard case .named(let name, []) = type else { return false }
    return leaves[name] != nil || generics.contains(name)
}

/// Whether Swiit can hold or pass `type`: its values, the leaf types above,
/// generic parameters (as Swiit values), boxes, and arrays, dictionaries,
/// optionals, tuples and closures of those. Closures only as parameters.
func supported(_ type: SType, generics: Set<String>, asParameter: Bool) -> Bool {
    switch type {
    case .named(let name, let arguments):
        if arguments.isEmpty { return isSimple(type, generics: generics) }
        // A key path, which Swiit reads by field name: `KeyPath<Element, V>`.
        // Only over generic parameters, which are Swiit's values: the path
        // reads fields of them, as it can't of a Character.
        if name == "KeyPath", arguments.count == 2 {
            return asParameter
                && arguments.allSatisfy {
                    if case .named(let n, []) = $0 { generics.contains(n) } else { false }
                }
        }
        return boxes.contains(name) && arguments.allSatisfy { isSimple($0, generics: generics) }
    case .array(let element), .optional(let element), .someSequence(let element):
        return supported(element, generics: generics, asParameter: false)
    case .dictionary(let key, let value):
        return isSimple(key, generics: generics) && isSimple(value, generics: generics)
    case .tuple(let elements):
        return elements.allSatisfy { element in
            if case .function = element.type { return false }
            return supported(element.type, generics: generics, asParameter: false)
        }
    case .function(let parameters, let result, _, let isAsync):
        // A closure that changes arguments in place (`reduce(into:)`'s) is called at once, and
        // waits for no one.
        let changes = parameters.contains { if case .inOut = $0 { true } else { false } }
        return asParameter && !(changes && isAsync)
            && parameters.allSatisfy { parameter in
                if case .inOut(let inner) = parameter {
                    return supported(inner, generics: generics, asParameter: false)
                }
                return supported(parameter, generics: generics, asParameter: false)
            }
            && supported(result, generics: generics, asParameter: false)
    case .inOut(let inner):
        // A parameter a function changes in place.
        return asParameter && supported(inner, generics: generics, asParameter: false)
    case .held(let element):
        return !asParameter && supported(element, generics: generics, asParameter: false)
    case .member:
        return false
    }
}
