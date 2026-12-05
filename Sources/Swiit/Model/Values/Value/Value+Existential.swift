import Foundation

extension Value {
    /// A value held as `Any`, or as another existential type, with the type it was converted from,
    /// which the value alone doesn't say: `Optional(3)` holds `3`, and `Optional<Int>.none` holds
    /// nothing. What reads an `Any` (showing it, a cast, `type(of:)`) goes by the type.
    final class Existential: LanguageObject {
        let value: Value
        let type: TypeExpression

        init(_ value: Value, _ type: TypeExpression) {
            self.value = value
            self.type = type
        }

        /// The existential `value` is, if it is one.
        static func of(_ value: Value) -> Existential? {
            if case .object(let held as Existential) = value.storage { held } else { nil }
        }

        var typeName: String { type.printedName }
        var memberNames: [String] { [] }
        func member(_ name: String) -> Value? { nil }

        var objectIdentity: AnyHashable { value }

        func equals(_ other: any LanguageObject) -> Bool? {
            guard let other = other as? Existential else { return false }
            return other.type == type && other.value == value
        }

        /// As Swift shows an optional: `Optional(3)` or `nil`.
        var description: String {
            guard type.optionalWrapped != nil else { return value.description }
            return value == .nothing ? "nil" : "Optional(\(value.debugDescription))"
        }
    }
}
