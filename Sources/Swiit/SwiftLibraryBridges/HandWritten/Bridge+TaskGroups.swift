import Foundation

// Swift's task groups, bridged by hand like `Task`: each child is a task of
// the interpreter's, and the group gives their results in the order they end.

/// A task group's state: the children's results as they end, and how many are still going.
final class TaskGroupBox: @unchecked Sendable {  // safe: every access holds its own lock
    // safe: an interpreter is touched only holding its lock
    nonisolated(unsafe) let interpreter: Interpreter
    let isThrowing: Bool
    private let condition = NSCondition()
    private var finished: [Result<Value, any Error>] = []
    private var pending = 0
    private var handles: [ScriptTask] = []
    var isCancelled = false

    init(_ interpreter: Interpreter, isThrowing: Bool) {
        self.interpreter = interpreter
        self.isThrowing = isThrowing
    }

    var isEmpty: Bool {
        condition.lock()
        defer { condition.unlock() }
        return pending == 0 && finished.isEmpty
    }

    /// Starts `operation` as a child of the task adding it.
    func add(_ operation: Value) throws {
        condition.lock()
        pending += 1
        condition.unlock()
        let interpreter = interpreter
        do {
            let handle = try interpreter.startTask(
                host: interpreter.host.makeTaskState(),
                structured: false
            ) {
                [self] in
                let result = Result { try interpreter.callValue(operation, with: []) }
                condition.lock()
                finished.append(result)
                condition.broadcast()
                condition.unlock()
                return .nothing
            }
            handles.append(handle)
        } catch {
            condition.lock()
            pending -= 1
            condition.unlock()
            throw error
        }
        if isCancelled { handles.last?.cancel() }
    }

    /// The next child's result, in the order they end; nil when none is left.
    func next() throws -> Value? {
        let cancellation = interpreter.task.cancellation
        let outcome: Result<Value, any Error>? = interpreter.suspend(wake: { [self] in
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }) { [self] in
            condition.lock()
            defer { condition.unlock() }
            while finished.isEmpty && pending > 0 && !cancellation.isSet { condition.wait() }
            guard !finished.isEmpty else { return nil }
            pending -= 1
            return finished.removeFirst()
        }
        guard let outcome else {
            if cancellation.isSet { throw Cancelled() }
            return nil
        }
        let value = try outcome.get()
        return value == .nothing ? Value.nothing : value
    }

    func cancelAll() {
        isCancelled = true
        handles.forEach { $0.cancel() }
    }

    /// Waits for every child, giving the first error one threw.
    func waitForAll() throws {
        var failure: (any Error)?
        while true {
            do {
                guard try next() != nil || !isEmpty else { break }
            } catch {
                failure = failure ?? error
                if error is Cancelled { break }
            }
        }
        if let failure { throw failure }
    }
}

extension Bridge {
    private static func group(_ value: Value) throws -> TaskGroupBox {
        try SwiftValue.unbox(TaskGroupBox.self, value)
    }

    private static func groupType(_ name: String, isThrowing: Bool) -> ImplementedType {
        let element = TypeExpression.parameter("ChildTaskResult")
        var type = ImplementedType(
            name: name,
            members: [
                .method(
                    "addTask",
                    summary: "Starts the operation as a child task of the group.",
                    parameters: [
                        Symbol.Parameter(
                            label: "operation",
                            name: "operation",
                            type: .function(
                                parameters: [],
                                returns: element,
                                isThrowing: isThrowing,
                                isAsync: true
                            )
                        )
                    ]
                ) { receiver, arguments in
                    try group(receiver).add(arguments[0])
                    return .nothing
                },
                .method(
                    "next",
                    summary: "The result of the next child to end, or nil when none is left.",
                    returns: .optional(element),
                    isThrowing: isThrowing,
                    isAsync: true
                ) { receiver, _ in
                    try group(receiver).next() ?? .nothing
                },
                .method(
                    "waitForAll",
                    summary: "Waits for every child.",
                    isThrowing: isThrowing,
                    isAsync: true
                ) { receiver, _ in
                    try group(receiver).waitForAll()
                    return .nothing
                },
                .method("cancelAll", summary: "Asks every child to stop.") { receiver, _ in
                    try group(receiver).cancelAll()
                    return .nothing
                },
                .property("isEmpty", summary: "Whether no child is left.", type: .bool) {
                    .bool(try group($0).isEmpty)
                },
                .property(
                    "isCancelled",
                    summary: "Whether the group was asked to stop.",
                    type: .bool
                ) {
                    .bool(try group($0).isCancelled)
                },
            ]
        )
        type.genericParameters = [Symbol.GenericParameter(name: "ChildTaskResult")]
        type.members.append(.associatedType("Element", binding: element))
        return type
    }

    static let taskGroupTypes: [ImplementedType] = [
        groupType("TaskGroup", isThrowing: false), groupType("ThrowingTaskGroup", isThrowing: true),
    ]

    /// `withTaskGroup(of: Int.self) { group in … }`: the body runs with a group, and the group's
    /// children are waited for when it ends (or cancelled, if it threw).
    static func taskGroupFunction(_ name: String, isThrowing: Bool) -> Function {
        let typeName = isThrowing ? "ThrowingTaskGroup" : "TaskGroup"
        return Function(
            name: name,
            parameters: [
                Parameter(
                    label: "of",
                    name: "childType",
                    type: .metatype(.parameter("ChildTaskResult"))
                ),
                Parameter(
                    label: nil,
                    name: "body",
                    type: .function(
                        parameters: [.named(typeName, [.parameter("ChildTaskResult")])],
                        returns: .parameter("Result"),
                        isThrowing: isThrowing,
                        isAsync: true
                    )
                ),
            ],
            returnType: .parameter("Result"),
            body: .native { interpreter, _, arguments in
                let box = TaskGroupBox(interpreter, isThrowing: isThrowing)
                let value = SwiftValue.make(box, as: typeName)
                do {
                    let result = try interpreter.callValue(arguments[1], with: [value])
                    try box.waitForAll()
                    return result
                } catch {
                    box.cancelAll()
                    try? box.waitForAll()
                    throw error
                }
            },
            documentation: Documentation(
                summary:
                    "Runs the body with a group of child tasks, waiting for them when it ends.",
                parameters: [:]
            ),
            isThrowing: isThrowing,
            effect: .async,
            generics: [
                Symbol.GenericParameter(name: "ChildTaskResult"),
                Symbol.GenericParameter(name: "Result"),
            ]
        )
    }
}
