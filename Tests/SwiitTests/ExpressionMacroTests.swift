import Foundation
import Swiit
import Testing

// Expression macros a host registers: expanded where the checker reaches them, from the types there.

private struct Refused: Error, CustomStringConvertible {
    var description: String { "refused" }
}

/// `#mapped(xs) { … }`: the closure mapped over the sequence, which types the closure's parameter.
private let mapped = ExpressionMacro("mapped") { expansion in
    let (items, body) = (expansion.arguments[0], expansion.arguments[1])
    return "\(items.placeholder).map(\(body.placeholder))"
}

/// `#first("name", value)`: the first of a value's members the text names, as a method call if the
/// value has it, else as a global function called with the value.
private let first = ExpressionMacro("first") { expansion in
    guard case .text(let name) = expansion.arguments[0].form else { throw Refused() }
    let value = expansion.arguments[1].placeholder
    for candidate in ["\(value).\(name)()", "\(name)(\(value))"] {
        if (try? expansion.type(of: candidate)) != nil { return candidate }
    }
    throw Refused()
}

@Test func aMacroStandsForWhatItExpandsTo() throws {
    let swiit = Interpreter()
    swiit.register(mapped)
    #expect(try swiit.evaluate("#mapped([1, 2, 3]) { $0 * 10 }") == [10, 20, 30])
    #expect(
        try swiit.evaluate(#"let words = ["a", "b"]; #mapped(words) { $0.uppercased() }"#) == [
            "A", "B",
        ]
    )
    // The closure's parameter is typed where the expansion passes it: an Int has no uppercased().
    #expect(throws: Diagnostic.self) {
        try swiit.evaluate("#mapped([1, 2]) { $0.uppercased() }")
    }
}

@Test func aMacroIsExpandedInItsPlace() throws {
    let swiit = Interpreter()
    swiit.register(mapped)
    // Inside a function, a local is what the argument names; as a statement, it is still a macro.
    #expect(
        try swiit.evaluate(
            """
            func scaled(_ xs: [Int], by k: Int) -> [Int] { #mapped(xs) { $0 * k } }
            scaled([1, 2], by: 3)
            """
        ) == [3, 6]
    )
    #expect(try swiit.evaluate("var n = 0; #mapped([1, 2]) { n += $0 }; n") == 3)
}

@Test func anExpansionTriesCandidatesByTheirTypes() throws {
    let swiit = Interpreter()
    swiit.register(first)
    swiit.register("shout") { (text: String) in text.uppercased() + "!" }
    #expect(try swiit.evaluate(#"#first("uppercased", "hi")"#) == "HI")
    #expect(try swiit.evaluate(#"#first("shout", "hi")"#) == "HI!")
    // A failed candidate leaves nothing behind: what comes after is checked as before.
    #expect(try swiit.evaluate(#"let a = #first("shout", "x"); let b = a + "?"; b"#) == "X!?")

    let diagnostic = #expect(throws: Diagnostic.self) {
        try swiit.evaluate(#"#first("nothing", 1)"#)
    }
    #expect(diagnostic?.message == "#first: refused")
}

@Test func anExpansionSeesTheTypesAndNamesAtItsPlace() throws {
    let swiit = Interpreter()
    let seen = Seen()
    swiit.register(
        ExpressionMacro("look") { expansion in
            let argument = expansion.arguments[0]
            let type = try expansion.type(of: argument.placeholder)
            seen.add(
                [
                    "\(argument.form)", "\(type)",
                    "\(expansion.expectedType.map { "\($0)" } ?? "none")",
                    "\(expansion.members(of: type).contains { $0.name == "area" })",
                    "\(expansion.declarations(named: "Square").count)",
                ]
                .joined(separator: " ")
            )
            return argument.placeholder
        }
    )
    _ = try swiit.evaluate(
        """
        struct Square { var side: Int; var area: Int { side * side } }
        let s: Square = #look(Square(side: 2))
        #look("text")
        #look { 1 }
        """
    )
    #expect(
        seen.lines == [
            "expression Square Square true 1", #"text("text") String none false 1"#,
            "closure () -> Int none false 1",
        ]
    )
}

@Test func aMacroNoOneRegisteredIsATypeError() {
    let diagnostic = #expect(throws: Diagnostic.self) { try Interpreter().evaluate("#nothing(1)") }
    #expect(diagnostic?.message == "no macro named '#nothing'")
}

private final class Seen: @unchecked Sendable {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

@Test func anArgumentWithoutATypeOfItsOwnTakesItFromWhereItGoes() throws {
    let swiit = Interpreter()
    swiit.register(first)
    // `[]` has no type alone; passed to `total`, it is the `[Int]` that takes.
    #expect(
        try swiit.evaluate(
            #"func total(_ xs: [Int]) -> Int { xs.reduce(0, +) }; #first("total", [])"#
        ) == 0
    )
}
