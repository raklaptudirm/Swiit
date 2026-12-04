import Foundation
import SwiftSyntax

// The types of lists, dictionaries and tuples, and the element type they share.

extension TypeChecker {
    /// Lists, records and tuples.
    func typeOfCollection(
        _ expr: inout Expr,
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        switch expr {
        case .list(var items):
            // `let s: Set<Int> = [1, 2]`: a Swift collection written as a literal is made from its
            // items.
            if var wanted = expected {
                if let wrapped = wanted.optionalWrapped { wanted = wrapped }
                let typeName = wanted.plainName ?? wanted.genericParts?.name
                if let typeName, typeName != "Array",
                    interpreter.bridged[typeName]?.conformance(named: "ExpressibleByArrayLiteral")
                        != nil
                        || typeName == "Set"
                {
                    expr = .call(.variable(typeName), [Argument(value: .list(items))])
                    let made = try typeOf(&expr, expecting: nil)
                    if wanted.plainName != nil { return made }
                    return wanted
                }
            }
            let type = try listType(&items, expected: expected)
            expr = .list(items)
            return type
        case .record(var entries):
            let type = try dictionaryType(&entries, expected: expected)
            expr = .record(entries)
            return type
        case .tuple(var elements):
            if elements.isEmpty { return .void }
            var wanted: [TypeExpression.Tuple.Element]?
            if case .tuple(let tuple)? = expected, tuple.elements.count == elements.count {
                let elementTypes = tuple.elements
                wanted = elementTypes
                // `(hi: 2, lo: 1)` where `(lo:, hi:)` is wanted: Swift reorders by the labels.
                let written = elements.map(\.label), labels = elementTypes.map(\.label)
                if !written.contains(nil), !labels.contains(nil), written != labels,
                    Set(written.compactMap { $0 }) == Set(labels.compactMap { $0 })
                {
                    elements = labels.compactMap { label in elements.first { $0.label == label } }
                }
                // `(1, 3)` where `(min:, max:)` is wanted is `(min: 1, max: 3)`.
                for index in elements.indices where elements[index].label == nil {
                    elements[index].label = labels[index]
                }
            }
            var types: [TypeExpression.Tuple.Element] = []
            for index in elements.indices {
                types.append(
                    .init(
                        label: elements[index].label,
                        type: try typeOf(
                            &elements[index].value,
                            expecting: wanted?[index].type
                                ?? (expected == .any || expected?.isHole == true ? expected : nil)
                        )
                    )
                )
            }
            expr = .tuple(elements)
            return .tuple(.init(types))
        default:
            preconditionFailure("typeOfExpression sent this to the wrong group")
        }
    }

    func listType(_ items: inout [Expr], expected: TypeExpression?) throws -> TypeExpression {
        // A generic parameter not yet bound (`[Element]` before the call says) asks nothing of the
        // elements: they say what it is. A list is a sequence too (`some Sequence<Any>`).
        if let element = expected?.arrayElement ?? expected?.sequenceElement,
            !element.isHole || items.isEmpty
        {
            var types: [TypeExpression] = []
            for index in items.indices {
                let written = items[index]
                let type = try typeOf(&items[index], expecting: element)
                guard fits(type, element) else {
                    var error = TypeError("a list element must be \(element), not \(type)")
                    error.spot = spot(of: written)
                    throw error
                }
                convert(&items[index], from: type, to: element)
                types.append(type)
            }
            // A part of the element not known yet (`(_, _)`) is what the items give.
            return .list(commonType(types).map { filling(element, from: $0) } ?? element)
        }
        // Any type, or a protocol's (`any Collection`), which holds a value of any type that
        // conforms.
        if expected == .any || expected?.plainName.flatMap(protocolInfo(named:)) != nil {
            // A list of its elements' type, as with nothing expected (`[3, 1.5]` is a [Double]);
            // of Any where they have none in common, each by its own type, a `.case` taking its
            // from the others, as in `[Level.high, .low]`.
            var typed = items
            if let natural = try? listType(&typed, expected: nil) {
                items = typed
                return natural
            }
            _ = try elementTypes(&items)
            return .list(.any)
        }
        if expected?.isHole == true, !items.isEmpty {
            // Wherever it goes takes anything: it is of its own type, as with nothing expected.
            return try listType(&items, expected: nil)
        }
        guard !items.isEmpty else {
            throw TypeError("an empty list needs a type: let xs: [Int] = []")
        }
        // `[1, 2.5]` is a [Double], as in Swift.
        let natural = try elementTypes(&items)
        let wantsDouble = natural.contains(.double)
        var types: [TypeExpression] = []
        for index in items.indices {
            types.append(
                wantsDouble ? try typeOf(&items[index], expecting: .double) : natural[index]
            )
        }
        guard let element = commonType(types) else {
            throw TypeError(
                "a list's elements must have one type, not \(Set(types.map(\.description)).sorted().joined(separator: " and ")); write its type, like [Any]"
            )
        }
        return .list(element)
    }

