import Foundation

/// Awaiting an actor method alone does not serialize operations across its
/// suspension points. Chain complete transitions so a stop finishes before
/// the next start, including transitions submitted during an await.
@MainActor
final class SubsystemLifecycle {
    private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue(_ operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task {
            await previous?.value
            await operation()
        }
        tail = task
        return task
    }
}
