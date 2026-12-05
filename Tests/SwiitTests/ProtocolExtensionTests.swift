import Foundation
import Swiit
import Testing

// An extension of one of Swift's protocols reaches every value that conforms to it, the built-in
// kinds among them, by the rule that applies to any type.

@Test func anExtensionOfCollectionReachesEveryCollection() throws {
    let source = "extension Collection { func size() -> Int { count } }\n"
    let swiit = Interpreter()
    _ = try swiit.evaluate(source)
    #expect(try swiit.evaluate("[1, 2].size()") == 2)
    #expect(try swiit.evaluate("\"abc\".size()") == 3)
    #expect(try swiit.evaluate("[1: 2].size()") == 1)
    #expect(try swiit.evaluate("(1...4).size()") == 4)
}

@Test func anExtensionOfAProtocolGivesWhatEachTypeHasForSelfAndItsAssociatedTypes() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        "extension Collection { func head() -> Element? { first }; func me() -> Self { self } }"
    )
    let types = try ["\"hey\".head()", "[3, 4].head()", "\"ab\".me()", "[1].me()"]
        .map { try swiit.typeExpression(ofExpression: $0).description }
    #expect(types == ["Character?", "Int?", "String", "[Int]"])
    #expect(try swiit.evaluate("[3, 4].head()") == 3)
}

@Test func aGenericValueHasTheMembersOfSwiftsProtocolsItIsConstrainedTo() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        func firstOf<C: Collection>(_ c: C) -> C.Element? { c.first }
        func shuffledCount<S: Sequence>(_ s: S) -> Int { s.shuffled().count }
        """
    )
    #expect(try swiit.typeExpression(ofExpression: "firstOf(\"ab\")").description == "Character?")
    #expect(try swiit.evaluate("shuffledCount(1...3)") == 3)
}

@Test func anExtensionOfSequenceReachesWhatIteratesOnly() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate("extension Sequence { func marked() -> Int { 1 } }")
    #expect(try swiit.evaluate("(1..<3).marked()") == 1)
    // A range of Doubles is not a sequence.
    #expect(throws: Error.self) { try swiit.evaluate("(1.0...2.0).marked()") }
}

@Test func theBuiltInKindsConformToTheProtocolsSwiftGivesThem() throws {
    let swiit = Interpreter()
    #expect(try swiit.evaluate("[1] is Collection") == true)
    #expect(try swiit.evaluate("\"a\" is Collection") == true)
    #expect(try swiit.evaluate("[1: 2] is Sequence") == true)
}

@Test func theViewsOfADictionaryAndOfTextAreDeclaredMembers() throws {
    let swiit = Interpreter()
    #expect(try swiit.evaluate("[1: 2].keys") == [1])
    #expect(try swiit.evaluate("[1: 2].values") == [2])
    #expect(try swiit.evaluate("\"a\\nb\".lines") == Value(["a", "b"] as [String]))
    #expect(try swiit.evaluate("\"\".lines") == Value([] as [String]))
    // They are found as any extension's members are, so a script can read them in its own.
    _ = try swiit.evaluate("extension Dictionary { var firstKey: Key? { keys.first } }")
    #expect(try swiit.evaluate("[7: 8].firstKey") == 7)
}

@Test func anExtensionOfABuiltInTypeAddsStaticMembers() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        extension Int {
            static var answer: Int { 42 }
            static func make(_ n: Int) -> Int { n + 1 }
        }
        """
    )
    #expect(try swiit.evaluate("Int.answer") == 42)
    #expect(try swiit.evaluate("Int.make(6)") == 7)
    // Swift's own static members are still found.
    #expect(try swiit.evaluate("Int.max") == Value(Int.max))
}

