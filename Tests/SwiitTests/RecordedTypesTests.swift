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
