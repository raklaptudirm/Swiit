import Foundation
import Swiit
import Testing

// Giving scripts Swift functions and values: closures, globals, failures, per-task state and tasks.

extension Interpreter {
    /// A type a script or the host declared, as a reference.
    fileprivate func type(_ name: String) -> TypeExpression {
        .named(TypeRef(named: name, in: self)!)
    }
}

private final class Log: @unchecked Sendable {
    var text = ""
}

private func interpreter(
    limits: Interpreter.Limits = Interpreter.Limits(),
    log: Log = Log()
) -> Interpreter {
    Interpreter(
        host: Interpreter.Host(
            output: OutputSink({
                log.text += $0; return true
            }),
            error: OutputSink({
                log.text += "err: " + $0; return true
            })
        ),
        limits: limits
    )
}

private struct Stop: Error {}

private struct Status: Error { var code: Int32 }

private final class Mark: @unchecked Sendable {
    let label: String
    init(_ label: String) { self.label = label }
}

private final class Handle: BridgedValue, CustomStringConvertible, @unchecked Sendable {
    let task: ScriptTask
    init(_ task: ScriptTask) { self.task = task }
    var description: String { "Handle" }
}

/// Swift types a host encodes into struct values, by their own names.
private struct Failure: Encodable { var code: Int }

