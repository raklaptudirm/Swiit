import Foundation

struct Binding {
    enum Special {
        /// `self` in a struct's `init`, which may set its `let` properties.
        case initializing
    }

    /// Where the value lives, shared by every scope that has this
    /// variable: the one it was declared in, and closures that use it.
    let cell: Cell
    var value: Value {
        get { cell.value }
        nonmutating set { cell.value = newValue }
    }
    let mutable: Bool
    /// Its value is worked out on each read; looking at its type reads nothing.
    var isComputed: Bool { cell.computedType != nil }
    /// Declared with `func`.
    var isFunction = false
    var special: Special?

    init(value: Value, mutable: Bool, isFunction: Bool = false) {
        self.init(value: value, mutable: mutable, isFunction: isFunction, special: nil)
    }

    /// A variable that is already stored: the binding of a closure to the one it captured.
    init(cell: Cell, mutable: Bool) {
        self.cell = cell
        self.mutable = mutable
    }

    init(value: Value, mutable: Bool, isFunction: Bool = false, special: Special?) {
        cell = Cell(value)
        self.mutable = mutable
        self.isFunction = isFunction
        self.special = special
    }

    /// A name whose value, of the type given, is worked out each time it is read, like the host's
    /// `jobs`, and can't be assigned.
    init(computed value: @escaping () -> Value, type: TypeExpression) {
        cell = Cell(compute: value, type: type)
        mutable = false
    }

    /// A variable's storage, so a closure can share it without keeping the
    /// whole scope it's in.
    final class Cell {
        /// The value of a cell that is not computed, read and changed where it is. Every cell the VM's
        /// loop reaches is one: a captured local's, and a global's it found (`GlobalSite`).
        @exclusivity(unchecked) var stored: Value
        private let computed: (read: () -> Value, type: TypeExpression)?

        var value: Value {
            get { computed?.read() ?? stored }
            set { stored = newValue }
        }

        init(_ value: Value) {
            stored = value
            computed = nil
        }

        /// The type of a value worked out on each read, not stored.
        var computedType: TypeExpression? { computed?.type }

        init(compute: @escaping () -> Value, type: TypeExpression) {
            stored = .nothing
            computed = (compute, type)
        }
    }
}

// safe: touched only holding the interpreter lock, as the scopes are
/// Counts the changes to the names of the globals and the builtins, and to what extensions add to
/// types: what a site found there (a function, a variable's cell, a type's method or field) holds
/// while it has not moved, whichever function the site's code runs for (`Docs/binding.md`).
@exclusivity(unchecked) nonisolated(unsafe) var globalsVersion = 0

// safe: as `globalsVersion`
/// Counts the changes to the names of local scopes: what a site found in one, for one function,
/// holds while it has not moved (`FoundIn.local`).
@exclusivity(unchecked) nonisolated(unsafe) var localsVersion = 0

/// A reference type so closures share variables with the scope they
/// captured, as in Swift.
final class Scope {
    var bindings: BindingTable {
        didSet {
            switch kind {
            case .local: localsVersion &+= 1
            case .global: globalsVersion &+= 1
            }
        }
    }
    /// For a closure's scope: where it was made, held weakly so it can't
    /// keep them alive, for names bound there after it was made (a local
    /// function declared further down).
    var fallbacks: [WeakScope] = []
    let kind: Kind

    /// Whose names a scope holds.
    enum Kind {
        /// A block's, a function's or a closure's.
        case local
        /// The builtins, or a layer of the program's globals over the layer under it, whose names
        /// it shadows. A run that declares a name already visible starts a new layer, so that what
        /// was made before keeps the declarations it named (`Docs/binding.md`).
        case global(under: Scope?)
    }

    init(_ bindings: [String: Binding] = [:], kind: Kind = .local) {
        self.bindings = BindingTable(bindings)
        self.kind = kind
    }

    init(table: BindingTable) {
        bindings = table
        kind = .local
    }

    /// The layer of the globals this one shadows, for a layer over another.
    var enclosing: Scope? {
        if case .global(let under) = kind { under } else { nil }
    }

