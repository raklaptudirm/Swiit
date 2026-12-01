import Foundation
import Swiit

// How long Swiit takes on small programs that each stress one part of it: run with
// `swift run -c release swiit-benchmarks`, and compare before and after a change. Each case runs
// in a new interpreter, and the best of the runs is shown, which is the least disturbed by the
// machine.

struct Case {
    let name: String
    let source: String
    var limits = Interpreter.Limits()
    /// The host is told each statement as it finishes, as a shell's is.
    var observed = false
    /// The host registers `Meter` and `meters`, which the `host:` cases call.
    var registers = false
}

/// A host's own value type, registered through `BridgedType`, whose members the `host:` cases call.
struct Meter: Hashable, Sendable, BridgedValue {
    var value: Int

    func scaled(by factor: Int) -> Meter { Meter(value: value * factor) }

    static func of(_ value: Int) -> Meter { Meter(value: value) }
}

/// Registers `Meter`, and `meters(_:)`, a host function of two arguments.
func register(on swiit: Interpreter) {
    swiit.register(
        BridgedType<Meter>()
            .property("value", \.value)
            .method("scaled", labels: ["by"], Meter.scaled(by:))
            .static("of", labels: [nil], Meter.of)
            .initializer(labels: ["value"]) { (value: Int) in Meter(value: value) }
    )
    swiit.register("meters", labels: [nil, nil]) { (a: Int, b: Int) in a * 100 + b }
}

let cases = languageCases + callCases

let runs = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 5
let filter = CommandLine.arguments.dropFirst(2).first

// safe: touched by the one thread that runs the benchmark
final class StatusBox: @unchecked Sendable { var count = 0 }

func interpreter(
    _ limits: Interpreter.Limits,
    observed: Bool = false,
    registers: Bool = false
) -> Interpreter {
    let discard = OutputSink({ _ in true })
    var host = Interpreter.Host(output: discard, error: discard)
    if observed {
        let box = StatusBox()
        host.didFinishStatement = { value, caught in
            box.count += (value == nil ? 0 : 1) + (caught ? 1 : 0)
        }
    }
    let swiit = Interpreter(host: host, limits: limits)
    if registers { register(on: swiit) }
    return swiit
}

func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

let clock = ContinuousClock()
let startup = clock.measure { _ = try? interpreter(Interpreter.Limits()).evaluate("1") }
print(String(format: "%-28@ %9.2f ms", "startup, then 1" as NSString, milliseconds(startup)))

for benchmark in cases where filter.map({ benchmark.name.contains($0) }) ?? true {
    var best = Duration.seconds(Int64.max)
    var result = ""
    for _ in 0..<runs {
        let swiit = interpreter(
            benchmark.limits,
            observed: benchmark.observed,
            registers: benchmark.registers
        )
        let time = clock.measure {
            do { result = "\(try swiit.evaluate(benchmark.source))" } catch { result = "\(error)" }
        }
        best = min(best, time)
    }
    print(
        String(
            format: "%-28@ %9.2f ms   %@",
            benchmark.name as NSString,
            milliseconds(best),
            result as NSString
        )
    )
}