@Test func aRegisteredClosureIsAnOrdinaryFunction() throws {
    let swiit = interpreter()
    swiit.register("clamp") { (x: Int, lo: Int, hi: Int) in min(max(x, lo), hi) }
    swiit.register("greet", labels: ["name"]) { (name: String) in "hello, \(name)" }
    swiit.register("twice") { (xs: [Int]) in xs + xs }
    #expect(try swiit.evaluate("clamp(15, 0, 10)") == 10)
    #expect(try swiit.evaluate(#"greet(name: "Rak")"#) == "hello, Rak")
    #expect(try swiit.evaluate("twice([1, 2]).count") == 4)
    // A wrong argument is the usual type error.
    do {
        _ = try swiit.evaluate(#"clamp("a", 0, 10)"#)
        Issue.record("expected a diagnostic")
    } catch let error {
        #expect(error.kind == .type)
        #expect(error.message.contains("Int"))
    }
}

@Test func aRegisteredClosureThatThrowsIsARuntimeDiagnostic() throws {
    struct Refused: Error, CustomStringConvertible { var description: String { "refused" } }
    let swiit = interpreter()
    swiit.register("check", throwing: true) { (x: Int) throws -> Int in
        if x < 0 { throw Refused() }
        return x
    }
    #expect(try swiit.evaluate("try check(1)") == 1)
    do {
        _ = try swiit.evaluate("try check(-1)")
        Issue.record("expected a diagnostic")
    } catch let error {
        guard case .runtime = error.kind else {
            Issue.record("expected a run-time failure"); return
        }
        #expect(error.message.contains("refused"))
    }
}

@Test func valuesSetByTheHostAreReadByTheScript() throws {
    struct Config: Codable { var volume = 7; var name = "main" }
    let swiit = interpreter()
    try swiit.register(record: Config.self)
    let config = try Value(encoding: Config())
    swiit.register(constant: "config", type: .named(try #require(config.typeRef)), config)
    swiit.register(constant: "limit", type: .int, 10)
    #expect(try swiit.evaluate("config.volume * 2") == 14)
    #expect(try swiit.evaluate("limit + 1") == 11)
    #expect(swiit["limit"] == 10)
}

@Test func removingAGlobalRemovesIt() throws {
    let swiit = interpreter()
    swiit.register(constant: "answer", type: .int, Value(42))
    #expect(try swiit.evaluate("answer") == 42)
    swiit.removeGlobal(named: "answer")
    #expect(throws: Diagnostic.self) { try swiit.evaluate("answer") }

    // A name declared again, in a layer over the first, is removed from both.
    _ = try swiit.evaluate("let twice = 1")
    _ = try swiit.evaluate("let twice = 2")
    swiit.removeGlobal(named: "twice")
    #expect(throws: Diagnostic.self) { try swiit.evaluate("twice") }
}

@Test func aHostFunctionFailsWithADiagnosticOrEndsTheRun() throws {
    let log = Log()
    let swiit = interpreter(log: log)
    swiit.register(
        ImplementedSymbol.function(name: "fail", returns: .int, isThrowing: true) { _ in
            throw Diagnostic.runtime(
                "nope",
                thrown: try Value(encoding: Failure(code: 7)),
                cause: Status(code: 3)
            )
        }
    )
    swiit.register(
        ImplementedSymbol.function(name: "stop", isThrowing: true) { _ in
            throw Diagnostic.fatal("stopped", cause: Stop())
        }
    )
    // A script can catch a script error, and what it carries.
    _ = try swiit.evaluate("struct Failure: Error { let code: Int }")
    #expect(
        try swiit.evaluate(
            "var r = -1; do { _ = try fail() } catch let f as Failure { r = f.code } catch { r = -2 }; r"
        ) == 7
    )
    #expect(try swiit.evaluate("(try? fail()) == nil") == true)
    let failure = #expect(throws: Diagnostic.self) { try swiit.evaluate("try fail()") }
    #expect(failure?.message == "nope")
    guard case .runtime(let ran)? = failure?.kind, case .hostError(let own) = ran.origin else {
        Issue.record("expected a run-time failure with an error of the host's own")
        return
    }
    #expect((own as? Status)?.code == 3)
    // A fatal failure is not caught, runs the defers, and reaches the host.
    let stopped = #expect(throws: Diagnostic.self) {
        try swiit.evaluate(
            #"func f() throws { defer { print("deferred") }; try stop() }; do { try f() } catch { print("caught") }"#
        )
    }
    guard case .fatal(let ended)? = stopped?.kind, case .hostError(let cause) = ended.origin else {
        Issue.record("expected a fatal failure with an error of the host's own")
        return
    }
    #expect(cause is Stop)
    #expect(log.text == "deferred\n")
}

@Test func theHostKeepsStateForEachTask() throws {
    let swiit = interpreter()
    swiit.host.makeTaskState = { Mark("task") }
    swiit.taskState = Mark("main")
    nonisolated(unsafe) let running = swiit
    swiit.register("who") { () -> String in (running.taskState as? Mark)?.label ?? "none" }
    #expect(try swiit.evaluate("who()") == "main")
    #expect(try swiit.evaluate("await Task { who() }.value") == "task")
    #expect((swiit.taskState as? Mark)?.label == "main")
}

@Test func aHostFunctionCanSayItGivesAScriptsStruct() throws {
    let swiit = interpreter()
    _ = try swiit.evaluate("struct P { var x: Int }")
    let id = try #require(TypeRef(named: "P", in: swiit))
    swiit.register(
        ImplementedSymbol.function(name: "hostP", returns: .named(id)) { _ in
            try swiit.make(id, arguments: [("x", Value(5))])
        }
    )
    #expect(try swiit.evaluate("hostP().x + 1") == Value(6))
}

@Test func aDictionaryIsAParameterAndAResult() throws {
    let swiit = interpreter()
    swiit.register("shout") { (words: [String: String]) in words.mapValues { $0.uppercased() } }
    #expect(try swiit.evaluate(#"shout(["a": "x"])["a"]"#) == "X")
    // The checker knows its type: a wrong one is found before the script runs.
    #expect(throws: (any Error).self) { try swiit.evaluate(#"shout(["a": 1])"#) }
    #expect(throws: (any Error).self) { try swiit.evaluate("shout([1, 2])") }
}

@Test func wordsAndValuesConvertToTheTypeAParameterNames() throws {
    let swiit = interpreter()
    _ = try swiit.evaluate("enum Kind { case file, directory }")
    #expect(
        TypeRef(named: "Kind", in: swiit)!.enumCase(named: "file", in: swiit)?.description
            == "file"
    )
    #expect(TypeRef(named: "Kind", in: swiit)!.enumCase(named: "nope", in: swiit) == nil)
    #expect(swiit.converted(Value(3), to: .int) == 3)
    #expect(swiit.converted(Value("3"), to: .int) == nil)
    // A String is not a Character or a Substring, as in Swift, where only a literal is one; a
    // Character and a Substring are each their own.
    let letter = Character("a").value
    #expect(swiit.converted(letter, to: swiit.type("Character")) == letter)
    #expect(swiit.converted(Value("a"), to: swiit.type("Character")) == nil)
    #expect(swiit.converted(Value("x"), to: swiit.type("Substring")) == nil)
    #expect(swiit.converted(letter, to: .string) == nil)
    #expect(swiit.typeExpression(of: letter) == swiit.type("Character"))
    #expect(swiit.typeExpression(of: Substring("ab").value) == swiit.type("Substring"))
    #expect(swiit.typeExpression(of: Value(3)) == .int)
    #expect(swiit.typeExpression(of: [1, 2]) == .list(.int))
    // What a value doesn't record is Any: an empty list's element, elements of different types,
    // what `nil` wraps.
    #expect(swiit.typeExpression(of: []) == .list(.any))
    #expect(swiit.typeExpression(of: [1, "a"]) == .list(.any))
    #expect(swiit.typeExpression(of: .nothing) == .optional(.any))
    // A class's instance is of its class.
    _ = try swiit.evaluate("final class Box { var n = 0 }")
    #expect(try swiit.typeExpression(of: swiit.evaluate("Box()")) == swiit.type("Box"))
    // A type as a value is of its metatype, as `T.self` is given to a host function.
    #expect(try swiit.typeExpression(of: swiit.evaluate("Int.self")) == .metatype(.init(.int)))
    #expect(
        try swiit.typeExpression(of: swiit.evaluate("Kind.self"))
            == .metatype(.init(swiit.type("Kind")))
    )
}

