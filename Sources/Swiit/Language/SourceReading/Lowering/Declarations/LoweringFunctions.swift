import SwiftSyntax

// Lowering functions and initializers: their parameters, generics and bodies.

extension Lowering {
    mutating func parameters(_ clause: FunctionParameterClauseSyntax) throws -> [Parameter] {
        let parameters = try lowerParameters(clause)
        try validate(parameters, in: clause)
        return parameters
    }

    /// As in Swift, what follows a variadic needs a label, so it's clear where the variadic ends.
    private func validate(_ parameters: [Parameter], in node: some SyntaxProtocol) throws {
        var seen: Set<String> = []
        for (index, parameter) in parameters.enumerated() {
            if parameter.name != "_" && !seen.insert(parameter.name).inserted {
                throw SyntaxError(
                    "duplicate parameter '\(parameter.name)' (line \(line(of: node)))"
                )
            }
            if parameter.variadic && index + 1 < parameters.count
                && parameters[index + 1].label == nil
            {
                throw SyntaxError(
                    "the parameter after a variadic needs a label (line \(line(of: node)))"
                )
            }
            if parameter.variadic && parameter.defaultValue != nil {
                throw SyntaxError(
                    "a variadic parameter can't have a default value (line \(line(of: node)))"
                )
            }
        }
    }

    private mutating func lowerParameters(
        _ clause: FunctionParameterClauseSyntax
    ) throws -> [Parameter] {
        try clause.parameters.map { parameter in
            var resultBuilder: String?
            // `inout Int`: a specifier before the type.
            let isInout =
                parameter.type.as(AttributedTypeSyntax.self)?.specifiers
                .contains { specifier in
                    if case .simpleTypeSpecifier(let simple) = specifier {
                        return simple.specifier.tokenKind == .keyword(.inout)
                    }
                    return false
                } ?? false
            let isAutoclosure =
                parameter.type.as(AttributedTypeSyntax.self)?.attributes
                .contains { attribute in
                    if case .attribute(let attribute) = attribute {
                        return attribute.attributeName.trimmedDescription == "autoclosure"
                    }
                    return false
                } ?? false
            for attribute in parameter.attributes {
                guard case .attribute(let attribute) = attribute else {
                    throw unsupported("this attribute", parameter)
                }
                switch attribute.attributeName.trimmedDescription {
                case let name where facts.resultBuilders.contains(name):
                    resultBuilder = name
                default:
                    throw SyntaxError(
                        "unknown attribute '@\(attribute.attributeName.trimmedDescription)' (line \(line(of: attribute)))"
                    )
                }
            }
            let first = parameter.firstName.text
            let name = parameter.secondName?.text ?? first
            var type = TypeExpression.any
            var variadic = false
            if let written = Optional(parameter.type) {
                type = try self.type(written)
                if parameter.ellipsis != nil { variadic = true }
            }
            let defaultValue = try parameter.defaultValue.map { try expression($0.value) }
            return Parameter(
                label: first == "_" ? nil : first,
                name: name,
                type: type,
                variadic: variadic,
                defaultValue: defaultValue,
                isInout: isInout,
                isAutoclosure: isAutoclosure
            )
            .withBuilder(resultBuilder)
        }
    }

