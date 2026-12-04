import Testing

@testable import Swiit

// Errors of your own, as Swift has them: `throw`, types that are `Error`, and
// `catch` clauses with patterns.

private func interpreter() -> Interpreter {
    Interpreter(
        host: Interpreter.Host(output: OutputSink({ _ in true }), error: OutputSink({ _ in true }))
    )
}

private func eval(_ source: String) throws -> Value {
    let swiit = interpreter()
    return try onLargeStack { try swiit.evaluate(source) }
}

private func typeError(_ source: String) -> String? {
    do {
        _ = try eval(source)
        return nil
    } catch let error as Diagnostic {
        return error.kind == .type ? error.message : "not a type error: \(error.message)"
    } catch {
        return "\(error)"
    }
}

private let errors = """
    struct Oops: Error { let code: Int }
    enum Bad: Error { case input, network(code: Int) }
    func check(_ n: Int) throws -> Int {
        if n < 0 { throw Oops(code: n) }
        if n == 0 { throw Bad.input }
        if n > 100 { throw Bad.network(code: n) }
        return n
    }

    """

@Test func aThrownErrorIsCaught() throws {
    #expect(
        try eval(errors + "var got = 0; do { got = try check(5) } catch { got = -1 }; got")
            == .int(5)
    )
    #expect(
        try eval(errors + "var got = 0; do { got = try check(-3) } catch { got = -1 }; got")
            == .int(-1)
    )
    // What `catch` binds is the error itself, cast to get at its fields.
    #expect(
        try eval(
            errors
                + "var code = 0; do { _ = try check(-3) } catch { code = (error as? Oops)?.code ?? 0 }; code"
        )
            == .int(-3)
    )
    #expect(
        try eval(
            errors
                + "var s = \"\"; do { _ = try check(-3) } catch { s = error.localizedDescription }; s"
        )
            == .string("Oops(code: -3)")
    )
}

@Test func catchClausesMatchByPattern() throws {
    let catching =
        errors + """
            func kind(_ n: Int) -> String {
                do {
                    _ = try check(n)
                    return "fine"
                } catch let oops as Oops where oops.code < -10 {
                    return "very negative"
                } catch is Oops {
                    return "negative"
                } catch Bad.input {
                    return "zero"
                } catch Bad.network(let code) {
                    return "network \\(code)"
                } catch {
                    return "other"
                }
            }

            """
    #expect(
        try eval(catching + "[kind(1), kind(-20), kind(-1), kind(0), kind(200)]")
            == .list(
                ["fine", "very negative", "negative", "zero", "network 200"].map(Value.string)
            )
    )
}

@Test func anErrorNoClauseMatchesGoesOn() throws {
    let source =
        errors + """
            var log: [String] = []
            func inner() throws {
                do { _ = try check(0) } catch is Oops { log.append("inner") }
            }
            do { try inner() } catch Bad.input { log.append("outer") }
            log
            """
    #expect(try eval(source) == .list([.string("outer")]))
    // A catch that doesn't catch everything leaves the function throwing.
    #expect(
        typeError(errors + "func f() { do { _ = try check(0) } catch is Oops { } }")
            == "this can throw, but f isn't 'throws': mark it 'throws', or use do/catch, try? or try!"
    )
}

@Test func onlyAnErrorIsThrown() {
    #expect(
        typeError("struct Plain {}; func f() throws { throw Plain() }")
            == "only an Error can be thrown, and Plain isn't one: declare it ': Error'"
    )
    #expect(
        typeError("func f() { throw CancellationError(localizedDescription: \"x\") }")
            == "throw can throw, but f isn't 'throws': mark it 'throws', or use do/catch, try? or try!"
    )
    // A field needn't be anything for its type to be an Error.
    #expect(
        typeError(
            "struct Wrapped: Error { let values: [Int: [String]] }; func f() throws { throw Wrapped(values: [:]) }"
        ) == nil
    )
    #expect(
        typeError(errors + "do { _ = try check(1) } catch .input { }")
            == "an error could be of any type: write the enum's name, as in Kind.input"
    )
}

@Test func anErrorIsAnErrorWhereOneIsWanted() throws {
    #expect(try eval("struct Oops: Error {}; let e: Error = Oops(); e is Oops") == .bool(true))
    #expect(
        try eval(
            "let x: Any = 3; var s = \"\"; switch x { case let n as Int: s = \"int \\(n)\"; case is String: s = \"string\"; default: s = \"other\" }; s"
        )
            == .string("int 3")
    )
}

// A value of a type parameter has what its constraints say, and no more, as in Swift.

@Test func aTypeParameterHasTheMembersOfItsConstraints() throws {
    #expect(typeError("func f<T>(_ x: T) -> Int { x.count }") == "T has no member 'count'")
    let scored = """
        protocol Scored { var score: Int { get } }
        struct A: Scored { var score: Int }
        func best<T: Scored>(_ x: T) -> Int { x.score }
        best(A(score: 3))
        """
    #expect(try eval(scored) == .int(3))
}

// Every type parameter of a call is bound by its arguments or by what it is used as, as in Swift.

