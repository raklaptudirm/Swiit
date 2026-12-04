import Foundation

// What the loop checks as it goes: the stop request and the limits at each step.

extension Interpreter {
    /// `checkInterrupt` for the loop, which has the task and its run in hand.
    @inline(__always)
    func tick(_ stop: UnsafeMutablePointer<Int32>, _ run: RunState) throws {
        if hasPendingDeinits { runPendingDeinits() }
        if stop.pointee != 0 { throw Cancelled() }
        run.stepsUntilCheck -= 1
        if run.stepsUntilCheck <= 0 { try checkLimits() }
    }
}