    /// `<T, U: Comparable>` and `where T: Equatable`: each type parameter, and the protocols it has
    /// to conform to. An associated type a `where` names (`Seq.Element: Hashable`,
    /// `Seq.Element == T`) is a type parameter of its own (`Seq.Element`), with what it says of it.
    func genericParameters(
        _ clause: GenericParameterClauseSyntax?,
        where whereClause: GenericWhereClauseSyntax? = nil,
        starting: [Symbol.GenericParameter] = []
    ) -> [Symbol.GenericParameter] {
        var generics = starting
        for parameter in clause?.parameters ?? [] {
            generics.append(
                Symbol.GenericParameter(
                    name: parameter.name.text,
                    constraints: parameter.inheritedType.map(constraints(of:)) ?? []
                )
            )
        }
        let names = Set(generics.map(\.name))
        for requirement in whereClause?.requirements ?? [] {
            let left: TypeSyntax
            let added: [Symbol.Constraint]
            switch requirement.requirement {
            case .conformanceRequirement(let conformance):
                left = conformance.leftType
                added = constraints(of: conformance.rightType)
            case .sameTypeRequirement(let sameType):
                guard let leftType = sameType.leftType.as(TypeSyntax.self),
                    let rightType = sameType.rightType.as(TypeSyntax.self)
                else { continue }
                left = leftType
                added = [.equals(requiredType(rightType, among: names))]
            default: continue
            }
            let name =
                left.as(IdentifierTypeSyntax.self)?.name.text
                ?? Lowering.dependentName(left, among: names)
            guard let name, names.contains(name) || name.contains(".") else { continue }
            if let index = generics.firstIndex(where: { $0.name == name }) {
                generics[index].constraints += added
            } else {
                generics.append(Symbol.GenericParameter(name: name, constraints: added))
            }
        }
        return generics
    }

    /// The type a same-type requirement gives: one of the type parameters `names`, an associated type
    /// of one, or a type written as elsewhere.
    private func requiredType(_ node: TypeSyntax, among names: Set<String>) -> TypeExpression {
        if let name = node.as(IdentifierTypeSyntax.self)?.name.text, names.contains(name) {
            return .parameter(name)
        }
        if let name = Lowering.dependentName(node, among: names) { return .parameter(name) }
        return (try? type(node)) ?? .named(node.trimmedDescription)
    }

    /// What `Comparable` or `Comparable & Hashable` asks of a type: it conforms to each.
    private func constraints(of type: TypeSyntax) -> [Symbol.Constraint] {
        if let composition = type.as(CompositionTypeSyntax.self) {
            return composition.elements.flatMap { constraints(of: $0.type) }
        }
        return [.conforms(to: .named(type.trimmedDescription))]
    }

    mutating func function(
        _ node: FunctionDeclSyntax,
        isMember: Bool = false
    ) throws -> FunctionDecl {
        // The type parameters, which its signature and body name.
        let generics = genericParameters(
            node.genericParameterClause,
            where: node.genericWhereClause
        )
        let outerParameters = typeParameters
        typeParameters.formUnion(generics.map(\.name))
        defer { typeParameters = outerParameters }
        let effects = node.signature.effectSpecifiers
        var parameters = try parameters(node.signature.parameterClause)
        // An operator's operands have no labels: its parameters' names are only for its body.
        if let first = node.name.text.first, !(first.isLetter || first == "_") {
            for index in parameters.indices { parameters[index].label = nil }
        }
        let returnType = try node.signature.returnClause.map { try type($0.type) }
        let mutating = node.modifiers.contains { $0.name.tokenKind == .keyword(.mutating) }
        // A prefix or postfix operator is told from the infix one of the same spelling by its name.
        var name = node.name.plainName
        if node.modifiers.contains(where: { $0.name.tokenKind == .keyword(.prefix) }) {
            name = "prefix " + name
        } else if node.modifiers.contains(where: { $0.name.tokenKind == .keyword(.postfix) }) {
            name = "postfix " + name
        }
        let throwing = try throwing(effects?.throwsClause)
        let (isThrowing, isRethrowing, thrownType) = (
            throwing.isThrowing, throwing.isRethrowing, throwing.thrown
        )
        // In the prelude, a builtin's body is in Swift.
        guard let body = node.body else {
            guard prelude else { throw unsupported("a function without a body", node) }
            return FunctionDecl(
                name: name,
                parameters: parameters,
                returnType: returnType,
                body: Program(statements: []),
                documentation: documentation(of: node),
                isMutating: mutating,
                isThrowing: isThrowing,
                isAsync: effects?.asyncSpecifier != nil,
                isRethrowing: isRethrowing,
                generics: generics
            )
            .withAttributes(attributes(of: node.attributes))
            .withThrown(thrownType)
        }
        locals.append(Set(parameters.map(\.name)))
        let outer = (tryDepth, leaving)
        tryDepth = 0
        leaving = Leaving(function: leaving.function + 1)
        anonymous.append(false)
        functionNames.append(name + "(" + parameters.map { ($0.label ?? "_") + ":" }.joined() + ")")
        defer {
            locals.removeLast(); (tryDepth, leaving) = outer; anonymous.removeLast()
            functionNames.removeLast()
        }
        let program = try block(body.statements, scoped: false)
        return FunctionDecl(
            name: name,
            parameters: parameters,
            returnType: returnType,
            body: program,
            documentation: documentation(of: node),
            isMutating: mutating,
            isThrowing: isThrowing,
            isAsync: effects?.asyncSpecifier != nil,
            isRethrowing: isRethrowing,
            generics: generics,
            names: NamesUsed(names: names(in: body))
        )
        .withBuilder(
            node.attributes
                .compactMap { attribute -> String? in
                    guard case .attribute(let named) = attribute else { return nil }
                    let name = named.attributeName.trimmedDescription
                    return facts.resultBuilders.contains(name) ? name : nil
                }
                .first
        )
        .withAttributes(attributes(of: node.attributes))
        .withThrown(thrownType)
        .withModifiers(
            override: node.modifiers.contains { $0.name.tokenKind == .keyword(.override) },
            nonisolated: node.modifiers.contains { $0.name.tokenKind == .keyword(.nonisolated) }
        )
    }

