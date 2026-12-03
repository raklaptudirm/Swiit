import Foundation

extension Interpreter {
    /// `value` as a `type`, converting as a call's argument is: nil if it is not one. A list's
    /// elements are converted too.
    public func converted(_ value: Value, to type: TypeExpression) -> Value? {
        inCurrentTask { byName(type).flatMap { conform(value, to: $0) } }
    }

    /// What a text literal is as a `type`, as Swift makes `let c: Character = "x"`: the text, for a
    /// `String`; else what the type's own literal initializer makes of it. Nil if the type takes no
    /// text literal, or not this one (`"ab"` for a `Character`).
    public func textLiteral(_ text: String, as type: TypeExpression) -> Value? {
        inCurrentTask {
            guard let named = byName(type) else { return nil }
            if (named.optionalWrapped ?? named) == .string { return .string(text) }
            return (try? TypeChecker(interpreter: self).textLiteral(text, as: named))?.1
        }
    }

    func value(forCase name: String, in enumType: TypeRef) -> Value? {
        inCurrentTask {
            guard let type = self.enumType(named: enumType.name),
                let definition = type.case(named: name),
                definition.labels.isEmpty
            else { return nil }
            return .enumValue(Value.EnumCase(type: type, name: name))
        }
    }

    /// A value as a script's interpolation shows it, honoring the `description` a script's own type
    /// declares; `debug` for the form `print` of a collection shows, with strings quoted.
    public func description(of value: Value, debug: Bool = false) throws(Diagnostic) -> String {
        do {
            return try inCurrentTask { try describing(value, debug: debug) }
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// The type a value has in a script.
    public func typeExpression(of value: Value) -> TypeExpression {
        inCurrentTask { byReference(TypeChecker(interpreter: self).type(of: value)) }
    }
}

extension TypeRef {
    /// A case without associated values of the enum the reference names, a script's or the host's:
    /// `id.enumCase(named: "directory", in: interpreter)`. Nil if the reference names no enum, or the enum
    /// has no such case.
    public func enumCase(named name: String, in interpreter: Interpreter) -> Value? {
        interpreter.value(forCase: name, in: self)
    }
}
