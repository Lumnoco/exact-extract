import Foundation

/// Fans one value stream out to any number of `AsyncStream` consumers.
///
/// The generic sibling of ``ByteStreamBroadcaster``. That one stays separate and
/// concrete because it is called synchronously from a CoreBluetooth delegate on
/// the radio's hot path, where the ordering guarantee is spelled out in its own
/// comment; this one carries app-level events, where a generic is simply less
/// code to get wrong.
///
/// Lock-guarded rather than an actor for the same reason: `publish` must be
/// callable from a synchronous context, and routing it through a `Task` would
/// let two events published in order arrive out of order.
public final class EventBroadcaster<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private let bufferLimit: Int

    /// - Parameter bufferLimit: how many events a stalled consumer may fall
    ///   behind by before the oldest are dropped.
    public init(bufferLimit: Int = 128) {
        self.bufferLimit = bufferLimit
    }

    /// A new independent stream of everything published from now on.
    public func stream() -> AsyncStream<Element> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Element>.makeStream(
            bufferingPolicy: .bufferingNewest(bufferLimit))
        lock.withLock { continuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Deliver `element` to every live consumer.
    public func publish(_ element: Element) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets {
            continuation.yield(element)
        }
    }

    /// End every stream. Consumers see their `for await` loop finish.
    public func finish() {
        let targets = lock.withLock {
            let values = Array(continuations.values)
            continuations.removeAll()
            return values
        }
        for continuation in targets {
            continuation.finish()
        }
    }

    /// Number of live consumers. Exposed for tests.
    public var consumerCount: Int {
        lock.withLock { continuations.count }
    }

    private func remove(_ id: UUID) {
        _ = lock.withLock { continuations.removeValue(forKey: id) }
    }
}