    struct Throwing {
        let isThrowing: Bool
        let isRethrowing: Bool
        let thrown: TypeExpression?
    }

    /// What a `throws`, `throws(E)` or `rethrows` clause says: whether the function throws, whether it
    /// only rethrows what its closures throw, and the one type it throws.
    private mutating func throwing(
        _ clause: ThrowsClauseSyntax?
    ) throws -> Throwing {
        var thrown = try clause?.type.map { try type($0) }
        // `throws(Never)` throws nothing.
        if thrown == .named("Never") { thrown = nil }
        let isThrowing =
            clause?.throwsSpecifier.tokenKind == .keyword(.throws)
            && !(clause?.type != nil && thrown == nil)
        let isRethrowing = clause?.throwsSpecifier.tokenKind == .keyword(.rethrows)
        return Throwing(isThrowing: isThrowing, isRethrowing: isRethrowing, thrown: thrown)
    }

    mutating func initializer(_ node: InitializerDeclSyntax) throws -> FunctionDecl {
        guard node.optionalMark?.tokenKind != .exclamationMark else {
            throw unsupported("this initializer", node)
        }
        let generics = genericParameters(
            node.genericParameterClause,
            where: node.genericWhereClause
        )
        let outerParameters = typeParameters
        typeParameters.formUnion(generics.map(\.name))
        defer { typeParameters = outerParameters }
        let parameters = try parameters(node.signature.parameterClause)
        let throwing = try throwing(node.signature.effectSpecifiers?.throwsClause)
        guard let body = node.body else { throw unsupported("an initializer without a body", node) }
        locals.append(Set(parameters.map(\.name)))
        let outer = (tryDepth, leaving)
        tryDepth = 0
        leaving = Leaving(function: leaving.function + 1)
        anonymous.append(false)
        defer { locals.removeLast(); (tryDepth, leaving) = outer; anonymous.removeLast() }
        let program = try block(body.statements, scoped: false)
        var declaration = FunctionDecl(
            name: "init",
            parameters: parameters,
            body: program,
            documentation: documentation(of: node),
            isMutating: true,
            isThrowing: throwing.isThrowing,
            isRethrowing: throwing.isRethrowing,
            names: NamesUsed(names: names(in: body))
        )
        .withThrown(throwing.thrown)
        declaration.generics = generics
        declaration.isFailable = node.optionalMark != nil
        declaration.isConvenience = node.modifiers.contains {
            $0.name.tokenKind == .keyword(.convenience)
        }
        declaration.isOverride = node.modifiers.contains {
            $0.name.tokenKind == .keyword(.override)
        }
        declaration.isNonisolated = node.modifiers.contains {
            $0.name.tokenKind == .keyword(.nonisolated)
        }
        return declaration
    }
}