    /// Declares a function by its name: another of that name is overloaded,
    /// unless the signature is the same, which replaces it.
    func declare(_ function: Function, named name: String) {
        var candidates = [function]
        // One of a layer under this one is overloaded too, as a later run's adds to an earlier's.
        if let existing = bindings[name] ?? enclosing?.binding(named: name), existing.isFunction,
            case .function(let callable) = existing.value.storage,
            let set = callable as? OverloadSet
        {
            // The same signature is replaced where it stood, so each overload keeps its place (the
            // checker numbers them).
            if let position = set.candidates.firstIndex(where: { $0.hasSameSignature(as: function) }
            ) {
                candidates = set.candidates
                candidates[position] = function
                candidates = candidates.enumerated()
                    .filter { $0.offset == position || !$0.element.hasSameSignature(as: function) }
                    .map(\.element)
            } else {
                candidates = set.candidates + candidates
            }
        }
        bindings[name] = Binding(
            value: .function(OverloadSet(name: name, candidates: candidates)),
            mutable: false,
            isFunction: true
        )
    }

    /// What `name` is bound to here, or where this scope was made.
    func binding(named name: String) -> Binding? {
        if let found = bindings[name] { return found }
        for fallback in fallbacks.reversed() {
            if let found = fallback.scope?.bindings[name] { return found }
        }
        return enclosing?.binding(named: name)
    }

    /// Every name this scope and the layers under it bind, each as the newest one binds it.
    var layeredBindings: [String: Binding] {
        var all = enclosing?.layeredBindings ?? [:]
        for (name, binding) in bindings { all[name] = binding }
        return all
    }

    /// Unbinds `name` here and in every layer under this one, so that no layer under it shows
    /// through.
    func unbind(_ name: String) {
        bindings[name] = nil
        enclosing?.unbind(name)
    }
}

struct WeakScope {
    weak var scope: Scope?
}

/// What a scope binds: names to bindings. A scope is nearly always a few names (a call's arguments
/// and locals), for which hashing every name on every read costs more than comparing a handful of
/// short strings, so those are kept in an array and searched; a scope that grows past `limit` (the
/// global one) gets a dictionary of positions as well.
struct BindingTable: Sequence, ExpressibleByDictionaryLiteral {
    private struct Entry {
        let name: String
        var binding: Binding
    }

    private static let limit = 12
    private var entries: [Entry] = []
    private var positions: [String: Int]?

    init() {}

    init(dictionaryLiteral elements: (String, Binding)...) {
        for (name, binding) in elements { self[name] = binding }
    }

    init(_ dictionary: [String: Binding]) {
        entries.reserveCapacity(dictionary.count)
        for (name, binding) in dictionary { self[name] = binding }
    }

    /// An empty table with room for `capacity` names.
    init(capacity: Int) {
        entries.reserveCapacity(capacity)
    }

    private func position(of name: String) -> Int? {
        if let positions { return positions[name] }
        for index in entries.indices where entries[index].name == name { return index }
        return nil
    }

    subscript(name: String) -> Binding? {
        get { position(of: name).map { entries[$0].binding } }
        set {
            if let index = position(of: name) {
                if let newValue { entries[index].binding = newValue } else { remove(at: index) }
            } else if let newValue {
                entries.append(Entry(name: name, binding: newValue))
                if positions != nil {
                    positions![name] = entries.count - 1
                } else if entries.count > BindingTable.limit {
                    positions = Dictionary(
                        uniqueKeysWithValues: entries.enumerated().map { ($1.name, $0) }
                    )
                }
            }
        }
    }

    private mutating func remove(at index: Int) {
        entries.remove(at: index)
        if positions != nil {
            positions = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.name, $0) })
        }
    }

    @discardableResult
    mutating func removeValue(forKey name: String) -> Binding? {
        guard let index = position(of: name) else { return nil }
        let removed = entries[index].binding
        remove(at: index)
        return removed
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var keys: [String] { entries.map(\.name) }
    var values: [Binding] { entries.map(\.binding) }

    func makeIterator() -> some IteratorProtocol<(key: String, value: Binding)> {
        entries.lazy.map { (key: $0.name, value: $0.binding) }.makeIterator()
    }

    /// The names of both, the later table's binding for a name in both.
    func merging(
        _ other: BindingTable,
        uniquingKeysWith combine: (Binding, Binding) -> Binding
    ) -> [String: Binding] {
        var merged = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.binding) })
        for entry in other.entries {
            merged[entry.name] =
                merged[entry.name].map { combine($0, entry.binding) } ?? entry.binding
        }
        return merged
    }
}
