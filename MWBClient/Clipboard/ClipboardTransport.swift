import Foundation
import Network

/// Bridges callback I/O to Swift cancellation without leaving a suspended
/// continuation behind. Completion, timeout and cancellation share one lock.
final class ClipboardNetworkOperation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var timer: Task<Void, Never>?

    private func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    private func installTimer(_ timer: Task<Void, Never>) {
        lock.lock()
        let finished = result != nil
        if !finished { self.timer = timer }
        lock.unlock()
        if finished { timer.cancel() }
    }

    @discardableResult
    func finish(_ result: Result<Value, Error>) -> Bool {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return false
        }
        self.result = result
        let continuation = self.continuation
        let timer = self.timer
        self.continuation = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        continuation?.resume(with: result)
        return true
    }

    func run(
        timeout: TimeInterval,
        cancel: @escaping @Sendable () -> Void,
        begin: @escaping @Sendable (ClipboardNetworkOperation<Value>) -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard install(continuation) else { return }
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(timeout)) }
                    catch { return }
                    if self.finish(.failure(ClipboardChannel.ChannelError.timedOut)) {
                        cancel()
                    }
                }
                installTimer(timer)
                begin(self)
            }
        } onCancel: {
            if self.finish(.failure(CancellationError())) { cancel() }
        }
    }
}

/// One clipboard transfer owns one connection and fresh crypto state. The
/// timeout applies separately to each I/O operation, rather than the entire
/// file, matching PowerToys' 30-second Socket.ReceiveTimeout.
final class ClipboardTransport: Sendable {
    let id = UUID()
    let generation: UInt64
    private let connection: NWConnection
    private let timeout: TimeInterval

    init(_ connection: NWConnection, generation: UInt64, timeout: TimeInterval) {
        self.connection = connection
        self.generation = generation
        self.timeout = timeout
    }

    func cancel() { connection.cancel() }

    func start() async throws {
        try await ClipboardNetworkOperation<Void>().run(timeout: timeout, cancel: cancel) { operation in
            self.connection.stateUpdateHandler = { state in
                switch state {
                case .ready: operation.finish(.success(()))
                case .failed(let error): operation.finish(.failure(error))
                case .cancelled: operation.finish(.failure(ClipboardChannel.ChannelError.cancelled))
                default: break
                }
            }
            self.connection.start(queue: .global(qos: .userInitiated))
        }
    }

    func send(content: Data, isFinal: Bool = false) async throws {
        try await ClipboardNetworkOperation<Void>().run(timeout: timeout, cancel: cancel) { operation in
            self.connection.send(
                content: content,
                contentContext: isFinal ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error { operation.finish(.failure(error)) }
                    else { operation.finish(.success(())) }
                })
        }
    }

    func sendFinal(content: Data) async throws {
        try await send(content: content, isFinal: true)
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int, timeout: TimeInterval? = nil) async throws -> Data? {
        try await ClipboardNetworkOperation<Data?>().run(timeout: timeout ?? self.timeout, cancel: cancel) { operation in
            self.connection.receive(minimumIncompleteLength: minimumIncompleteLength, maximumLength: maximumLength) {
                data, _, isComplete, error in
                if let error { operation.finish(.failure(error)) }
                else if let data, !data.isEmpty { operation.finish(.success(data)) }
                else if isComplete { operation.finish(.success(nil)) }
                else { operation.finish(.success(data)) }
            }
        }
    }
}
