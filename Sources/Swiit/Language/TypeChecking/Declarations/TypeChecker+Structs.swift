import Foundation

// Checking struct declarations: their properties, initializers, methods and conformances.

extension TypeChecker {
    func structInfo(_ decl: StructDecl) throws -> TypeProfile {
        var methods: [String: [Signature]] = [:]
        for method in decl.methods {
            var signature = Signature(
                name: method.name,
                parameters: method.parameters,
                returns: method.returnType ?? .void,
                isMutating: method.isMutating,
                isThrowing: method.isThrowing
            )
            signature.thrownType = method.thrownType
            signature.attributes = method.attributes
            signature.documentation = method.documentation
            signature.index = methods[method.name]?.count ?? 0
            methods[method.name, default: []].append(signature)
        }
        var properties = decl.properties
        try typeStoredProperties(&properties)
        let stored = properties.filter { $0.getter == nil }
        let memberwise = Signature(
            name: decl.name,
            parameters: stored.filter { $0.mutable || $0.defaultValue == nil }
                .compactMap { property in
                    property.type.map {
                        Parameter(
                            label: property.name,
                            name: property.name,
                            type: $0,
                            defaultValue: property.defaultValue
                        )
                    }
                },
            returns: .declared(decl.name, generic: decl.typeParameters)
        )
        let made = TypeExpression.declared(decl.name, generic: decl.typeParameters)
        let initializers = decl.initializers.enumerated()
            .map { index, initializer in
                Signature(
                    name: "\(decl.name).init",
                    parameters: initializer.parameters,
                    returns: initializer.isFailable
                        ? .optional(made) : made,
                    isMutating: true,
                    isThrowing: initializer.isThrowing,
                    index: index
                )
            }
        // An untyped static takes its value's type once the struct is known
        // (`checkStruct`), since the value may use the struct itself.
        var staticMethods: [String: [Signature]] = [:]
        for method in decl.staticMethods {
            var signature = Signature(
                name: method.name,
                parameters: method.parameters,
                returns: method.returnType ?? .void,
                isThrowing: method.isThrowing
            )
            signature.index = staticMethods[method.name]?.count ?? 0
            staticMethods[method.name, default: []].append(signature)
        }
        var profile = TypeProfile(name: decl.name, kind: .structure)
        profile.conformances = decl.conformances
        profile.typeParameters = decl.typeParameters
        profile.isDynamicMemberLookup = decl.isDynamicMemberLookup
        profile.memberwise = memberwise
        for property in decl.properties where property.getter != nil {
            profile.declared.properties[property.name] = MemberProperty(
                type: declaredType(property.type, of: property.name),
                isSettable: property.setter != nil,
                stored: nil
            )
        }
        for property in stored {
            guard let type = property.type else { continue }
            profile.declared.properties[property.name] = MemberProperty(
                type: type,
                isSettable: property.mutable,
                stored: property
            )
        }
        profile.declared.methods = methods
        profile.declared.initializers = initializers
        for property in decl.staticProperties {
            profile.declared.staticProperties[property.name] = MemberProperty(
                staticDeclaration: property
            )
        }
        profile.declared.staticMethods = staticMethods
        for (index, declared) in decl.subscripts.enumerated() {
            profile.subscripts.append(
                Signature(
                    name: "subscript",
                    parameters: declared.parameters,
                    returns: declared.returnType,
                    index: index
                )
            )
            profile.subscriptSettable.append(declared.setter != nil)
        }
        return profile
    }

    func checkStruct(_ decl: inout StructDecl, isClass: Bool = false) throws {
        let selfType = TypeExpression.declared(decl.name, generic: decl.typeParameters)
        // Its bodies are generic over its type parameters, as a generic function's is.
        genericContexts.append(decl.generics)
        defer { genericContexts.removeLast() }

        // Statics first: one without a written type has its value's, which the rest can use.
        try checkStaticProperties(of: &decl)
        try checkConformances(of: decl, isClass: isClass)
        try checkProperties(of: &decl, self: selfType)
        for index in decl.methods.indices {
            try checkFunction(
                &decl.methods[index],
                self: selfType,
                mutating: isClass || decl.methods[index].isMutating
            )
        }
        try checkSubscripts(of: &decl, self: selfType)
        for index in decl.staticMethods.indices {
            try checkFunction(&decl.staticMethods[index])
        }
        for index in decl.initializers.indices {
            var function = decl.initializers[index]
            function.name = "\(decl.name).init"
            try checkFunction(&function, self: selfType, initializing: true)
            function.name = "init"
            decl.initializers[index] = function
        }
    }