@Test func anExtensionOfABuiltInTypeAddsSubscripts() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        extension Array {
            subscript(safe position: Int) -> Element? {
                position >= 0 && position < count ? self[position] : nil
            }
        }
        extension String {
            subscript(position: Int) -> Character { Array(self)[position] }
        }
        """
    )
    #expect(try swiit.evaluate("[7, 8][safe: 1]") == 8)
    #expect(try swiit.evaluate("[7, 8][safe: 5]") == .nothing)
    #expect(try swiit.evaluate("String(\"abc\"[1])") == Value("b"))
    // The type's own subscripts are still its own.
    #expect(try swiit.evaluate("[7, 8][0]") == 7)
}

@Test func anEntryOfAListOfClosuresCanBeCalled() throws {
    let swiit = Interpreter()
    #expect(
        try swiit.evaluate("var fs: [() -> Int] = [{ 10 }, { 20 }]\nfs[1]()") == 20
    )
}

@Test func aTypeHasWhatTheProtocolsItNamesRequireUnlessSwiftDerivesIt() throws {
    let swiit = Interpreter()
    // Swift writes Equatable from the fields; CustomStringConvertible asks for a description.
    _ = try swiit.evaluate("struct Pair: Equatable { var a: Int; var b: Int }")
    #expect(throws: Error.self) { try swiit.evaluate("struct Shown: CustomStringConvertible {}") }
    _ = try swiit.evaluate(
        "struct Named: CustomStringConvertible { var description: String { \"n\" } }"
    )
    // A protocol a generic asks for is met only by a type that conforms to it.
    _ = try swiit.evaluate("func same<T: Numeric>(_ x: T) -> T { x }")
    #expect(try swiit.evaluate("same(2)") == 2)
    #expect(throws: Error.self) { try swiit.evaluate("same(\"a\")") }
}

@Test func swiftsNameForProtocolsTogetherStandsForEach() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        struct Point: Codable { var x: Int }
        func encoded<T: Encodable>(_ value: T) -> Int { 1 }
        func decoded<T: Decodable>(_ value: T) -> Int { 2 }
        """
    )
    #expect(try swiit.evaluate("encoded(Point(x: 1)) + decoded(Point(x: 1))") == 3)
    #expect(try swiit.evaluate("let any: any Codable = Point(x: 1); 0") == 0)
}

@Test func aTypeParameterPassesAsTheProtocolsItsConstraintsMakeItConformTo() throws {
    // `init<S: Sequence & LosslessStringConvertible>(_:) where S.Element == Character` is more
    // specific than `init(_: some Sequence<Character>)` and `init<T: LosslessStringConvertible>`.
    let swiit = Interpreter()
    #expect(try swiit.evaluate(#"String("x")"#) == "x")
    #expect(try swiit.evaluate(#"String("ab".dropFirst())"#) == "b")
}

@Test func whatOnlyAnExtensionAddsIsCalledAsTheCheckerChoseIt() throws {
    // As in Swift: a requirement is the value's own, and what only an extension of the protocol
    // adds is the extension's, whatever the value has.
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        protocol Named { func name() -> String }
        extension Named {
            func name() -> String { "default" }
            func kind() -> String { "named" }
        }
        struct Dog: Named {
            func name() -> String { "dog" }
            func kind() -> String { "dog" }
        }
        func describe<T: Named>(_ x: T) -> String { x.name() + " " + x.kind() }
        """
    )
    #expect(try swiit.evaluate("describe(Dog())") == "dog named")
    #expect(try swiit.evaluate("Dog().kind()") == "dog")
    // An extension of Equatable reaches an array of what is Equatable, by its static type.
    _ = try swiit.evaluate(
        "extension Equatable { func same(_ other: Self) -> Bool { self == other } }"
    )
    #expect(try swiit.evaluate("[1, 2].same([1, 2])") == true)
}

@Test func aTypeParameterHasTheOperatorsAndStaticMembersItsProtocolsGive() throws {
    let swiit = Interpreter()
    _ = try swiit.evaluate(
        """
        struct V: AdditiveArithmetic {
            var n: Int
            static var zero: V { V(n: 0) }
            static func + (a: V, b: V) -> V { V(n: a.n + b.n) }
            static func - (a: V, b: V) -> V { V(n: a.n - b.n) }
        }
        func twice<T: Numeric>(_ x: T) -> T { var y = x; y += x; return y * 1 }
        func flip<T: SignedNumeric>(_ x: T) -> T { -x }
        func plusZero<T: AdditiveArithmetic>(_ x: T) -> T { T.zero + x }
        func total<S: Sequence>(_ s: S) -> S.Element where S.Element: AdditiveArithmetic {
            var t = S.Element.zero
            for x in s { t = t + x }
            return t
        }
        """
    )
    #expect(try swiit.evaluate("twice(3)") == 6)
    #expect(try swiit.evaluate("twice(1.5)") == 3.0)
    #expect(try swiit.evaluate("flip(2)") == -2)
    #expect(try swiit.evaluate("plusZero(V(n: 3)).n") == 3)
    #expect(try swiit.evaluate("total([1.5, 2])") == 3.5)
    // As an argument too, where what the call is used as (`Any`) says nothing of `S.Element`.
    #expect(try swiit.evaluate("String(describing: total([V(n: 1), V(n: 2)]).n)") == "3")
    #expect(throws: Error.self) {
        try swiit.evaluate("func bad<T: Equatable>(_ x: T) -> T { x + x }")
    }
}
