import Foundation

/// How a function body runs: on the tree evaluator, or compiled to `Code` and run by the VM where the
/// compiler handles it (`Docs/vm.md`). Both run the same checked program and give the same results.
enum Engine: Sendable {
    case tree
    case vm

    /// The engine a new interpreter starts with: the VM. Building with `-Xswiftc -DSWIIT_TREE_ENGINE`
    /// makes it the tree evaluator, which runs the test suites as the reference.
    static var initial: Engine {
        #if SWIIT_TREE_ENGINE
        .tree
        #else
        .vm
        #endif
    }
}

/// What the VM made of a function body, kept with the function.
enum VMCode {
    case untried
    case code(Code)
    /// It stays on the tree evaluator, for this reason.
    case unsupported(String)
}

extension Function {
    /// An initializer, which the checker names with its type's (`Point.init`).
    var isInitializer: Bool { name == "init" || name?.hasSuffix(".init") == true }

    /// Whether the compiler may take this body: a function or method, or a closure with what it
    /// captured, whose parameters are taken as they come.
    var isCompilable: Bool {
        guard case .swiit(let program) = body else { return false }
        return program.frameSize != nil
    }
}

extension Interpreter {
    /// The code the VM runs for `function`, compiled the first time it is asked for; nil when the
    /// function stays on the tree evaluator.
    @inline(__always)
    func compiled(_ function: Function) -> Code? {
        switch function.vmCode {
        case .code(let code): return code
        case .unsupported: return nil
        case .untried: return compileFirst(function)
        }
    }

    /// `compiled` the first time: the function is compiled, or marked as one the tree evaluator runs.
    @inline(never)
    private func compileFirst(_ function: Function) -> Code? {
        switch function.vmCode {
        case .code(let code): return code
        case .unsupported: return nil
        case .untried:
            switch CodeCompiler.compile(function, bridged: bridged) {
            case .success(let code):
                function.vmCode = .code(code)
                return code
            case .failure(let unsupported):
                function.vmCode = .unsupported(unsupported.reason)
                guard case .swiit = function.body else { return nil }
                vmFallbacks.append("\(function.name ?? "a closure"): \(unsupported.reason)")
                return nil
            }
        }
    }
}