    /// Checks what a type says it conforms to against what it declares.
    private func checkConformances(of decl: StructDecl, isClass: Bool) throws {
        // Equatable, Hashable and Encodable come from the fields, which must
        // have them too; Comparable would need a `<` of its own.
        for proto in decl.conformances {
            // A protocol asks what it says, unless Swiit has rules of its own for it.
            if protocolInfo(named: proto) != nil, !hasOwnConformanceRules(proto) {
                try checkConformance(of: decl.name, to: proto)
                continue
            }
            // What a class conforms to by saying so isn't made from its fields.
            if isClass { continue }
            if proto == "Comparable", !decl.staticMethods.contains(where: { $0.name == "<" }) {
                throw TypeError(
                    "\(decl.name) can't be Comparable without a '<' of its own: static func < (a: \(decl.name), b: \(decl.name)) -> Bool"
                )
            }
            // Iterating needs a `makeIterator` of its own, which nothing declared in Swiit has yet.
            if proto == "Sequence" { throw TypeError("\(decl.name) can't be a Sequence yet") }
            guard !TypeChecker.askNothingOfMembers.contains(proto) else { continue }
            for property in decl.properties where property.getter == nil {
                if let type = property.type, !conforms(type, to: proto) {
                    throw TypeError(
                        "\(decl.name) can't be \(proto): its '\(property.name)' is \(type), which isn't"
                    )
                }
            }
        }
    }

    /// Checks the observers, accessors and defaults of a type's properties.
    private func checkProperties(of decl: inout StructDecl, self selfType: TypeExpression) throws {
        for index in decl.properties.indices {
            let property = decl.properties[index]
            // A stored property has the type it was given or its default gave it.
            var type = property.type
            if type == nil, property.getter == nil,
                case .property(let known)? = describe(selfType)?.instanceMember(property.name)
            {
                // Written into the declaration, so the type made from it has it too.
                type = known.type
                decl.properties[index].type = known.type
            }
            // Observers see the property's value.
            if property.getter == nil {
                for (observer, name) in [
                    (property.willSet, property.willSetName),
                    (property.didSet, property.didSetName),
                ] {
                    guard let body = observer else { continue }
                    var function = FunctionDecl(
                        name: property.name,
                        parameters: [
                            Parameter(name: name, type: declaredType(type, of: property.name))
                        ],
                        returnType: nil,
                        body: body
                    )
                    try checkFunction(&function, self: selfType, mutating: true)
                    if body == property.willSet && name == property.willSetName {
                        decl.properties[index].willSet = function.body
                    } else {
                        decl.properties[index].didSet = function.body
                    }
                }
            }
            if let getter = property.getter {
                var function = FunctionDecl(
                    name: property.name,
                    parameters: [],
                    returnType: property.type,
                    body: getter
                )
                try checkFunction(&function, self: selfType)
                decl.properties[index].getter = function.body
                if let setter = property.setter {
                    var function = FunctionDecl(
                        name: property.name,
                        parameters: [
                            Parameter(
                                name: property.setterName,
                                type: declaredType(property.type, of: property.name)
                            )
                        ],
                        returnType: nil,
                        body: setter
                    )
                    try checkFunction(&function, self: selfType, mutating: true)
                    decl.properties[index].setter = function.body
                }
            } else if var value = property.defaultValue {
                // A lazy one is worked out with `self`.
                if property.isLazy { scopes.append(["self": .variable(selfType, mutable: true)]) }
                if let type {
                    try expect(&value, type, "\(decl.name).\(property.name)'s default")
                } else {
                    decl.properties[index].type = try typeOf(&value)
                }
                if property.isLazy { scopes.removeLast() }
                decl.properties[index].defaultValue = value
                if type == nil { declareProperty(decl.properties[index], of: decl.name) }
            }
        }
    }

