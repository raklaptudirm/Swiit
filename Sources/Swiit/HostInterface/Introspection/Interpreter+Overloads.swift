import Foundation
import SwiftSyntax
import Synchronization

// Choosing among the overloads of a function.

extension Interpreter {
    func overload<Candidate: Symbol.Callable>(
        among candidates: [Candidate],
        arguments: [TypeExpression.Tuple.Element]
    ) throws(Diagnostic) -> Candidate {
        guard !candidates.isEmpty else {
            throw Diagnostic(kind: .type, message: "there is nothing to call")
        }
        let checker = TypeChecker(interpreter: self)
        func penalty(_ candidate: Candidate) -> Int? {
            let parameters = candidate.signature.parameters
            var cost = 0
            var next = 0
            var given: Set<String> = []
            // The candidate's type parameters, bound as the arguments show what they are.
            var bindings: [String: TypeExpression] = [:]
            for argument in arguments {
                // The parameter this argument is for: by label, else the next without one.
                guard
                    let index = parameters[next...]
                        .firstIndex(where: { $0.label == argument.label })
                        ?? parameters.firstIndex(where: {
                            $0.arity == .variadic && $0.label == argument.label
                        })
                else { return nil }
                let parameter = parameters[index]
                guard let actual = byName(argument.type), let written = byName(parameter.type)
                else { return nil }
                checker.unify(written, actual, &bindings)
                let expected = checker.substitute(written, bindings, unbound: .kept)
                guard checker.fits(actual, expected) else { return nil }
                // A parameter that takes any value is a worse match than one of the argument's type.
                let takesAny: Bool =
                    if case .parameter = expected { true } else { expected == .any }
                if takesAny { cost += 1 }
                given.insert(parameter.name)
                next = parameter.arity == .variadic ? index : index + 1
            }
            // What is left out must have a default.
            for parameter in parameters
            where !given.contains(parameter.name) && parameter.arity == .required { return nil }
            return cost
        }
        let fitting = candidates.compactMap { candidate in
            penalty(candidate).map { (candidate, $0) }
        }
        guard let best = fitting.map(\.1).min() else {
            let shown = arguments.map { ($0.label.map { "\($0): " } ?? "") + $0.type.description }
                .joined(separator: ", ")
            throw Diagnostic(
                kind: .type,
                message: "\(candidates[0].name): no overload accepts (\(shown))"
            )
        }
        let winners = fitting.filter { $0.1 == best }
        guard winners.count == 1 else {
            throw Diagnostic(
                kind: .type,
                message: "\(candidates[0].name): ambiguous call; \(winners.count) overloads match"
            )
        }
        return winners[0].0
    }
}
