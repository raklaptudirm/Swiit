import Foundation
import Synchronization

/// The builtins' types and signatures are Language/Builtins/Prelude.swift, embedded in the target by
/// Package.swift.
extension Interpreter {
    static let prelude = String(decoding: PackageResources.Prelude_swift, as: UTF8.self)

    /// Reads the prelude, binding its types, functions and sequence
    /// methods in the outermost scope with their Swift bodies.
    @discardableResult
    func installPrelude() -> [ExtensionDecl] {
        // The Swift types the declarations may name.
        let bridgedTypeNames = Dictionary(
            uniqueKeysWithValues: Bridge.core.keys.map { ($0, NameKind.type) }
        )
        let program: Program
        do {
            program = try PreludeCache.program(for: Interpreter.prelude, bound: bridgedTypeNames)
        } catch {
            preconditionFailure("the prelude doesn't parse: \(error)")
        }
        do { return try declarePrelude(program, natives: [:]) } catch {
            preconditionFailure("the prelude: \(error)")
        }
    }

    /// Declares a prelude's statements with the Swift bodies found by name; the additions to types
    /// are returned, to be declared once the rest is.
    func declarePrelude(
        _ program: Program,
        natives: [String: (body: PreludeBody, input: Parameter?)],
        capturing globals: Int = 1
    ) throws -> [ExtensionDecl] {
        var extensions: [ExtensionDecl] = []
        // Functions written with a body, declared once checked together (they may call each other).
        var written: [FunctionDecl] = []
        for statement in program.statements {
            switch statement {
            case .structDecl, .enumDecl, .classDecl, .protocolDecl:
                try declarePreludeType(statement, natives: natives.mapValues(\.body))
            case .typeExtension(let decl):
                // A host's addition to a type, with its body in Swiit
                // (`extension Int { var mb: FileSize { … } }`): declared once the Swift types are
                // bound by name, so that its body can be checked as a program's is.
                extensions.append(decl)
            case .function(let decl):
                // Written with a body, it is Swiit's; without, Swift's by name.
                let function: Function
                if let native = natives[decl.name] {
                    function = builtinFunction(
                        decl,
                        .byName(decl.parameters, native.body),
                        input: nil,
                        capturing: globals
                    )
                } else if !decl.body.statements.isEmpty {
                    written.append(decl)
                    continue
                } else {
                    throw RuntimeError("no body for \(decl.name)")
                }
                scopes[0].declare(function, named: decl.name)
            case .extensionDecl(_, let methods):
                for method in methods {
                    let function: Function
                    if let native = natives["Sequence." + method.name] {
                        function = builtinFunction(
                            method,
                            .byName(
                                (native.input.map { [$0] } ?? []) + method.parameters,
                                native.body
                            ),
                            input: native.input,
                            capturing: globals
                        )
                    } else if !method.body.statements.isEmpty {
                        // The sequence, as a list, is `self`; the body is checked as a function's
                        // is, so that what it calls is resolved.
                        let receiver = Parameter(
                            label: nil,
                            name: "self",
                            type: .list(.parameter("Element"))
                        )
                        var written = method
                        written.parameters = [receiver] + method.parameters
                        if !written.generics.contains(where: { $0.name == "Element" }) {
                            written.generics.append(Symbol.GenericParameter(name: "Element"))
                        }
                        let checked = try checkedSequenceMethod(written)
                        guard case .function(let resolved)? = checked.statements.first else {
                            throw RuntimeError("Sequence.\(method.name)")
                        }
                        var shaped = resolved
                        shaped.parameters.removeFirst()
                        function = builtinFunction(
                            shaped,
                            .swiit(resolved.body),
                            input: receiver,
                            capturing: globals
                        )
                    } else {
                        throw RuntimeError("no body for Sequence.\(method.name)")
                    }
                    let existing = sequenceMethods[method.name]?.candidates ?? []
                    sequenceMethods[method.name] = OverloadSet(
                        name: method.name,
                        candidates: existing + [function]
                    )
                }
            default:
                throw RuntimeError("a prelude only declares")
            }
        }
        for resolved in try checkedFunctions(written) {
            scopes[0]
                .declare(
                    builtinFunction(
                        resolved,
                        .swiit(resolved.body),
                        input: nil,
                        capturing: globals
                    ),
                    named: resolved.name
                )
        }
        return extensions
    }

    /// Declares a prelude's type as a program's is, then moves it out to the builtins. Its stored
    /// properties have their defaults' types first, as a checked type's do.
    private func declarePreludeType(
        _ statement: Statement,
        natives: [String: PreludeBody]
    ) throws {
        let name: String
        switch statement {
        case .structDecl(var decl):
            try TypeChecker(interpreter: self).typeStoredProperties(&decl.properties)
            try declare(decl, natives: natives)
            name = decl.name
        case .enumDecl(let decl):
            try declare(decl)
            name = decl.name
        case .classDecl(var decl):
            try TypeChecker(interpreter: self).typeStoredProperties(&decl.members.properties)
            try declare(decl)
            name = decl.name
        case .protocolDecl(let decl):
            try declare(decl)
            name = decl.name
        default:
            preconditionFailure("not a type's declaration")
        }
        scopes[0].bindings[name] = scopes[scopes.count - 1].bindings.removeValue(forKey: name)
    }

