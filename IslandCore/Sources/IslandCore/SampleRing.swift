import Synchronization

/// A fixed ring of samples with one writer and one reader that take no lock: the microphone's audio thread writes, and
/// whoever reads the capture takes them later, one reader at a time. Writing allocates nothing and never waits, so it is
/// safe on a real-time thread. When the reader falls a whole ring behind, a write that does not fit is dropped and
/// counted rather than overwriting samples not yet read.
public final class SampleRing: @unchecked Sendable {
    public let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    /// Samples written and read since the ring was made. Only the writer stores `written`, only the reader `read`.
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    private let droppedCount = Atomic<Int>(0)

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    /// Samples written and dropped because the ring was full.
    public var dropped: Int { droppedCount.load(ordering: .relaxed) }

    // MARK: Writer

    /// Appends `samples`, or drops all of them when they do not fit. True when written.
    @discardableResult public func write(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard let source = samples.baseAddress, !samples.isEmpty else { return true }
        let end = written.load(ordering: .relaxed)
        guard capacity - (end - read.load(ordering: .acquiring)) >= samples.count else {
            droppedCount.add(samples.count, ordering: .relaxed)
            return false
        }
        let start = end % capacity
        let first = min(samples.count, capacity - start)
        (storage + start).update(from: source, count: first)
        if first < samples.count { storage.update(from: source + first, count: samples.count - first) }
        written.store(end + samples.count, ordering: .releasing)
        return true
    }

    // MARK: Reader

    /// Appends everything written and not yet read to `out`, oldest first.
    public func read(into out: inout [Float]) {
        let end = written.load(ordering: .acquiring)
        let begin = read.load(ordering: .relaxed)
        guard end > begin else { return }
        let count = end - begin
        let start = begin % capacity
        let first = min(count, capacity - start)
        out.append(contentsOf: UnsafeBufferPointer(start: storage + start, count: first))
        if first < count { out.append(contentsOf: UnsafeBufferPointer(start: storage, count: count - first)) }
        read.store(end, ordering: .releasing)
    }

    /// Forgets everything written so far.
    public func discard() {
        read.store(written.load(ordering: .acquiring), ordering: .releasing)
    }
}