@Test func aTypeParameterNothingBindsIsAnError() throws {
    #expect(
        typeError("let xs = Array()") == "Array: generic parameter 'Element' could not be inferred"
    )
    #expect(
        typeError("func pick<T>() -> T? { nil }; let x = pick()")
            == "pick: generic parameter 'T' could not be inferred"
    )
    #expect(try eval("let xs: [Int] = Array(); xs.count") == .int(0))
    #expect(try eval("func pick<T>() -> T? { nil }; let x: Int? = pick(); x == nil") == .bool(true))
    #expect(
        typeError("enum E { case a }; func f(_ t: E.Type) -> Int { t.name }")
            == "type 'E' has no member 'name'"
    )
}

@Test func anAssociatedTypeIsWhatItsRequirementSays() throws {
    let sum = """
        func sum<S: Sequence>(_ s: S) -> Int where S.Iterator.Element == Int {
            var t = 0
            for x in s { t += x }
            return t
        }
        sum([1, 2, 3])
        """
    #expect(try eval(sum) == .int(6))
    #expect(
        typeError("func f<S: Sequence>(_ s: S) { for x in s { let n: Int = x } }")
            == "the value must be Int, not S.Element"
    )
}

// A generic type's type arguments say what its members hold, written or inferred.

@Test func aGenericTypeHoldsWhatItsArgumentsSay() throws {
    let stack = """
        struct Stack<Element> {
            var items: [Element] = []
            mutating func pop() -> Element? { items.popLast() }
            subscript(i: Int) -> Element { items[i] }
        }
        protocol Sized { func size() -> Int }
        extension Stack: Sized { func size() -> Int { items.count } }
        func measure<S: Sized>(_ s: S) -> Int { s.size() }

        """
    #expect(
        typeError(stack + "var s = Stack<Int>(); let x: String = s.pop()")
            == "the value must be String, not Int?"
    )
    #expect(
        typeError(stack + "let s = Stack(items: [1]); let x: String = s[0]")
            == "the value must be String, not Int"
    )
    #expect(
        typeError(stack + "let s: String = Stack(items: [\"a\"])")
            == "the value must be String, not Stack<String>"
    )
    #expect(
        typeError("let d = Dictionary<Int, String>(); let s: String = d")
            == "the value must be String, not [Int: String]"
    )
    let used = """
        var s = Stack<Int>()
        s.items = [1, 2]
        var t = 0
        while let top = s.pop() { t = t * 10 + top }
        t + measure(Stack(items: ["a"]))
        """
    #expect(try eval(stack + used) == .int(22))
}

// An extension of a generic type is generic over its parameters, with what its `where` says.

@Test func anExtensionSeesTheTypeParametersOfItsType() throws {
    #expect(
        typeError("extension Dictionary { var firstKey: Int { keys[0] } }")
            == "firstKey's result must be Int, not Key"
    )
    let stack = """
        struct Stack<Element> { var items: [Element] = [] }
        extension Stack { func peek() -> Element? { items.last } }
        extension Stack where Element == Int { func total() -> Int { items.reduce(0, +) } }

        """
    #expect(
        typeError(stack + "let x: String = Stack(items: [1]).peek()")
            == "the value must be String, not Int?"
    )
    #expect(try eval(stack + "Stack(items: [1, 2]).total()") == .int(3))
    let pair = """
        struct Pair<T: Equatable> { var a: T; var b: T }
        extension Pair { var same: Bool { a == b } }
        Pair(a: 1, b: 1).same
        """
    #expect(try eval(pair) == .bool(true))
}

// A generic enum's type arguments say what its payloads bind.

@Test func aGenericEnumsPayloadIsWhatItsArgumentsSay() throws {
    let box = "enum Box<T> { case some(T), none }; let r: Box<Int> = .some(1)\n"
    #expect(
        typeError(box + "switch r { case .some(let v): let s: String = v; case .none: break }")
            == "the value must be String, not Int"
    )
    #expect(
        typeError(box + "if case .some(let v) = r { let s: String = v }")
            == "the value must be String, not Int"
    )
}

@Test func anObserverSeesThePropertyAsItsDefaultTypedIt() throws {
    #expect(
        typeError("struct S { var n = 1 { didSet { let s: String = oldValue } } }")
            == "the value must be String, not Int"
    )
}

@Test func aTaskGroupHasTheTypeOfItsChildren() throws {
    #expect(
        typeError(
            "await withTaskGroup(of: Int.self) { g in for await v in g { let s: String = v } }"
        ) == "the value must be String, not Int"
    )
}

@Test func whatNothingGivesATypeToIsAnError() throws {
    // `nil` takes its type from where it is: a declaration's, the other side of `??` or `==`.
    #expect(typeError("let x = nil")?.hasPrefix("'nil' needs a type") == true)
    #expect(try eval("nil ?? nil ?? 3") == .int(3))
    #expect(try eval("let x: Int? = 2; nil == x") == .bool(false))
    #expect(typeError(#"let k = \.count"#)?.contains("needs a type here") == true)
    // A closure whose returns give different types says which it returns.
    #expect(
        typeError(#"let f = { (b: Bool) in if b { return 1 }; return "x" }"#)?
            .hasPrefix("can't tell what the closure returns") == true
    )
}