    /// Declares what a host adds to the language: types, protocols, functions and what every sequence has,
    /// written as Swift declarations. A function or method written without a body (`func next() -> Int`)
    /// takes the body registered under its name (`"hello"`), or under `Type.method` for a method
    /// (`"Counter.next"`, `"Sequence.firsts"`). What is declared belongs to the host: `help` shows it as a
    /// builtin, and a script's own declarations may overload it. A body is Swift the host gives the
    /// interpreter to run, and "What a Swift body can rely on" (`NativeBodies`) says what it may assume.
    ///
    /// A function written with a body is checked as a script's is, when it is declared. What it calls (the
    /// program's functions and the host's, evaluated or registered before) and the cases a default argument
    /// names must exist then, or the declaration is refused.
    public func declare(
        _ source: String,
        bodies: [String: @Sendable (_ arguments: [String: Value]) throws -> Value] = [:]
    ) throws(Diagnostic) {
        do {
            try withMainTask {
                // The names it may use are those declared already, and Swift's own types.
                let names = globalNames()
                let program = try PreludeCache.program(for: source, bound: names, keyed: true)
                // A method every sequence has gets the sequence, as a list, in `self`.
                let natives = Dictionary(
                    uniqueKeysWithValues: bodies.map { name, call in
                        (
                            name,
                            (
                                body: { interpreter, arguments in
                                    do { return try call(arguments) } catch {
                                        throw interpreter.hostFailure(error, in: name)
                                    }
                                } as PreludeBody,
                                input: name.hasPrefix("Sequence.")
                                    ? Parameter(
                                        label: nil,
                                        name: "self",
                                        type: .list(.parameter("Element"))
                                    ) : nil
                            )
                        )
                    }
                )
                try declarePreludeExtensions(
                    try declarePrelude(program, natives: natives, capturing: 2)
                )
            }
        } catch let error as SyntaxError {
            throw Diagnostic(
                kind: .syntax(isIncomplete: false),
                message: error.description,
                range: error.range
            )
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// Functions written in Swiit, checked together as a script's are, so that what a body calls,
    /// and a default argument's leading-dot case, are resolved against what is declared by now.
    private func checkedFunctions(_ functions: [FunctionDecl]) throws -> [FunctionDecl] {
        guard let first = functions.first else { return [] }
        let checked: Program
        do {
            checked = try TypeChecker(interpreter: self)
                .check(Program(statements: functions.map { .function($0) }))
        } catch {
            throw RuntimeError("the function \(first.name): \(error)")
        }
        return checked.statements.compactMap {
            if case .function(let resolved) = $0 { resolved } else { nil }
        }
    }

    /// A sequence method written in Swiit, with what its body calls resolved.
    private func checkedSequenceMethod(_ method: FunctionDecl) throws -> Program {
        do {
            return try TypeChecker(interpreter: self)
                .check(Program(statements: [.function(method)]))
        } catch {
            throw RuntimeError("Sequence.\(method.name): \(error)")
        }
    }

    /// A builtin as the host's functions are: the prelude's signature, a
    /// Swift body, and for a sequence method, the `@input` it reads the
    /// sequence from (each item, or all of them).
    private func builtinFunction(
        _ decl: FunctionDecl,
        _ body: FunctionBody,
        input: Parameter?,
        capturing globals: Int
    ) -> Function {
        let parameters = (input.map { [$0] } ?? []) + decl.parameters
        let function = Function(
            name: decl.name,
            parameters: parameters,
            returnType: decl.returnType,
            body: body,
            // What it is written in sees the globals, as a function a script declares does: the
            // builtins alone for the library, and what the script declared as well for a host's.
            captured: Array(scopes.prefix(globals)),
            documentation: decl.documentation,
            attributes: decl.attributes,
            isThrowing: decl.isThrowing,
            isRethrowing: decl.isRethrowing,
            effect: decl.effect,
            generics: decl.generics
        )
        function.isPrelude = true
        return function
    }
}

/// The prelude's tree, by its source: reading it costs more than an
/// interpreter that starts often should pay, and the tree is a value, so
/// interpreters with the same libraries share one reading.
private enum PreludeCache {
    private static let programs = Mutex<[String: Program]>([:])

    /// `keyed`: what the names bound are is part of what is read, so part of the key.
    static func program(
        for source: String,
        bound: [String: NameKind],
        keyed: Bool = false
    ) throws(SyntaxError) -> Program {
        // The names a type may be spelled with come from the bridge, which doesn't change.
        let key = keyed ? source + "\u{0}" + bound.keys.sorted().joined(separator: ",") : source
        if let known = programs.withLock({ $0[key] }) { return known }
        let program = try SwiftSyntaxFrontEnd().parsePrelude(source, bound: bound)
        programs.withLock { $0[key] = program }
        return program
    }
}

extension Interpreter {
    /// The prelude's additions to types, with their bodies checked so that what they call is
    /// resolved before they run.
    func declarePreludeExtensions(_ extensions: [ExtensionDecl]) throws {
        for decl in extensions {
            do {
                let checked = try TypeChecker(interpreter: self)
                    .check(Program(statements: [.typeExtension(decl)]))
                for case .typeExtension(let resolved) in checked.statements {
                    try declare(resolved)
                }
            } catch let error as TypeError {
                throw RuntimeError("the extension of \(decl.typeName): \(error.message)")
            }
        }
    }
}

/// A Swift body of the prelude's, which a host writes taking its arguments by parameter name, and a
/// method its receiver as `self`.
typealias PreludeBody = @Sendable (Interpreter, [String: Value]) throws -> Value

extension FunctionBody {
    /// A native body that calls `call` with the arguments by the names of `parameters`.
    static func byName(_ parameters: [Parameter], _ call: @escaping PreludeBody) -> FunctionBody {
        let names = parameters.map(\.name)
        return .native { interpreter, receiver, values in
            var named: [String: Value] = [:]
            for (name, value) in zip(names, values) { named[name] = value }
            if receiver != .nothing { named["self"] = receiver }
            return try call(interpreter, named)
        }
    }
}
