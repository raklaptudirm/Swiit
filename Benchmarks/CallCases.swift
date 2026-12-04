import Swiit

// The cases that time calls: of functions written in Swift, of a host's types and functions, of
// nested functions and closures, and of the variables closures capture.

let callCases: [Case] = [
    Case(
        name: "fn: passed a 10k array, called 20k",
        source: """
            func first(_ xs: [Int]) -> Int { xs[0] }
            func run() -> Int {
                let xs = Array(0..<10_000)
                var t = 0
                for _ in 0..<20_000 { t += first(xs) }
                return t
            }
            run()
            """
    ),
    Case(
        name: "closure: empty, called 300k",
        source: """
            func run() -> Int {
                let f = { }
                for _ in 0..<300_000 { f() }
                return 0
            }
            run()
            """
    ),
    Case(
        name: "closure: reads a capture, called 300k",
        source: """
            func run() -> Int {
                let n = 5
                var t = 0
                let f = { n }
                for _ in 0..<300_000 { t += f() }
                return t
            }
            run()
            """
    ),
    Case(
        name: "captured: sum, 300k",
        source: """
            func run() -> Int {
                var t = 0
                let read = { t }
                for i in 0..<300_000 { t += i }
                return read()
            }
            run()
            """
    ),
    Case(
        name: "captured: while, 300k",
        source: """
            func run() -> Int {
                var i = 0
                var t = 0
                let read = { t + i }
                while i < 300_000 { t += i & 7; i += 1 }
                return read() - i
            }
            run()
            """
    ),
    Case(
        name: "captured: closure counter, 300k",
        source: """
            func run() -> Int {
                var n = 0
                let bump = { n += 1 }
                for _ in 0..<300_000 { bump() }
                return n
            }
            run()
            """
    ),
    Case(
        name: "nested: function, 200k",
        source: """
            func run() -> Int {
                func f(_ x: Int) -> Int { x + 1 }
                var t = 0
                for i in 0..<200_000 { t += f(i) }
                return t
            }
            run()
            """
    ),
    Case(
        name: "nested: struct, 200k",
        source: """
            func run() -> Int {
                struct P { var x: Int; func sum() -> Int { x + 1 } }
                var t = 0
                for i in 0..<200_000 { let p = P(x: i); t += p.sum() }
                return t
            }
            run()
            """
    ),
    Case(
        name: "nested: recursion, fib(22)",
        source: """
            func run() -> Int {
                func fib(_ n: Int) -> Int { n < 2 ? n : fib(n - 1) + fib(n - 2) }
                return fib(22)
            }
            run()
            """
    ),
    Case(
        name: "nested: declared per call, 50k",
        source: """
            func g(_ x: Int) -> Int {
                func h(_ y: Int) -> Int { y * 2 }
                return h(x) + 1
            }
            func run() -> Int { var t = 0; for i in 0..<50_000 { t += g(i) }; return t }
            run()
            """
    ),
    Case(
        name: "host: property, 100k",
        source: """
            func run() -> Int { let m = Meter.of(3); var n = 0; for _ in 0..<100_000 { n += m.value }; return n }
            run()
            """,
        registers: true
    ),
    Case(
        name: "host: method, 100k",
        source: """
            func run() -> Int { let m = Meter.of(3); var n = 0; for i in 0..<100_000 { n += m.scaled(by: i).value }; return n }
            run()
            """,
        registers: true
    ),
    Case(
        name: "host: static, 100k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<100_000 { n += Meter.of(i).value }; return n }
            run()
            """,
        registers: true
    ),
    Case(
        name: "host: initializer, 100k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<100_000 { n += Meter(value: i).value }; return n }
            run()
            """,
        registers: true
    ),
    Case(
        name: "host: function, 100k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<100_000 { n += meters(i, 1) }; return n }
            run()
            """,
        registers: true
    ),
    Case(
        name: "native: String.count, 100k",
        source: """
            func run() -> Int { let s = "hello, world"; var n = 0; for _ in 0..<100_000 { n += s.count }; return n }
            run()
            """
    ),
    Case(
        name: "native: String.isEmpty, 100k",
        source: """
            func run() -> Int { let s = "hello"; var n = 0; for _ in 0..<100_000 { if !s.isEmpty { n += 1 } }; return n }
            run()
            """
    ),
    Case(
        name: "native: Array.first, 100k",
        source: """
            func run() -> Int { let xs = [3, 1, 2]; var n = 0; for _ in 0..<100_000 { n += xs.first ?? 0 }; return n }
            run()
            """
    ),
    Case(
        name: "native: Array.max(), 100k",
        source: """
            func run() -> Int { let xs = [3, 1, 2]; var n = 0; for _ in 0..<100_000 { n += xs.max() ?? 0 }; return n }
            run()
            """
    ),
    Case(
        name: "native: String.hasPrefix, 100k",
        source: """
            func run() -> Int { let s = "hello"; var n = 0; for _ in 0..<100_000 { if s.hasPrefix("he") { n += 1 } }; return n }
            run()
            """
    ),
    Case(
        name: "native: Array.contains(x), 100k",
        source: """
            func run() -> Int { let xs = [3, 1, 2]; var n = 0; for i in 0..<100_000 { if xs.contains(i % 4) { n += 1 } }; return n }
            run()
            """
    ),
    Case(
        name: "native: max(a, b), 100k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<100_000 { n += max(i % 7, 3) }; return n }
            run()
            """
    ),
    Case(
        name: "native: Int(String), 100k",
        source: """
            func run() -> Int { var n = 0; for _ in 0..<100_000 { n += Int("42") ?? 0 }; return n }
            run()
            """
    ),
    Case(
        name: "native: String(Int), 100k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<100_000 { n += String(i).count }; return n }
            run()
            """
    ),
    Case(
        name: "native: Int.max, 100k",
        source: """
            func run() -> Int { var n = 0; for _ in 0..<100_000 { if Int.max > 0 { n += 1 } }; return n }
            run()
            """
    ),
    Case(
        name: "native: String.uppercased(), 100k",
        source: """
            func run() -> Int { let s = "hello"; var n = 0; for _ in 0..<100_000 { n += s.uppercased().count }; return n }
            run()
            """
    ),
    Case(
        name: "native: String.split, 100k",
        source: """
            func run() -> Int { let s = "a,b,c"; var n = 0; for _ in 0..<100_000 { n += s.split(separator: ",").count }; return n }
            run()
            """
    ),
    Case(
        name: "native: map { $0 * 2 }, 100k",
        source: """
            func run() -> Int { let xs = Array(0..<100_000); return xs.map { $0 * 2 }.count }
            run()
            """
    ),
    Case(
        name: "native: map { String($0) }, 100k",
        source: """
            func run() -> Int { let xs = Array(0..<100_000); return xs.map { String($0) }.count }
            run()
            """
    ),
    Case(
        name: "native: filter, 100k",
        source: """
            func run() -> Int { let xs = Array(0..<100_000); return xs.filter { $0 % 3 == 0 }.count }
            run()
            """
    ),
    Case(
        name: "native: reduce, 100k",
        source: """
            func run() -> Int { let xs = Array(0..<100_000); return xs.reduce(0) { $0 + $1 } }
            run()
            """
    ),
    Case(
        name: "native: sorted(by:), 20k",
        source: """
            func run() -> Int { let xs = (0..<20_000).map { ($0 * 7919) % 20_011 }; return xs.sorted { $0 > $1 }.count }
            run()
            """
    ),
    Case(
        name: "native: contains(where:), 100k",
        source: """
            func run() -> Int { let xs = Array(0..<100_000); return xs.contains { $0 == -1 } ? 1 : 0 }
            run()
            """
    ),
    Case(
        name: "closures, map/filter 200k",
        source: "(0..<200_000).map { $0 * 3 }.filter { $0 % 2 == 0 }.count"
    ),
    Case(
        name: "bridged calls, 100k",
        source: "var n = 0\nfor i in 0..<100_000 { n += String(i).count }\nn"
    ),
]
