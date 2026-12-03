import Foundation

// Expanding a host's expression macros (`ExpressionMacro`) where the checker reaches them.

extension TypeChecker {
    /// `#name(arguments)`: the expression the host expands it to, typed in its place. `expr` becomes
    /// that expression, with each placeholder replaced by its argument's code as it was checked.
    func typeOfMacro(
        _ expr: inout Expr,
        _ name: String,
        _ arguments: [Argument],
        expecting expected: TypeExpression?
    ) throws -> TypeExpression {
        guard let macro = interpreter.expressionMacros[name] else {
            throw TypeError("no macro named '#\(name)'")
        }

        var placeholders: [ExpressionMacro.Expansion.Argument] = []
        for argument in arguments {
            macroArgumentCount += 1
            let placeholder = "$macroArgument\(macroArgumentCount)"
            macroArguments[placeholder] = argument.value
            placeholders.append(
                ExpressionMacro.Expansion.Argument(
                    label: argument.label,
                    placeholder: placeholder,
                    form: Self.form(of: argument.value)
                )
            )
        }
        defer {
            for argument in placeholders { macroArguments[argument.placeholder] = nil }
        }

        let expansion = ExpressionMacro.Expansion(
            arguments: placeholders,
            expectedType: expected.map(interpreter.byReference),
            checker: self
        )
        let source: String
        do {
            source = try macro.expand(expansion)
        } catch let error as Diagnostic {
            throw TypeError(error.message)
        } catch {
            throw TypeError("#\(name): \(error)")
        }

        var expanded = try expression(parsing: source, expandedFrom: name)
        let type = try typeOf(&expanded, expecting: expected)
        expr = expanded
        return type
    }

    /// The type `source` would have here, leaving what the checker has seen as it was.
    func trialType(of source: String) throws -> TypeExpression {
        var expr = try expression(parsing: source, expandedFrom: nil)
        let saved = state
        defer { state = saved }
        return try typeOf(&expr)
    }

    /// What kind of code an argument is, as the host is told it.
    private static func form(of argument: Expr) -> ExpressionMacro.Expansion.Argument.Form {
        switch argument {
        case .literal(let value):
            if case .string(let text) = value.storage { return .text(text) }
            return .expression
        case .string(let parts):
            var text = ""
            for part in parts {
                guard case .literal(let literal) = part else { return .expression }
                text += literal
            }
            return .text(text)
        case .closure:
            return .closure
        default:
            return .expression
        }
    }

    /// One expression, read from source a host wrote.
    private func expression(parsing source: String, expandedFrom macro: String?) throws -> Expr {
        let what = macro.map { "#\($0) expands to" } ?? "a trial expression is"
        switch interpreter.parse(source) {
        case .failure(let error):
            throw TypeError("\(what) '\(source)', which is not Swift: \(error.description)")
        case .success(let program):
            guard program.statements.count == 1, case .expression(let expr) = program.statements[0]
            else {
                throw TypeError("\(what) '\(source)', which is not one expression")
            }
            return expr
        }
    }

    /// What checking an expression changes, so a trial can put it back.
    private struct State {
        var scopes: [[String: ScopeEntry]]
        var genericContexts: [[Symbol.GenericParameter]]
        var returns: [(context: ReturnContext, seen: [TypeExpression])]
        var errorContexts: [ErrorContext]
        var lastThrown: TypeExpression?
        var thrownSeen: [TypeExpression?]
        var tryDepth: Int
        var throwingSites: Int
        var awaitDepth: Int
        var asyncSites: Int
        var effectContexts: [EffectContext]
        var topLevelUnawaited: [String: Set<String>]
        var localExtensions: [String: ExtensionLayer]
    }

    private var state: State {
        get {
            State(
                scopes: scopes,
                genericContexts: genericContexts,
                returns: returns.map { ($0, $0.seen) },
                errorContexts: errorContexts,
                lastThrown: lastThrown,
                thrownSeen: thrownSeen,
                tryDepth: tryDepth,
                throwingSites: throwingSites,
                awaitDepth: awaitDepth,
                asyncSites: asyncSites,
                effectContexts: effectContexts,
                topLevelUnawaited: topLevelUnawaited,
                localExtensions: localExtensions
            )
        }
        set {
            scopes = newValue.scopes
            genericContexts = newValue.genericContexts
            returns = newValue.returns.map { saved in
                saved.context.seen = saved.seen
                return saved.context
            }
            errorContexts = newValue.errorContexts
            lastThrown = newValue.lastThrown
            thrownSeen = newValue.thrownSeen
            tryDepth = newValue.tryDepth
            throwingSites = newValue.throwingSites
            awaitDepth = newValue.awaitDepth
            asyncSites = newValue.asyncSites
            effectContexts = newValue.effectContexts
            topLevelUnawaited = newValue.topLevelUnawaited
            localExtensions = newValue.localExtensions
        }
    }
}