@Test func aHostStartsAndJoinsTasksAndLetsScriptsAwaitThem() throws {
    let swiit = interpreter()
    nonisolated(unsafe) let running = swiit
    let handle = TypeRef(nativeType: "Handle")
    swiit.register(
        ImplementedSymbol.function(name: "spawn", returns: .named(handle)) { _ in
            Value(Handle(try running.startTask(state: nil) { Value(42) }))
        }
    )
    swiit.register(computed: "clock", type: .int) { Value(7) }
    // A handle is awaited by its `async` member, as Swift says it.
    swiit.register(
        BridgedType<Handle>(named: "Handle")
            .member(
                .method("wait", returns: .int, isAsync: true) { receiver, _ in
                    guard let handle = try? Handle(receiver) else {
                        throw Diagnostic.runtime("nothing to await")
                    }
                    return try running.join(handle.task)
                }
            )
    )
    #expect(try swiit.evaluate("clock + clock") == 14)
    #expect(try swiit.evaluate("await spawn().wait()") == 42)
    swiit.cancelAndJoinTasks()
}

@Test func aProtocolTheHostDescribesIsOneScriptsConformToAndAreGenericOver() throws {
    let swiit = interpreter()
    swiit.register(
        ImplementedType(
            protocol: "Shape",
            members: [
                .requirement(.property(Symbol.Property(name: "area", type: .double))),
                .requirement(
                    .method(
                        Symbol.Method(
                            name: "scaled",
                            signature: Symbol.Signature(
                                parameters: [
                                    Symbol.Parameter(label: "by", name: "k", type: .double)
                                ],
                                returns: .double
                            )
                        )
                    )
                ),
            ]
        )
    )
    try swiit.evaluate(
        """
        struct Square: Shape {
            var side: Double
            var area: Double { side * side }
            func scaled(by k: Double) -> Double { area * k }
        }
        func total<T: Shape>(_ shapes: [T]) -> Double { shapes.map { $0.scaled(by: 2) }.reduce(0.0, +) }
        extension Shape { var half: Double { area / 2 } }
        """
    )
    #expect(try swiit.evaluate("total([Square(side: 1), Square(side: 2)])") == Value(10.0))
    #expect(try swiit.evaluate("let s: any Shape = Square(side: 4); s.area") == Value(16.0))
    #expect(try swiit.evaluate("Square(side: 2).half") == Value(2.0))
    // What it asks for is asked of what says it conforms.
    #expect(throws: Diagnostic.self) { try swiit.evaluate("struct Dot: Shape { var area = 0.0 }") }
    guard case .type(let shape)? = swiit.globals(named: "Shape").first else {
        Issue.record("Shape is not a type")
        return
    }
    #expect(shape.kind == .protocol)
}

@Test func aRecordTypeIsDeclaredFromItsSwiftType() throws {
    enum Kind: String, Codable, CaseIterable { case file, folder }
    struct Owner: Codable { var name: String }
    struct Entry: Codable {
        var name: String
        var size: Int
        var kind: Kind
        var owner: Owner?
        var children: [Entry]
        var modified: Date
    }
    let swiit = interpreter()
    try swiit.register(record: Entry.self)
    let entry = Entry(
        name: "a",
        size: 3,
        kind: .folder,
        owner: Owner(name: "me"),
        children: [Entry(name: "b", size: 1, kind: .file, children: [], modified: .now)],
        modified: .now
    )
    let value = try Value(encoding: entry)
    swiit.register(constant: "entry", type: .named(try #require(value.typeRef)), value)

    let types = try [
        "entry.size", "entry.kind", "entry.owner", "entry.owner?.name", "entry.children",
        "entry.children[0].name", "entry.modified",
    ]
    .map { try swiit.typeExpression(ofExpression: $0).description }
    #expect(types == ["Int", "String", "Owner?", "String?", "[Entry]", "String", "Date"])
    #expect(try swiit.evaluate("entry.children[0].size + entry.size") == 4)
    #expect(try swiit.evaluate("entry.owner?.name ?? \"\"") == "me")
    // An undeclared field is an error before anything runs.
    #expect(throws: Diagnostic.self) { try swiit.check("entry.missing") }
}

@Test func aRecordTypeWithADictionaryIsNotDeclared() {
    struct Tags: Codable { var tags: [String: Int] }
    #expect(throws: (any Error).self) { try interpreter().register(record: Tags.self) }
}
