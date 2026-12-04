import Foundation
import SwiftSyntax
import Synchronization

// Reading a script's globals and members, making its values and calling its functions.

extension Interpreter {
    /// A global of the script: what `name` is bound to, if anything. Setting one makes it a
    /// constant for scripts to read.
    public subscript(name: String) -> Value? {
        get { inCurrentTask { lookup(name)?.value } }
        set {
            inCurrentTask {
                guard let newValue else {
                    scopes[1].bindings[name] = nil
                    return
                }
                scopes[1].bindings[name] = Binding(value: newValue, mutable: false)
            }
        }
    }

    /// A member of a value as a script reads it: `value(of: "columns", in: type)` is
    /// `Type.columns`.
    public func value(forMember member: String, of value: Value) throws(Diagnostic) -> Value {
        do {
            return try inRun { try self.member(member, of: value) }
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// Makes a value of a type by calling its initializer with `arguments`, as `call` does for a type's
    /// name, but by reference. A host uses it to build a struct or class a program declares, with the
    /// declaration's defaults and checks, or a Swift type such as `Int` or a registered `FileSize`. It throws
    /// for a reference that names no such type: one from another interpreter, one declared again since, or a
    /// Swift type that is not registered.
    public func make(
        _ type: TypeRef,
        arguments: [(label: String?, value: Value)] = []
    ) throws(Diagnostic) -> Value {
        let current = inCurrentTask {
            switch type.kind {
            case .declared: isCurrent(type)
            case .native: bridgedInitializers(of: type.name) != nil
            }
        }
        guard current else {
            throw Diagnostic(
                kind: .type,
                message: "\(type.name) is not a type this program or the host provides"
            )
        }
        return try call(type.name, arguments: arguments)
    }

    /// Calls a function by name, or a method of `receiver`, as a script's call with these arguments would.
    /// The labels and the values choose the overload, and an omitted argument takes its default. With no
    /// receiver the name may be a type's, which calls its initializers (`Point(x: 1)`, `Int("5")`).
    ///
    /// From a host function the call runs in the calling script's task. From outside it runs as the main
    /// task and counts as a run of its own: its steps, output and time are counted from the call, and a stop
    /// requested earlier does not end it.
    @discardableResult
    public func call(
        _ name: String,
        on receiver: Value? = nil,
        arguments: [(label: String?, value: Value)] = []
    ) throws(Diagnostic) -> Value {
        let written = arguments.map { Argument(label: $0.label, value: .literal($0.value)) }
        // Outside a run, the call is one: it starts with the steps, the time and the stop of a
        // run of its own.
        do {
            return try inRun { () throws -> Value in
                // Checked as a script's call is, which chooses the overload: Swift's method of the
                // name before what the prelude adds for sequences, where it takes these arguments.
                let callee: Expr = receiver.map { .member(.literal($0), name) } ?? .variable(name)
                let checked = try TypeChecker(interpreter: self)
                    .check(Program(statements: [.expression(.call(callee, written))]))
                guard case .expression(let call)? = checked.statements.first else {
                    preconditionFailure("a call is checked as the expression it is")
                }
                return try self.evaluate(call)
            }
        } catch {
            throw Diagnostic.of(error)
        }
    }

    /// Runs `body` as the task that is running now, or as the main one when no script is.
    func inCurrentTask<T>(_ body: () throws -> T) rethrows -> T {
        lock.isHeldByCurrentThread ? try body() : try withMainTask(body)
    }
}
