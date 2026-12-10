import Testing
@testable import IslandCore

@Suite("Sample ring") struct SampleRingTests {
    private func write(_ ring: SampleRing, _ samples: [Float]) -> Bool {
        samples.withUnsafeBufferPointer { ring.write($0) }
    }

    private func readAll(_ ring: SampleRing) -> [Float] {
        var out: [Float] = []
        ring.read(into: &out)
        return out
    }

    @Test func readsWhatWasWrittenInOrder() {
        let ring = SampleRing(capacity: 8)
        #expect(write(ring, [1, 2, 3]))
        #expect(write(ring, [4]))
        #expect(readAll(ring) == [1, 2, 3, 4])
        #expect(readAll(ring).isEmpty)
    }

    @Test func wrapsAroundTheEnd() {
        let ring = SampleRing(capacity: 4)
        #expect(write(ring, [1, 2, 3]))
        #expect(readAll(ring) == [1, 2, 3])
        #expect(write(ring, [4, 5, 6]))
        #expect(readAll(ring) == [4, 5, 6])
    }

    /// A full ring drops the new samples whole and keeps the ones not yet read, so a stalled reader loses the newest
    /// audio, never audio in the middle of what it reads.
    @Test func aWriteThatDoesNotFitIsDroppedAndCounted() {
        let ring = SampleRing(capacity: 4)
        #expect(write(ring, [1, 2, 3]))
        #expect(!write(ring, [4, 5]))
        #expect(ring.dropped == 2)
        #expect(write(ring, [4]))
        #expect(readAll(ring) == [1, 2, 3, 4])
    }

    @Test func discardForgetsWhatWasNotRead() {
        let ring = SampleRing(capacity: 4)
        #expect(write(ring, [1, 2]))
        ring.discard()
        #expect(readAll(ring).isEmpty)
        #expect(write(ring, [3, 4, 5, 6]))
        #expect(readAll(ring) == [3, 4, 5, 6])
    }
}