    /// Gives each stored property without a written type its default's type. A lazy one may use
    /// `self`, which isn't there yet: its type is found when the type's body is checked, and it is a
    /// member from then.
    func typeStoredProperties(_ properties: inout [PropertyDecl]) throws {
        for index in properties.indices where properties[index].getter == nil {
            guard properties[index].type == nil, var value = properties[index].defaultValue else {
                continue
            }
            properties[index].type =
                properties[index].isLazy ? try? typeOf(&value) : try typeOf(&value)
        }
    }

    /// Makes a property the type's member once its type is known: a lazy one's default, which uses
    /// `self`, says it only when checked.
    private func declareProperty(_ property: PropertyDecl, of typeName: String) {
        guard let type = property.type,
            case .structType(var info)? = scopes[scopes.count - 1][typeName]
        else { return }
        info.declared.properties[property.name] = MemberProperty(
            type: type,
            isSettable: property.mutable,
            stored: property
        )
        scopes[scopes.count - 1][typeName] = .structType(info)
    }

    private func checkSubscripts(of decl: inout StructDecl, self selfType: TypeExpression) throws {
        for index in decl.subscripts.indices {
            let declared = decl.subscripts[index]
            var getter = FunctionDecl(
                name: "subscript",
                parameters: declared.parameters,
                returnType: declared.returnType,
                body: declared.getter
            )
            try checkFunction(&getter, self: selfType)
            decl.subscripts[index].getter = getter.body
            if let body = declared.setter {
                var setter = FunctionDecl(
                    name: "subscript",
                    parameters: declared.parameters + [
                        Parameter(name: declared.setterName, type: declared.returnType)
                    ],
                    returnType: nil,
                    body: body
                )
                try checkFunction(&setter, self: selfType, mutating: true)
                decl.subscripts[index].setter = setter.body
            }
        }
    }

    private func checkStaticProperties(of decl: inout StructDecl) throws {
        for index in decl.staticProperties.indices {
            let property = decl.staticProperties[index]
            if let getter = property.getter {
                var function = FunctionDecl(
                    name: property.name,
                    parameters: [],
                    returnType: property.type,
                    body: getter
                )
                try checkFunction(&function)
                decl.staticProperties[index].getter = function.body
            } else if var value = property.defaultValue {
                if let type = property.type {
                    try expect(&value, type, "\(decl.name).\(property.name)'s value")
                } else {
                    // Its type is its value's, which the struct's other
                    // checks can now use.
                    decl.staticProperties[index].type = try typeOf(&value)
                    if case .structType(var info)? = scopes[scopes.count - 1][decl.name] {
                        info.declared.staticProperties[property.name] = MemberProperty(
                            staticDeclaration: decl.staticProperties[index]
                        )
                        scopes[scopes.count - 1][decl.name] = .structType(info)
                    }
                }
                decl.staticProperties[index].defaultValue = value
            }
        }
    }

    /// Protocols a type conforms to by saying so, whatever its members are:
    /// it describes itself, or can be thrown.
    static let askNothingOfMembers: Set<String> = Set([
        "CustomStringConvertible", "Error", "CaseIterable", "Sendable", "Decodable", "Codable",
        "AnyObject",
    ])
    .union(looseProtocols)

    /// Swift's protocols that Swiit takes on trust: a type that says it has one is believed, and a
    /// generic asking for one is given any type.
    static let looseProtocols: Set<String> = [
        "Collection", "BidirectionalCollection", "RandomAccessCollection", "MutableCollection",
        "RangeReplaceableCollection",
        "Numeric", "SignedNumeric", "BinaryInteger", "FixedWidthInteger", "SignedInteger",
        "UnsignedInteger",
        "FloatingPoint",
        "BinaryFloatingPoint", "IteratorProtocol", "LosslessStringConvertible", "Identifiable",
        "ExpressibleByArrayLiteral", "ExpressibleByStringLiteral", "ExpressibleByIntegerLiteral",
    ]
}
