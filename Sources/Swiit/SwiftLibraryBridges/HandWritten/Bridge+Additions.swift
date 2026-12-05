import Foundation

// Members of Swift's types that the generator can't bridge, written by hand.

extension Bridge {
    /// The interpreter running the script code that called a body.
    static func running() throws -> Interpreter {
        guard let interpreter = Interpreter.running else {
            throw RuntimeError("this runs only inside a script")
        }
        return interpreter
    }

    private static func text(_ receiver: Value) throws -> String {
        guard case .string(let text) = receiver.storage else {
            throw RuntimeError("expected a String")
        }
        return text
    }

    /// `String(describing:)` and `String(reflecting:)`: a value as Swift shows it as text, by the
    /// interpreter that shows the script's values.
    private static func textual(
        _ label: String,
        _ name: String,
        _ summary: String,
        debug: Bool
    ) -> ImplementedSymbol {
        let subject = Symbol.GenericParameter(name: "Subject")
        let parameter = Symbol.Parameter(label: label, name: name, type: .parameter("Subject"))
        return .initializer(
            summary: summary,
            signature: Symbol.Signature(
                parameters: [parameter],
                returns: .string,
                throwing: .no,
                isAsync: false,
                generics: [subject]
            )
        ) { arguments in
            .string(try running().describing(arguments[0], debug: debug))
        }
    }

    /// What the table adds to the type named, lowered as the generated members are.
    static func additions(to typeName: String) -> [BridgedMember] {
        BridgedMember.bridged(additionTable[typeName] ?? [], in: typeName)
    }

    static let discardable = [Symbol.Attribute(name: "discardableResult")]

    /// Members of Swift's types that the generator can't bridge, by the type that has them.
    private static let additionTable: [String: [ImplementedSymbol]] = [
        "Unicode.Scalar": [
            .property(
                "value",
                summary: "The scalar's number, as Unicode gives it.",
                type: .int
            ) { receiver in
                .int(Int(try SwiftValue.unbox(Unicode.Scalar.self, receiver).value))
            }
        ],
        "String": [
            // What `print` and interpolation show: a struct's `description`, and an optional's
            // `Optional(3)`, which the value says when it is held as `Any` is.
            textual(
                "describing",
                "instance",
                "Creates a string representing the given value.",
                debug: false
            ),
            textual(
                "reflecting",
                "subject",
                "Creates a string with a detailed representation of the given value, suitable for debugging.",
                debug: true
            ),
            .method(
                "replacingOccurrences",
                summary: "The text with every `target` replaced by `replacement`.",
                parameters: [
                    Symbol.Parameter(label: "of", name: "target", type: .string),
                    Symbol.Parameter(label: "with", name: "replacement", type: .string),
                ],
                returns: .string
            ) { receiver, arguments in
                let text = try text(receiver)
                guard case .string(let target) = arguments[0].storage,
                    case .string(let replacement) = arguments[1].storage, !target.isEmpty
                else { return .string(text) }
                return .string(
                    text.split(separator: target, omittingEmptySubsequences: false)
                        .joined(separator: replacement)
                )
            },
            .method(
                "components",
                summary: "The parts of the text between the `separator`s.",
                parameters: [
                    Symbol.Parameter(label: "separatedBy", name: "separator", type: .string)
                ],
                returns: .list(.string)
            ) { receiver, arguments in
                let text = try text(receiver)
                guard case .string(let separator) = arguments[0].storage, !separator.isEmpty
                else {
                    return .list([.string(text)])
                }
                return .list(
                    text.split(separator: separator, omittingEmptySubsequences: false)
                        .map { .string(String($0)) }
                )
            },
            .initializer(
                summary: "The text of a value that has one: String(5), String(2.5).",
                attributes: discardable,
                signature: Symbol.Signature(
                    parameters: [Symbol.Parameter(name: "value", type: .parameter("T"))],
                    returns: .string,
                    generics: [
                        Symbol.GenericParameter(
                            name: "T",
                            constraints: [.conforms(to: "LosslessStringConvertible")]
                        )
                    ]
                )
            ) { arguments in
                .string(try running().describing(arguments[0]))
            },
            // Swift's, for what is both of the others' (a String, a Substring): this one is
            // the more specific.
            .initializer(
                summary: "The characters of text: String(\"ab\"), String(line.dropFirst()).",
                signature: Symbol.Signature(
                    parameters: [Symbol.Parameter(name: "other", type: .parameter("S"))],
                    returns: .string,
                    generics: [
                        Symbol.GenericParameter(
                            name: "S",
                            constraints: [
                                .conforms(to: "Sequence"),
                                .conforms(to: "LosslessStringConvertible"),
                            ]
                        ),
                        Symbol.GenericParameter(
                            name: "S.Element",
                            constraints: [.equals(.named(.init(nativeType: "Character")))]
                        ),
                    ]
                )
            ) { arguments in
                .string(try running().describing(arguments[0]))
            },
        ],
        "Int": [
            .initializer(
                summary:
                    "The same integer: Int(x) of an Int, which also stands for the fixed-width integers.",
                attributes: discardable,
                signature: Symbol.Signature(
                    parameters: [Symbol.Parameter(name: "value", type: .int)],
                    returns: .int
                )
            ) { arguments in arguments[0] }
        ],
        "Dictionary": [
            .initializer(
                summary: "The values in lists, by the key each gives.",
                attributes: discardable,
                signature: Symbol.Signature(
                    parameters: [
                        Symbol.Parameter(
                            label: "grouping",
                            name: "values",
                            type: .named(.sequence, [.parameter("E")])
                        ),
                        Symbol.Parameter(
                            label: "by",
                            name: "keyForValue",
                            type: .function(parameters: [.parameter("E")], returns: .parameter("K"))
                        ),
                    ],
                    returns: .dictionary(.parameter("K"), .list(.parameter("E"))),
                    generics: [
                        Symbol.GenericParameter(name: "E"),
                        Symbol.GenericParameter(name: "K", constraints: [.hashable]),
                    ]
                )
            ) { arguments in
                guard let items = Interpreter.items(of: arguments[0]) else {
                    throw RuntimeError("grouping needs a sequence")
                }
                let interpreter = try running()
                var order: [Value] = []
                var groups: [Value: [Value]] = [:]
                for item in items {
                    let key = try interpreter.callValue(arguments[1], with: [item])
                    if groups[key] == nil { order.append(key) }
                    groups[key, default: []].append(item)
                }
                return .dictionary(groups.mapValues { Value.list($0) })
            }
        ],
    ]
}