    /// The elements' own types; a `.case` or `nil` takes its type from the
    /// others, as in `[Level.high, .low]`.
    func elementTypes(_ items: inout [Expr]) throws -> [TypeExpression] {
        var types = [TypeExpression?](repeating: nil, count: items.count)
        for index in items.indices
        where hasNaturalType(items[index]) || !TypeChecker.isContextual(items[index]) {
            if case .literal(.nothing) = items[index] { continue }
            types[index] = try typeOf(&items[index])
        }
        // In order, each taking its type from those typed before it, so
        // `[c ? K.a : .b, .b]` works.
        for index in items.indices where types[index] == nil {
            let known = commonType(types.compactMap { $0 })
            types[index] = try typeOf(&items[index], expecting: known.map { .optional($0) } ?? nil)
        }
        return types.map { $0! }
    }

    func dictionaryType(
        _ entries: inout [RecordEntry],
        expected: TypeExpression?
    ) throws -> TypeExpression {
        if let (key, value) = expected?.dictionaryTypes,
            !key.isHole && !value.isHole || entries.isEmpty
        {
            for index in entries.indices {
                try expect(&entries[index].key, key, "a key")
                try expect(&entries[index].value, value, "a value")
            }
            return .dictionary(key, value)
        }
        guard !entries.isEmpty else {
            throw TypeError("an empty dictionary needs a type: let d: [String: Int] = [:]")
        }
        var keys: [TypeExpression] = []
        var values: [TypeExpression] = []
        for index in entries.indices {
            keys.append(try typeOf(&entries[index].key))
            values.append(try typeOf(&entries[index].value))
        }
        guard let key = commonType(keys) else {
            throw TypeError("a dictionary's keys must have one type")
        }
        guard let value = commonType(values) else {
            throw TypeError(
                "a dictionary's values must have one type, not \(Set(values.map(\.description)).sorted().joined(separator: " and ")); for a record, write a tuple, like (name: \"x\", size: 2.mb)"
            )
        }
        return .dictionary(key, value)
    }

    /// The one type all of `types` fit, if there is one.
    func commonType(_ types: [TypeExpression]) -> TypeExpression? {
        guard var common = types.first else { return nil }
        for type in types.dropFirst() {
            if fits(type, common) {
                common = filling(common, from: type)
                continue
            }
            if fits(common, type) {
                common = filling(type, from: common)
                continue
            }
            // A type not known yet (a type variable) stands for the others, which it may be.
            if common.isHole { continue }
            if type.isHole { common = type; continue }
            return nil
        }
        return common
    }

    /// `type` with each part not known yet taken from `known`, a type that fits it: `Int?` for `_?`
    /// and `Int`, as the branches `$0` and `nil` make it.
    func filling(_ type: TypeExpression, from known: TypeExpression) -> TypeExpression {
        guard type.mentionsHoles else { return type }
        if type.isHole { return known }
        if let wrapped = type.optionalWrapped {
            return .optional(filling(wrapped, from: known.optionalWrapped ?? known))
        }
        switch (type, known) {
        case (.named(let a), .named(let b))
        where a.reference == b.reference && a.arguments.count == b.arguments.count:
            return .named(
                .init(a.reference, arguments: zip(a.arguments, b.arguments).map(filling))
            )
        case (.tuple(let a), .tuple(let b)) where a.elements.count == b.elements.count:
            return .tuple(
                .init(
                    zip(a.elements, b.elements)
                        .map { .init(label: $0.label, type: filling($0.type, from: $1.type)) }
                )
            )
        case (.metatype(let a), .metatype(let b)):
            return .metatype(.init(filling(a.instance, from: b.instance)))
        case (.function(var a), .function(let b)) where a.parameters.count == b.parameters.count:
            for index in a.parameters.indices {
                a.parameters[index].type = filling(
                    a.parameters[index].type,
                    from: b.parameters[index].type
                )
            }
            a.returns = filling(a.returns, from: b.returns)
            return .function(a)
        default:
            return type
        }
    }
}
