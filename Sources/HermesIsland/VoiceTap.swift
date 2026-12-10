import AVFoundation
import IslandCore
import Synchronization

/// Measures a live audio stream in 10 ms hops on the audio thread and hands them to the main thread, for the bar's
/// waves and the talk island. The audio thread takes no lock, allocates nothing and calls no Objective-C: it
/// filters, writes one slot of a fixed ring, and publishes the new count with a single atomic store. The main thread
/// reads the slots it has not seen.
///
/// The microphone feeds it every hardware buffer, about every 10 ms, from its input unit's callback. A player's output
/// tap feeds it whatever chunks that tap gets.
final class VoiceTap: @unchecked Sendable {
    struct Slot {
        var time = 0.0
        var hop = VoiceHop.silence
    }

    private static let capacity = 512

    private let ring = UnsafeMutablePointer<Slot>.allocate(capacity: capacity)
    /// Touched only by whatever thread feeds the tap, one at a time.
    private let analyzer = UnsafeMutablePointer<VoiceAnalyzer?>.allocate(capacity: 1)
    private let written = Atomic<Int>(0)

    /// How long the bar holds a hop before showing it, so a hop that is a little late still shows on time: a bit more
    /// than the longest one is late. The microphone's hops are at most about 11 ms late and a tap's as late as its chunk.
    let latency: Double

    init(latency: Double) {
        self.latency = latency
        ring.initialize(repeating: Slot(), count: Self.capacity)
        analyzer.initialize(to: nil)
    }

    deinit {
        analyzer.deinitialize(count: 1)
        analyzer.deallocate()
        ring.deallocate()
    }

    // MARK: Main thread

    /// How many hops have been written, for a reader to start after.
    var head: Int { written.load(ordering: .acquiring) }

    /// Calls `body` with the time and the hop of each hop after `cursor` that is at or before `limit`, oldest first, in
    /// the clock `now` reads, and moves `cursor` past them. A reader that falls more than the ring behind skips ahead.
    func read(from cursor: inout Int, until limit: Double, _ body: (Double, VoiceHop) -> Void) {
        while true {
            let end = head
            if end - cursor > Self.capacity - 16 { cursor = end - (Self.capacity - 16) }
            guard cursor < end else { return }
            let slot = ring[cursor % Self.capacity]
            // The producer rewrites this slot only once `capacity` more hops are written. If that many were not by now,
            // none were while it was copied, so the copy is whole. Otherwise the reader was stalled long enough to be
            // lapped: skip ahead and read again.
            guard head - cursor < Self.capacity else { continue }
            if slot.time > limit { return }
            body(slot.time, slot.hop)
            cursor += 1
        }
    }

    /// The seconds of the host clock the hops are stamped in.
    static var now: Double { seconds(forHostTime: mach_absolute_time()) }

    /// What `AVAudioTime.seconds(forHostTime:)` returns, worked out without Objective-C, so the audio thread can call it.
    static func seconds(forHostTime hostTime: UInt64) -> Double { Double(hostTime) * secondsPerTick }

    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    // MARK: Audio thread

    /// One hardware buffer of the microphone, already mixed to one channel, whose first frame was heard at `hostTime`.
    /// Called on the real-time audio thread.
    func input(_ samples: UnsafeBufferPointer<Float>, rate: Double, hostTime: UInt64) {
        guard !samples.isEmpty else { return }
        feed(samples, rate: rate, start: Self.seconds(forHostTime: hostTime))
    }

    /// The tap block for a player's output. Formed here, not in a main-actor method, because a closure formed there is
    /// inferred main-actor and traps on the audio thread.
    func outputTapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, when in tapOutput(buffer, at: when) }
    }

    /// Feeds a player's output.
    func tapOutput(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let start = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : Self.now - Double(buffer.frameLength) / buffer.format.sampleRate
        feed(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)), rate: buffer.format.sampleRate, start: start)
    }

    private func feed(_ samples: UnsafeBufferPointer<Float>, rate: Double, start: Double) {
        if analyzer.pointee?.sampleRate != rate { analyzer.pointee = VoiceAnalyzer(sampleRate: rate) }
        var count = written.load(ordering: .relaxed)
        analyzer.pointee?.process(samples) { hop, end in
            ring[count % Self.capacity] = Slot(time: start + Double(end) / rate, hop: hop)
            count += 1
            written.store(count, ordering: .releasing)
        }
    }
}
