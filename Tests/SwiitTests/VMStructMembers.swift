// The programs of VMTests that read and set the fields of a struct held in a local, and call its plain
// methods, the way the loop does, and the cases it leaves to the tree evaluator: a computed property, a
// setter, an observer, a field of another kind, a method that changes its receiver or throws.

let vmStructMembers: [VMSample] = [
    VMSample(
        name: "fields read and set through a local, in a loop",
        source: """
            struct P { var x = 1; var y = 2.5; var name = "p"; var on = false }
            func f(_ n: Int) -> Int {
                var p = P()
                for i in 0..<n {
                    p.x += i
                    p.y *= 1.5
                    p.name = "q\\(i)"
                    p.on = !p.on
                }
                return p.x + p.name.count + (p.on ? 1 : 0)
            }
            f(10)
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "a field set to a value of another kind, a literal into a Double, an optional field",
        source: """
            struct Q { var d: Double = 0; var o: Int? = nil; var s: Any = 1 }
            func f() -> Double {
                var q = Q()
                q.d = 2
                q.o = 5
                q.o = nil
                q.s = "text"
                q.d += 1.5
                return q.d + Double(q.o ?? 3)
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "fields with observers, a setter and a computed property",
        source: """
            struct R {
                var log = 0
                var a = 1 { didSet { log += a } }
                var b: Int { get { a * 2 } set { a = newValue } }
            }
            func f() -> Int {
                var r = R()
                r.a = 3
                r.a += 4
                r.b = 10
                return r.a * 100 + r.b + r.log
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name:
            "plain methods with arguments, a mutating one, and one on a class",
        source: """
            struct V {
                var x: Int
                func plus(_ n: Int) -> Int { x + n }
                func scaled(by k: Int, offset: Int) -> Int { x * k + offset }
                mutating func bump() { x += 1 }
            }
            class C { var n = 0; func inc(_ by: Int) -> Int { n += by; return n } }
            func f(_ k: Int) -> Int {
                var v = V(x: 3)
                let c = C()
                var t = 0
                for i in 0..<k {
                    t += v.plus(i) + v.scaled(by: 2, offset: i)
                    v.bump()
                    t += c.inc(1)
                }
                return t
            }
            f(6)
            """,
        compiles: ["f"]
    ),
    VMSample(
        name:
            "a Double argument given an integer, and an extension method",
        source: """
            struct W { var base: Double; func add(_ d: Double) -> Double { base + d } }
            extension W { func twice() -> Double { base * 2 } }
            func f() -> Double {
                let w = W(base: 1)
                return w.add(2) + w.twice()
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "methods extensions add, called as the checker chose them, whatever the receiver",
        source: """
            protocol Named { var name: String { get } }
            extension Named { func greeting(_ to: String) -> String { "\\(name) to \\(to)" } }
            struct Dog: Named { let name: String }
            extension Array { func second() -> Int { count - 1 } }
            extension Int { func doubled() -> Int { self * 2 } }
            extension Int { func doubled(by k: Int) -> Int { self * k } }
            extension Equatable { func same(_ other: Self) -> Bool { self == other } }
            let numbers = [7, 8, 9]
            func f() -> String {
                let d = Dog(name: "Rex")
                let xs = [4, 5, 6]
                var t = 0
                var s = ""
                for i in 0..<5 {
                    t += xs.second() + numbers.second() + i.doubled() + i.doubled(by: 3)
                    if i.same(2) { s = d.greeting("you") }
                }
                return s + " \\(t)"
            }
            f()
            """,
        compiles: ["f"],
        treeRuns: 0
    ),
    VMSample(
        name: "methods extensions add that the loop leaves: changing, throwing, of a class",
        source: """
            extension Array { mutating func push(_ x: Element) { append(x) } }
            struct Negative: Error {}
            extension Int {
                func checked() throws -> Int { if self < 0 { throw Negative() }; return self }
            }
            class C { var n = 1 }
            extension C { func plus(_ k: Int) -> Int { n + k } }
            func f() -> Int {
                var xs = [1]
                var t = 0
                let c = C()
                for i in -1..<3 {
                    xs.push(i)
                    t += (try? i.checked()) ?? 10
                    t += c.plus(i)
                }
                return xs.count + t
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "a struct's overloaded methods, called as the checker chose them",
        source: """
            struct P {
                var x: Int
                func f(_ a: Int) -> Int { x + a }
                func f(_ a: String) -> Int { x + a.count }
                func f(label a: Int) -> Int { x * a }
            }
            func f() -> Int {
                let p = P(x: 2)
                var t = 0
                for i in 0..<5 { t += p.f(i) + p.f("ab") + p.f(label: i) }
                return t
            }
            f()
            """,
        compiles: ["f"],
        treeRuns: 0
    ),
    VMSample(
        name: "Swift's members of self in an extension: an element, a count, emptiness",
        source: """
            extension Array { func second() -> Element { self[1] } }
            extension String { func size() -> Int { self.count } }
            extension Dictionary { func none() -> Bool { isEmpty } }
            func f() -> Int {
                let xs = [4, 5, 6]
                let word = "abc"
                let table = ["a": 1]
                var t = 0
                for _ in 0..<5 {
                    t += xs.second() + word.size()
                    if table.none() { t += 100 }
                }
                return t
            }
            f()
            """,
        compiles: ["f"],
        treeRuns: 0
    ),
    VMSample(
        name: "casts the checker decides, and ones it leaves to the run",
        source: """
            struct P { var x: Int }
            func f() -> Int {
                let p = P(x: 2)
                let a: Any = p
                var t = 0
                for i in 0..<5 {
                    t += (p as? P)!.x + (p as! P).x + (p is P ? 1 : 0) + ((a as? P)?.x ?? 0)
                    if (i as Any) is String { t += 100 }
                }
                return t
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "a method of a value that is not a variable's, which is made once",
        source: """
            extension String { func size() -> Int { count } }
            struct V {
                var n: Int
                func twice() -> Int { n * 2 }
                func checked() throws -> Int { if n < 0 { throw Negative() }; return n }
            }
            struct Negative: Error {}
            class C { var n = 1 }
            extension C { func plus(_ k: Int) -> Int { n + k } }
            var made = 0
            func make(_ i: Int) -> V { made += 1; return V(n: i) }
            func makeC() -> C { made += 1; return C() }
            func f() -> Int {
                var t = 0
                for i in -1..<3 {
                    t += "abc".size() + [i, i].count.description.count
                    t += make(i).twice() + (i + 1).description.count
                    t += (try? make(i).checked()) ?? 10
                    t += makeC().plus(i)
                }
                return t * 100 + made
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "a class's overloaded methods, called as the checker chose them, overrides too",
        source: """
            class P {
                var x = 1
                func f(_ a: Int) -> Int { x + a }
                func f(_ a: String) -> Int { x + a.count }
                func f(label a: Int) -> Int { x * 100 + a }
            }
            class Q: P {
                override func f(_ a: Int) -> Int { self.x - a }
                func f(_ a: Double) -> Int { Int(a) * 1000 }
            }
            class R: Q {
                override func f(_ a: String) -> Int { a.count * 7 }
            }
            func g() -> Int {
                let items: [P] = [P(), Q(), R()]
                let q = Q()
                var t = 0
                for i in 0..<3 {
                    for p in items {
                        t += p.f(i) + p.f("ab") + p.f(label: i)
                    }
                    t += q.f(2.5) + q.f(i)
                }
                return t
            }
            g()
            """,
        compiles: ["g"]
    ),
    VMSample(
        name: "a method's arguments that are values, each made once whichever path runs it",
        source: """
            var made = 0
            func make(_ i: Int) -> Int { made += 1; return i }
            struct Negative: Error {}
            struct V {
                var n: Int
                func plus(_ k: Int) -> Int { n + k }
                mutating func add(_ k: Int) { n += k }
                func checked(_ k: Int) throws -> Int { if k < 0 { throw Negative() }; return k }
                func lazily(_ k: @autoclosure () -> Int, _ use: Bool) -> Int { use ? k() : 0 }
            }
            class C { var n = 2; func times(_ k: Int) -> Int { n * k } }
            var global = V(n: 5)
            func f() -> Int {
                var v = V(n: 1)
                let c = C()
                var t = 0
                for i in -1..<3 {
                    t += v.plus(make(i)) + c.times(make(i)) + global.plus(make(i))
                    v.add(make(i) * 2)
                    t += (try? v.checked(make(i))) ?? 10
                    t += v.lazily(make(i), i > 0)
                }
                return (t + v.n) * 1000 + made
            }
            f()
            """,
        compiles: ["f"]
    ),
]

let vmFailingStructMembers: [VMSample] = [
    VMSample(
        name: "a mutating method that fails half way leaves the struct as it was",
        source: """
            struct S {
                var v = 1
                mutating func risky(_ d: Int) { v += 100; v = 10 / d }
            }
            func f() -> Int {
                var s = S()
                s.risky(5)
                s.risky(0)
                return s.v
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "a method called with an argument of the wrong type",
        source: """
            struct V { var x: Int; func plus(_ n: Int) -> Int { x + n } }
            func f(_ s: Any) -> Int {
                let v = V(x: 1)
                return v.plus(s as! Int)
            }
            f("no")
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "an overflow in a field set in place",
        source: """
            struct B { var n = 9223372036854775800 }
            func f() -> Int {
                var b = B()
                for _ in 0..<20 { b.n += 1 }
                return b.n
            }
            f()
            """,
        compiles: ["f"]
    ),
    VMSample(
        name: "an error inside a plain method, two calls down",
        source: """
            struct D {
                var d: Int
                func inner(_ x: Int) -> Int { x / d }
                func outer(_ x: Int) -> Int { inner(x) }
            }
            func f() -> Int {
                let v = D(d: 0)
                return v.outer(4)
            }
            f()
            """,
        compiles: ["f"]
    ),
]
