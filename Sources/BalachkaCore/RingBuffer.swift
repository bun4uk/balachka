import Synchronization

/// A lock-free single-producer / single-consumer FIFO of audio samples.
///
/// The producer is the real-time audio callback, so `write` never locks, allocates or blocks; when the
/// consumer falls behind, new samples are dropped and counted in `overruns`.
public final class RingBuffer: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let mask: Int
    public let capacity: Int

    // Monotonic sample counters: `written` is only stored by the producer, `consumed` only by the consumer.
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    public init(minimumCapacity: Int) {
        var size = 1024
        while size < minimumCapacity { size <<= 1 }
        capacity = size
        mask = size - 1
        storage = .allocate(capacity: size)
        storage.initialize(repeating: 0, count: size)
    }

    deinit {
        storage.deallocate()
    }

    /// Samples dropped because the buffer was full.
    public var overruns: Int { dropped.load(ordering: .relaxed) }

    public var availableToRead: Int {
        written.load(ordering: .acquiring) - consumed.load(ordering: .relaxed)
    }

    /// Producer side. Returns how many samples were stored.
    @discardableResult
    public func write(_ source: UnsafePointer<Float>, count: Int) -> Int {
        let head = written.load(ordering: .relaxed)
        let free = capacity - (head - consumed.load(ordering: .acquiring))
        let n = min(count, free)
        if n < count { dropped.add(count - n, ordering: .relaxed) }
        guard n > 0 else { return 0 }

        let start = head & mask
        let first = min(n, capacity - start)
        (storage + start).update(from: source, count: first)
        if first < n { storage.update(from: source + first, count: n - first) }
        written.store(head + n, ordering: .releasing)
        return n
    }

    /// Consumer side. Returns how many samples were copied to `destination`.
    public func read(into destination: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
        let tail = consumed.load(ordering: .relaxed)
        let n = min(maxCount, written.load(ordering: .acquiring) - tail)
        guard n > 0 else { return 0 }

        let start = tail & mask
        let first = min(n, capacity - start)
        destination.update(from: storage + start, count: first)
        if first < n { (destination + first).update(from: storage, count: n - first) }
        consumed.store(tail + n, ordering: .releasing)
        return n
    }

    /// How many samples have been stored since the buffer was created: the producer's position.
    public var totalWritten: Int { written.load(ordering: .acquiring) }

    /// Consumer side: throws away everything before `position` (a value of `totalWritten`).
    public func skip(to position: Int) {
        let tail = consumed.load(ordering: .relaxed)
        let target = min(max(position, tail), written.load(ordering: .acquiring))
        if target != tail { consumed.store(target, ordering: .releasing) }
    }
}
