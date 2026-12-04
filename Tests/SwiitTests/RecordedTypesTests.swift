import Testing

@testable import Swiit

// The types the checker records for each block's variables (`Program.types`), which the compiler
// reads: every one is known, whatever checks the code that declares it, and however often.

/// Every type recorded in `program`'s blocks, nested ones too, by variable.
private func recordedTypes(in program: Program) -> [(String, TypeExpression)] {
    var found: [(String, TypeExpression)] = []
    func visit(_ value: Any) {
        if let block = value as? Program {
            found += block.types.map { ($0.key, $0.value) }
        }
        for child in Mirror(reflecting: value).children { visit(child.value) }
    }
    visit(program)
    return found
}

@Test func aClosureInAnInitializerTypedTwiceKeepsItsParametersType() throws {
    // `capture(…)` has a type of its own, so `Optional(…)` types it alone and then as its argument:
    // the second time, `P(…)` has named the initializer it chose.
    let swiit = Interpreter()
    let source = """
        struct P {
            init(_ n: Int) {}
            init(_ xs: [Int], each: (Int) -> Int) {}
            func run() -> Int { 1 }
        }
        func capture(_ body: () -> Int) -> Int { body() }
        let o = Optional(capture { P([1], each: { $0 + 1 }).run() })
        """
    let program = try swiit.parse(source).get()
    let checked = try TypeChecker(interpreter: swiit).check(program)
    let parameters = recordedTypes(in: checked).filter { $0.0 == "$0" }
    #expect(!parameters.isEmpty)
    #expect(parameters.allSatisfy { $0.1 == .int }, "\(parameters)")
}

@Test func aHostFunctionThatGivesNothingGivesVoid() throws {
    // `print` is the host's, and gives nothing: a closure that ends with it gives Void, and so binds
    // a generic parameter to Void.
    let cases: [(String, String, TypeExpression)] = [
        (
            #"let u = { (x: Int) in print("m") }"#, "u",
            .function(parameters: [.int], returns: .void)
        ),
        (
            #"func start<T>(_ body: () -> T) -> [T] { [] }; let t = start { print("m") }"#, "t",
            .list(.void)
        ),
    ]
    for (source, name, type) in cases {
        let swiit = Interpreter()
        let checked = try TypeChecker(interpreter: swiit).check(try swiit.parse(source).get())
        let recorded = recordedTypes(in: checked).filter { $0.0 == name }
        #expect(recorded.map(\.1) == [type], "\(source)")
    }
}

/// The type `name` is recorded as in `source`, checked.
private func recordedType(of name: String, in source: String) throws -> [TypeExpression] {
    let swiit = Interpreter()
    let checked = try TypeChecker(interpreter: swiit).check(try swiit.parse(source).get())
    return recordedTypes(in: checked).filter { $0.0 == name }.map(\.1)
}

@Test func aClosuresResultBindsAGenericParameterThroughAnOptional() throws {
    // `compactMap` wants `(Element) -> T?`: a closure that gives a String makes T a String.
    let wanting = "func cm<T>(_ f: (Int) throws -> T?) -> [T] { [] }; "
    #expect(try recordedType(of: "t", in: wanting + "let t = cm { $0 + 1 }") == [.list(.int)])
    #expect(
        try recordedType(of: "t", in: wanting + #"let t = cm { _ in "s" }"#) == [.list(.string)]
    )
    #expect(
        try recordedType(of: "t", in: #"let t = [1].compactMap { "\($0)" }"#) == [.list(.string)]
    )
}

@Test func aClosuresParameterHasTheTypeItsContextGivesIt() throws {
    // Nothing says what `$0` or `a` is: an error, as in Swift.
    for source in ["let double = { $0 * 2 }", "let add = { a, b in a + b }"] {
        #expect(throws: Diagnostic.self, "\(source)") { try Interpreter().check(source) }
    }
    // `{ () }` where a function of a value is wanted takes `()`, which binds T, as Swift's does.
    #expect(
        try recordedType(
            of: "t",
            in: "func f<T>(_ g: (T) -> Void) -> [T] { [] }; let t = f({ () })"
        )
            == [.list(.void)]
    )
}

@Test func anOverloadedFunctionUsedAsAValueIsTheOneItsTypeSays() throws {
    let overloads = "func f(_ x: Int) -> Int { x }; func f(_ x: String) -> String { x }; "
    // Nothing says which: an error, as in Swift.
    #expect(throws: Diagnostic.self) { try Interpreter().check(overloads + "let g = f") }
    #expect(
        try recordedType(of: "g", in: overloads + "let g: (Int) -> Int = f")
            == [.function(parameters: [.int], returns: .int)]
    )
}

@Test func aGlobalTheHostBindsIsOfTheTypeItGives() throws {
    struct Size: Encodable { var width: Int }
    let swiit = Interpreter()
    let size = try Value(encoding: Size(width: 2))
    swiit.register(constant: "size", type: .named(try #require(size.typeRef)), size)
    let checked = try TypeChecker(interpreter: swiit)
        .check(try swiit.parse("let s = size").get())
    let recorded = recordedTypes(in: checked).filter { $0.0 == "s" }.map(\.1)
    // Swift's value is of the Swift type, not of a record whose fields aren't known.
    #expect(recorded.map(\.description) == ["Size"])
}

@Test func whatAGenericDeclarationLeavesOpenIsStillKnown() throws {
    let cases: [(String, String, String)] = [
        // `init(catching:)` is where Failure == Error, which fixes Failure for the call.
        ("let b = Result { 1 }", "b", "Result<Int, Error>"),
        ("let b = Result { 1 }; if case .failure(let e) = b { print(e) }", "e", "Error"),
        // A closure a generic function gives back has its own T.
        (
            "func f<T>(_ g: (T) -> Void) -> (T?) -> Void { { x in if let y = x { g(y) } } }",
            "y", "T"
        ),
        // What `any Collection` holds is of any type.
        ("func f(_ c: any Collection) { for v in c { print(v) } }", "v", "Any"),
    ]
    for (source, name, type) in cases {
        #expect(try recordedType(of: name, in: source).map(\.description) == [type], "\(source)")
    }
}

@Test func aCallTakesWhatItLeavesOpenFromWhatItIsUsedAs() throws {
    let swiit = Interpreter()
    let checker = TypeChecker(interpreter: swiit)
    _ = try checker.check(try swiit.parse("struct Stack<Element> { init() {} }").get())
    let cases: [(String, TypeExpression)] = [
        ("Stack()", .named("Stack", [.int])),
        ("Array()", .list(.string)),
        ("Set()", .named(.set, [.int])),
    ]
    for (source, expected) in cases {
        guard case .expression(var call) = try swiit.parse(source).get().statements.first else {
            Issue.record("\(source) isn't an expression")
            continue
        }
        #expect(try checker.typeOf(&call, expecting: expected) == expected, "\(source)")
    }
}

@Test func namesWrittenBeforeATypeHaveIt() throws {
    // `var a, b: Int`: each name with neither a type nor a value has the next type written.
    #expect(try recordedType(of: "a", in: "func f() { var a, b: Int; a = 1; b = 2 }") == [.int])
    #expect(
        try recordedType(of: "e", in: "struct S { var d, e: Int }; let e = S(d: 1, e: 2).d")
            == [.int]
    )
}
