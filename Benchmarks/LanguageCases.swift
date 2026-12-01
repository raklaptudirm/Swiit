import Swiit

// The cases that time the language's own work: loops, collections, strings, structs and classes,
// functions called by name, top-level code, and what a host's observer adds.

let languageCases: [Case] = [
    Case(name: "top: sum, 300k", source: "var t = 0\nfor i in 0..<300_000 { t += i }\nt"),
    Case(
        name: "top: while, 300k",
        source: "var i = 0\nvar t = 0\nwhile i < 300_000 { t += i & 7; i += 1 }\nt"
    ),
    Case(
        name: "top: append, 200k",
        source: "var xs: [Int] = []\nfor i in 0..<200_000 { xs.append(i) }\nxs.count"
    ),
    Case(
        name: "col: build dict 100k",
        source: """
            func run() -> Int { var d: [Int: Int] = [:]; for i in 0..<100_000 { d[i] = i }; return d.count }
            run()
            """
    ),
    Case(
        name: "col: build Array(0..<300k)",
        source: "func run() -> Int { let xs = Array(0..<300_000); return xs.count }\nrun()"
    ),
    Case(
        name: "col: build by append 300k",
        source: """
            func run() -> Int { var xs: [Int] = []; for i in 0..<300_000 { xs.append(i) }; return xs.count }
            run()
            """
    ),
    Case(
        name: "col: build by map 300k",
        source: "func run() -> Int { let xs = (0..<300_000).map { $0 }; return xs.count }\nrun()"
    ),
    Case(
        name: "col: for x in xs, 300k",
        source: """
            func run() -> Int { let xs = Array(0..<300_000); var s = 0; for x in xs { s += x }; return s }
            run()
            """
    ),
    Case(
        name: "col: counts[k, default: 0] += 1, 200k",
        source: """
            func run() -> Int { var d: [Int: Int] = [:]; for i in 0..<200_000 { d[i % 1000, default: 0] += 1 }; return d.count }
            run()
            """
    ),
    Case(
        name: "col: xs += [i], 100k",
        source: """
            func run() -> Int { var xs: [Int] = []; for i in 0..<100_000 { xs += [i] }; return xs.count }
            run()
            """
    ),
    Case(
        name: "col: for (k, v) in d, 100k",
        source: """
            func run() -> Int { var d: [Int: Int] = [:]; for i in 0..<100_000 { d[i] = i }; var s = 0; for (k, v) in d { s += k + v }; return s }
            run()
            """
    ),
    Case(
        name: "col: sorted, 100k",
        source: """
            func run() -> Int { var xs: [Int] = []; for i in 0..<100_000 { xs.append((i * 7919) % 100_003) }; return xs.sorted().count }
            run()
            """
    ),
    Case(
        name: "col: joined, 50k",
        source: """
            func run() -> Int { let xs = Array(0..<50_000); return xs.map { String($0) }.joined(separator: ",").count }
            run()
            """
    ),
    Case(
        name: "col: map String, 50k",
        source: """
            func run() -> Int { let xs = Array(0..<50_000); return xs.map { String($0) }.count }
            run()
            """
    ),
    Case(
        name: "col: joined strings, 50k",
        source: """
            func run() -> Int { let xs = (0..<50_000).map { "a" }; return xs.joined(separator: ",").count }
            run()
            """
    ),
    Case(
        name: "col: String(i) in a loop, 50k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<50_000 { n += String(i).count }; return n }
            run()
            """
    ),
    Case(
        name: "col: Int.description in a loop, 50k",
        source: """
            func run() -> Int { var n = 0; for i in 0..<50_000 { n += i.description.count }; return n }
            run()
            """
    ),
    Case(
        name: "col: grid[i][j] += 1, 300x300",
        source: """
            func run() -> Int { var g = Array(repeating: Array(repeating: 0, count: 300), count: 300); for i in 0..<300 { for j in 0..<300 { g[i][j] += i + j } }; return g[299][299] }
            run()
            """
    ),
    Case(
        name: "col: xs[i] reads, 300k",
        source: """
            func run() -> Int { let xs = Array(0..<300_000); var s = 0; for i in 0..<300_000 { s += xs[i] }; return s }
            run()
            """
    ),
    Case(
        name: "fn: print, 100k",
        source: "func run() { for i in 0..<100_000 { print(i, \"x\") } }\nrun()"
    ),
    Case(
        name: "fn: struct field update, 200k",
        source: """
            struct P { var x = 0; var y = 0 }
            func run() -> Int { var p = P(); for _ in 1...200_000 { p.x += 1; p.y = p.x }; return p.y }
            run()
            """
    ),
    Case(
        name: "closed range loop in a function, 1M",
        source: "func f() -> Int { var s = 0; for i in 1...1_000_000 { s += i }; return s }\nf()"
    ),
    Case(
        name: "observed: loop in a function, 1.5M",
        source: """
            func run() -> Int { var s = 0; for i in 0..<1_500_000 { s += i % 7 }; return s }
            run()
            """,
        observed: true
    ),
    Case(
        name: "observed: fib(30), statements",
        source: """
            func fib(_ n: Int) -> Int { if n < 2 { return n }; return fib(n - 1) + fib(n - 2) }
            fib(30)
            """,
        observed: true
    ),
    Case(name: "loop, 1M additions", source: "var s = 0\nfor i in 0..<1_000_000 { s += i }\ns"),
    Case(
        name: "loop under a time limit",
        source: "var s = 0\nfor i in 0..<1_000_000 { s += i }\ns",
        limits: Interpreter.Limits(timeLimit: .seconds(60))
    ),
    Case(name: "while, 1M steps", source: "var i = 0\nwhile i < 1_000_000 { i += 1 }\ni"),
    Case(
        name: "recursion, fib(24)",
        source: "func fib(_ n: Int) -> Int { n < 2 ? n : fib(n - 1) + fib(n - 2) }\nfib(24)"
    ),
    Case(
        name: "recursion, fib(30), statements",
        source: """
            func fib(_ n: Int) -> Int { if n < 2 { return n }; return fib(n - 1) + fib(n - 2) }
            fib(30)
            """
    ),
    Case(
        name: "loop in a function, 1.5M",
        source: """
            func run() -> Int { var s = 0; for i in 0..<1_500_000 { s += i % 7 }; return s }
            run()
            """
    ),
    Case(
        name: "fn: list append, 200k",
        source: """
            func run() -> Int { var xs: [Int] = []; for i in 0..<200_000 { xs.append(i * 2) }; return xs.count }
            run()
            """
    ),
    Case(
        name: "fn: mutating method, 200k",
        source: """
            struct P { var x = 0; mutating func inc() { x += 1 } }
            func run() -> Int { var p = P(); for _ in 0..<200_000 { p.inc() }; return p.x }
            run()
            """
    ),
    Case(
        name: "fn: method with arguments, 200k",
        source: """
            struct A { var k = 3; func add(_ x: Int, _ y: Int) -> Int { if x > y { return x + k }; return y + k } }
            func run() -> Int { let a = A(); var s = 0; for i in 0..<200_000 { s += a.add(i, 5) }; return s }
            run()
            """
    ),
    Case(
        name: "fn: initializer, 100k",
        source: """
            struct V { var x: Int; var y: Int; init(x: Int, y: Int) { self.x = x; self.y = y * 2 } }
            func run() -> Int { var s = 0; for i in 0..<100_000 { let v = V(x: i, y: 1); s += v.x + v.y }; return s }
            run()
            """
    ),
    Case(
        name: "fn: initializer only, 100k",
        source: """
            struct V { var x: Int; var y: Int; init(x: Int, y: Int) { self.x = x; self.y = y * 2 } }
            func run() -> Int { var s = 0; for i in 0..<100_000 { let v = V(x: i, y: 1); s += i }; return s }
            run()
            """
    ),
    Case(
        name: "fn: empty initializer, 100k",
        source: """
            struct V { var x = 1; init() { } }
            func run() -> Int { var s = 0; for i in 0..<100_000 { let v = V(); s += i }; return s }
            run()
            """
    ),
    Case(
        name: "fn: class empty initializer, 100k",
        source: """
            class D { var x = 1; init() { } }
            func run() -> Int { var s = 0; for i in 0..<100_000 { let v = D(); s += i }; return s }
            run()
            """
    ),
    Case(
        name: "fn: class method, 100k",
        source: """
            class C { var n = 0; func bump(_ by: Int) -> Int { n += by; return n } }
            func run() -> Int { let c = C(); var s = 0; for i in 0..<100_000 { s += c.bump(i % 3) }; return s }
            run()
            """
    ),
    Case(
        name: "fn: dictionary, 100k",
        source: """
            func run() -> Int {
                var d: [Int: Int] = [:]
                for i in 0..<100_000 { d[i % 1000, default: 0] += i }
                return d.count
            }
            run()
            """
    ),
    Case(
        name: "fn: string building, 50k",
        source: """
            func run() -> Int { var t = ""; for i in 0..<50_000 { t += "\\(i)," }; return t.count }
            run()
            """
    ),
    Case(
        name: "fn: member read, 200k",
        source: """
            struct P { var x = 1; var y = 2 }
            func run() -> Int { let p = P(); var s = 0; for _ in 0..<200_000 { s += p.x + p.y }; return s }
            run()
            """
    ),
    Case(
        name: "fn: member write, 200k",
        source: """
            struct P { var x = 1 }
            func run() -> Int { var p = P(); for i in 0..<200_000 { p.x = i }; return p.x }
            run()
            """
    ),
    Case(
        name: "fn: constructor, 200k",
        source: """
            struct P { var x: Int; var y: Int }
            func run() -> Int { var s = 0; for i in 0..<200_000 { let p = P(x: i, y: 2); s += i }; return s }
            run()
            """
    ),
    Case(
        name: "fn: method call, 200k",
        source: """
            struct P { var x = 1; func g() -> Int { 3 } }
            func run() -> Int { let p = P(); var s = 0; for _ in 0..<200_000 { s += p.g() }; return s }
            run()
            """
    ),
    Case(
        name: "fn: method reading self, 200k",
        source: """
            struct P { var x: Int; var y: Int; func sum() -> Int { x + y } }
            func run() -> Int { let p = P(x: 1, y: 2); var t = 0; for _ in 0..<200_000 { t += p.sum() }; return t }
            run()
            """
    ),
    Case(
        name: "fn: class constructor, 100k",
        source: """
            class D { var a: Int; var b = 2; init(a: Int) { self.a = a } }
            func run() -> Int { var s = 0; for i in 0..<100_000 { let d = D(a: i); s += d.a + d.b }; return s }
            run()
            """
    ),
    Case(
        name: "fn: struct make and read, 200k",
        source: """
            struct P { var x: Int; var y: Int; func sum() -> Int { x + y } }
            func run() -> Int { var t = 0; for i in 0..<200_000 { let p = P(x: i, y: 1); t += p.sum() }; return t }
            run()
            """
    ),
    Case(
        name: "fn: map and filter, 200k",
        source: """
            func run(_ k: Int) -> Int { (0..<200_000).map { $0 * k }.filter { $0 % 2 == 0 }.count }
            run(3)
            """
    ),
    Case(
        name: "list append, 200k",
        source: "var xs: [Int] = []\nfor i in 0..<200_000 { xs.append(i * 2) }\nxs.reduce(0, +)"
    ),
    Case(
        name: "string building, 50k",
        source: #"var t = ""\#nfor i in 0..<50_000 { t += "\(i)," }\#nt.count"#
    ),
    Case(
        name: "mutating method, 200k",
        source: """
            struct P { var x = 0; mutating func inc() { x += 1 } }
            var p = P()
            for _ in 0..<200_000 { p.inc() }
            p.x
            """
    ),
    Case(
        name: "dictionary, 100k",
        source:
            "var d: [Int: Int] = [:]\nfor i in 0..<100_000 { d[i % 1000, default: 0] += i }\nd.count"
    ),
]
