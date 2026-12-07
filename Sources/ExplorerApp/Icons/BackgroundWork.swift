import Foundation
import Synchronization

/// Runs blocking reads (a file's attributes, Finder's tag list, a Spotlight record) on threads of their
/// own and hands the result back to the caller.
///
/// Not a detached task: a read that hangs on a dead volume then occupies one of this queue's threads, not
/// one of the few threads all Swift tasks share. The work is a `@Sendable` closure, so it never carries the
/// main actor with it.
nonisolated enum BackgroundWork {
    private static let queue = DispatchQueue(label: "com.ferree.explorer.reads", qos: .userInitiated, attributes: .concurrent)

    static func run<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    /// The same for work that takes many steps: it is handed a flag that is set when the task that asked
    /// is cancelled, and should stop when it sees it.
    static func run<Result: Sendable>(stoppable work: @escaping @Sendable (CancellationFlag) -> Result) async -> Result {
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await run { work(flag) }
        } onCancel: {
            flag.set()
        }
    }
}

/// Set when the task that asked for some work was cancelled; the work looks at it between its steps.
nonisolated final class CancellationFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    var isSet: Bool { flag.load(ordering: .relaxed) }

    func set() { flag.store(true, ordering: .relaxed) }
}
