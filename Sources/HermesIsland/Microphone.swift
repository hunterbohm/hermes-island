import AudioToolbox
import AVFoundation
import CoreAudio
import IslandCore
import os
import Synchronization

/// The single owner of the input device. Audio lives in memory only. The input unit starts and stops on its own
/// queue, because a start can block for hundreds of milliseconds and the key tap shares the main thread.
@MainActor final class Microphone {
    private let sink = SampleSink()
    private var device: InputDevice
    private var capturing = false
    private var generation = 0
    /// The capture whose stuck device was already replaced once, so a second stall ends it instead.
    private var replacedFor: Int?
    /// Replaced devices, kept so freeing one never races a CoreAudio call that has not returned. Only a stall adds one.
    private var stuck: [InputDevice] = []
    private var startedAt = Instant.now
    private let log = Logger(subsystem: "dev.hermes-island.app", category: "microphone")
    /// A start that failed after `start(from:)` returned.
    var onFailure: ((any Error) -> Void)?
    /// Where this capture records from, when it starts and again when a device change moves it.
    var onSource: ((MicrophoneSource) -> Void)?

    /// The voice in 10 ms hops, for the bar's waves and the talk island.
    var voice: VoiceTap { sink.voice }

    /// The capture in progress, for previews while the key is held.
    var audio: any LiveAudio { sink }

    /// When the first sample of the capture in progress was recorded.
    var firstAudio: Instant? { sink.firstAudio }

    init() { device = InputDevice(feeding: sink) }

    static var accessDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    /// Posted when the user allows the microphone, so the input can be readied before the first talk.
    nonisolated static let accessGranted = Notification.Name("dev.hermes-island.app.microphoneAccessGranted")

    /// Asks at launch, so the first talk is not spent on the permission prompt.
    static func requestAccessIfNeeded() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        Task {
            if await AVCaptureDevice.requestAccess(for: .audio) { NotificationCenter.default.post(name: accessGranted, object: nil) }
        }
    }

    /// Readies the device `choice` records from, so the next start only starts it. Each stop readies it again.
    func prepare(_ choice: MicrophoneChoice) { device.prepare(choice) }

    /// Throws without permission. A missing input device or a CoreAudio error arrives later, through `onFailure`.
    func start(from choice: MicrophoneChoice) throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            Self.requestAccessIfNeeded()
            throw IslandError("Allow microphone access, then talk again.")
        default:
            throw IslandError("Microphone access is off. Turn on Hermes Island in System Settings > Privacy & Security > Microphone.")
        }
        if capturing { cancel() }
        generation += 1
        let current = generation
        capturing = true
        startedAt = .now
        sink.open()
        startDevice(from: choice, generation: current)
    }

    /// A start the device's queue has not begun by then is behind a call into CoreAudio that never returns.
    private static let stallLimit = 1.0

    private func startDevice(from choice: MicrophoneChoice, generation current: Int) {
        device.start(from: choice, generation: current, failed: { error in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.startFailed(error, generation: current) }
            }
        }, selected: { source in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.selected(source, generation: current) }
            }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallLimit) { [weak self] in
            MainActor.assumeIsolated { self?.checkStall(from: choice, generation: current) }
        }
    }

    /// After a headset's route change, a call into CoreAudio can spin and never return, and every later start waits
    /// behind it on the device's queue. A fresh process reads the same microphone fine, so the capture moves to a fresh
    /// device and unit, and the stuck one is left to finish on its own.
    private func checkStall(from choice: MicrophoneChoice, generation checked: Int) {
        guard capturing, checked == generation, device.abandon(unlessBegun: checked) else { return }
        stuck.append(device)
        device = InputDevice(feeding: sink)
        guard replacedFor != checked else {
            log.error("microphone still stuck after replacing it")
            return startFailed(IslandError("The microphone stopped responding. Try again."), generation: checked)
        }
        log.error("microphone stuck \(Self.stallLimit, format: .fixed(precision: 1)) s after key-down, replacing it")
        replacedFor = checked
        startDevice(from: choice, generation: checked)
    }

    /// Nil when not capturing or nothing arrived.
    func stop(releasedAt: Instant) -> Recording? {
        guard capturing else { return nil }
        capturing = false
        if let ready = sink.firstAudio { log.info("microphone ready \(ready - self.startedAt, format: .fixed(precision: 3)) s after key-down") }
        let samples = sink.close()
        device.stop()
        return samples.isEmpty ? nil : Recording(samples: samples, releasedAt: releasedAt)
    }

    func cancel() {
        guard capturing else { return }
        capturing = false
        _ = sink.close()
        device.stop()
    }

    /// The samples recorded since the last call, which the capture then forgets, so a live talk that runs for minutes
    /// holds only what it has not read yet. Empty when not capturing.
    func drain() -> [Float] { capturing ? sink.take() : [] }

    private func startFailed(_ error: any Error, generation failed: Int) {
        guard capturing, failed == generation else { return }
        cancel()
        onFailure?(error)
    }

    private func selected(_ source: MicrophoneSource, generation reported: Int) {
        guard capturing, reported == generation else { return }
        onSource?(source)
    }
}

/// The microphone's one input unit, touched only on `queue`. `InputUnitPlan` decides when it exists: a wired or built-in
/// microphone gets a unit built and initialized while idle, bound to that device, so a key-down only starts it. Any
/// other input, a Bluetooth headset above all, gets one from key-down until the capture ends, and none while idle,
/// because a headset whose microphone is touched leaves playback quality for call quality. A capture stays on the device
/// it started on until that device is gone.
private final class InputDevice: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.hermes-island.app.microphone", qos: .userInteractive)
    private let sink: SampleSink
    /// Ready for the next start, or running for this one. Never more than one.
    private var unit: InputUnit?
    private var running = false
    /// Units this capture built after its first, for `InputUnitPlan.rebuildLimit`.
    private var rebuilds = 0
    /// What the next start records from. Nil until the first prepare or start.
    private var choice: MicrophoneChoice?
    private var selected: (@Sendable (MicrophoneSource) -> Void)?
    private var accessObserver: (any NSObjectProtocol)?
    /// The newest capture the queue has begun to start, and whether a replacement took over. One lock decides
    /// between a start the queue claims and main abandoning the device, so the two never both go ahead.
    private let claims = Mutex((begun: 0, abandoned: false))
    private var abandoned: Bool { claims.withLock { $0.abandoned } }
    private let log = Logger(subsystem: "dev.hermes-island.app", category: "microphone")

    init(feeding sink: SampleSink) {
        self.sink = sink
        AudioDevices.onDeviceListChange(queue: queue) { [weak self] in self?.devicesChanged() }
        AudioDevices.onDefaultInputChange(queue: queue) { [weak self] in self?.devicesChanged() }
        accessObserver = NotificationCenter.default.addObserver(forName: Microphone.accessGranted, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            queue.async { self.prepareIfIdle() }
        }
    }

    func prepare(_ choice: MicrophoneChoice) {
        queue.async { [self] in
            self.choice = choice
            prepareIfIdle()
        }
    }

    func start(from choice: MicrophoneChoice, generation: Int, failed: @escaping @Sendable (any Error) -> Void,
               selected: @escaping @Sendable (MicrophoneSource) -> Void) {
        queue.async { [self] in
            guard claims.withLock({ claims in
                claims.begun = generation
                return !claims.abandoned
            }) else { return }
            (self.choice, self.selected, rebuilds) = (choice, selected, 0)
            do { try begin(fresh: true) } catch { failed(error) }
        }
    }

    /// Abandons the device when its queue has not begun `generation`. True when it did. The unit is freed once the stuck
    /// call returns, so a unit that call left running stops too.
    func abandon(unlessBegun generation: Int) -> Bool {
        let abandoned = claims.withLock { claims in
            if claims.begun < generation { claims.abandoned = true }
            return claims.abandoned
        }
        if abandoned { queue.async { [self] in release() } }
        return abandoned
    }

    /// Stops recording, then keeps the unit ready for the next start when the plan says so and frees it otherwise.
    func stop() {
        queue.async { [self] in
            if running { unit?.stop() }
            running = false
            prepareIfIdle()
        }
    }

    /// Reads the devices again, so one plugged in or out since is seen.
    private func begin(fresh: Bool) throws {
        let inputs = AudioDevices.inputs()
        let source = choice.map { AudioDevices.source(for: $0, among: inputs) } ?? .systemDefault
        selected?(source)
        guard let target = AudioDevices.input(for: source, among: inputs), let binding = AudioDevices.binding(for: target) else {
            release()
            throw IslandError("No microphone is available.")
        }
        if let unit, InputUnitPlan.startsPrepared(unit.binding, for: binding) {
            do {
                try run(unit, fresh: fresh)
                return
            } catch {
                log.error("the ready microphone did not start (\(error.localizedDescription, privacy: .public)), building it again")
            }
        }
        release()
        do {
            try run(build(binding), fresh: fresh)
        } catch {
            // CoreAudio refused the chosen device: record from the system default, as a missing one does.
            guard case .device = source, let fallback = AudioDevices.defaultInput(among: inputs), fallback.deviceID != target.deviceID,
                  let other = AudioDevices.binding(for: fallback)
            else { throw error }
            release()
            try run(build(other), fresh: fresh)
            selected?(.fallback(missing: target.name))
        }
    }

    /// Builds a unit for the next start when nothing records, the app may record, and the plan prepares the input the
    /// choice picks now. A unit that still fits is kept, so a device or default change that leaves the target as it was
    /// costs nothing. A Bluetooth headset's unit is freed.
    private func prepareIfIdle() {
        guard !running, !abandoned else { return }
        guard let choice, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return release() }
        let inputs = AudioDevices.inputs()
        let target = AudioDevices.input(for: AudioDevices.source(for: choice, among: inputs), among: inputs).flatMap(AudioDevices.binding)
        switch InputUnitPlan.idle(prepared: unit?.binding, target: target) {
        case .keep: return
        case .release: release()
        case .prepare:
            release()
            guard let target else { return }
            do { unit = try build(target) } catch {
                log.error("could not ready the microphone (\(error.localizedDescription, privacy: .public))")
            }
        }
    }

    /// A device came or went, or the default input changed. While idle that may change what to ready. While recording,
    /// it may mean the device went away.
    private func devicesChanged() {
        running ? captureDeviceChanged() : prepareIfIdle()
    }

    /// The bound device went away or changed format. A capture keeps recording from the same device and appends to the
    /// same samples: a new unit when its format changed, and the choice again, which reports the move, once it is gone.
    /// If that fails while the device is still there, the capture ends there rather than moving, and `stop` still
    /// returns what was captured.
    private func captureDeviceChanged() {
        guard !abandoned else { return release() }
        guard running, let current = unit else { return prepareIfIdle() }
        let now = AudioDevices.inputs().first { $0.uid == current.binding.uid }.flatMap(AudioDevices.binding)
        switch InputUnitPlan.live(running: current.binding, now: now) {
        case .keep:
            return
        case .rebuild:
            release()
            rebuilds += 1
            guard let now, rebuilds <= InputUnitPlan.rebuildLimit else {
                return log.error("the microphone keeps changing format, the capture ends here")
            }
            log.info("the microphone changed format, recording from it again")
            do { try run(build(now), fresh: false) } catch {
                log.error("could not record again after a format change (\(error.localizedDescription, privacy: .public))")
            }
        case .fallBack:
            release()
            log.info("the microphone went away, recording from the next one")
            do { try begin(fresh: false) } catch {
                log.error("no microphone to move to (\(error.localizedDescription, privacy: .public))")
            }
        }
    }

    private func build(_ binding: InputBinding) throws -> InputUnit {
        try InputUnit(binding, sink: sink, queue: queue) { [weak self] in self?.captureDeviceChanged() }
    }

    private func run(_ unit: InputUnit, fresh: Bool) throws {
        sink.use(rate: unit.rate, fresh: fresh)
        try unit.start()
        self.unit = unit
        running = true
    }

    /// Stops and frees the unit, if any. Once this returns, its callback no longer runs.
    private func release() {
        unit?.close()
        unit = nil
        running = false
    }
}

/// One input-only AUHAL unit bound to one device: the HAL output unit with its input element enabled and its output
/// element disabled. It opens only the device it is bound to, so it never builds the aggregate of the default input and
/// output that an AVAudioEngine does, and never touches the default devices. Built and initialized, it holds no stream
/// open; only `start` does. `close` stops it, uninitializes and disposes of it, and only then frees what its callback
/// reads, since no callback runs once the dispose returns.
private final class InputUnit {
    let binding: InputBinding
    private let unit: AudioUnit
    private let retainedContext: Unmanaged<RenderContext>
    private let watch: AudioDevices.DeviceWatch
    private var closed = false
    var rate: Double { retainedContext.takeUnretainedValue().rate }

    init(_ binding: InputBinding, sink: SampleSink, queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
                                                    componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw IslandError("CoreAudio has no input unit.") }
        var made: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &made), "create the input unit")
        guard let unit = made else { throw IslandError("CoreAudio made no input unit.") }
        var retainedContext: Unmanaged<RenderContext>?
        let actualBinding: InputBinding
        do {
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "enable input")
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0), "disable output")
            try Self.set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, binding.deviceID, "pick the microphone")
            let hardware: AudioStreamBasicDescription = try Self.get(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                                                     "read the microphone's format")
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else { throw IslandError("The microphone reports no format.") }
            let channels = hardware.mChannelsPerFrame
            actualBinding = InputBinding(uid: binding.uid, deviceID: binding.deviceID, kind: binding.kind,
                                         format: InputFormat(sampleRate: hardware.mSampleRate, channels: Int(channels)))
            let client = AudioStreamBasicDescription(
                mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels, mBitsPerChannel: 32,
                mReserved: 0)
            try Self.set(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, client, "set the capture format")
            let maximum: UInt32 = (try? Self.get(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, "")) ?? 0
            let context = RenderContext(unit: unit, sink: sink, rate: hardware.mSampleRate, channels: Int(channels),
                                        capacity: max(4096, Int(maximum)))
            let retained = Unmanaged.passRetained(context)
            retainedContext = retained
            let callback = AURenderCallbackStruct(inputProc: inputCallback, inputProcRefCon: retained.toOpaque())
            try Self.set(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback, "set the input callback")
            try Self.check(AudioUnitInitialize(unit), "initialize the input unit")
        } catch {
            AudioComponentInstanceDispose(unit)
            retainedContext?.release()
            throw error
        }
        (self.binding, self.unit, self.retainedContext) = (actualBinding, unit, retainedContext!)
        watch = AudioDevices.DeviceWatch(binding.deviceID, queue: queue, onChange)
    }

    func start() throws {
        try Self.check(AudioOutputUnitStart(unit), "start the microphone")
    }

    func stop() {
        AudioOutputUnitStop(unit)
    }

    func close() {
        guard !closed else { return }
        closed = true
        watch.remove()
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        retainedContext.release()
    }

    deinit { close() }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw IslandError("Could not \(what) (CoreAudio error \(status)).") }
    }

    private static func set<T>(_ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
                               _ value: T, _ what: String) throws {
        try withUnsafeBytes(of: value) { bytes in
            try check(AudioUnitSetProperty(unit, property, scope, element, bytes.baseAddress!, UInt32(bytes.count)), what)
        }
    }

    private static func get<T>(_ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
                               _ what: String) throws -> T {
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioUnitGetProperty(unit, property, scope, element, value, &size), what)
        return value.pointee
    }
}

/// What the input callback reads, all of it allocated before the unit starts, so the callback allocates nothing, takes
/// no lock and calls no Objective-C.
private final class RenderContext {
    let unit: AudioUnit
    let sink: SampleSink
    let rate: Double
    let channels: Int
    /// The most frames one callback renders. A larger request, which CoreAudio does not make, is dropped.
    let capacity: Int
    private let buffers: UnsafeMutableAudioBufferListPointer
    private let data: [UnsafeMutablePointer<Float>]
    private let mono: UnsafeMutablePointer<Float>

    init(unit: AudioUnit, sink: SampleSink, rate: Double, channels: Int, capacity: Int) {
        (self.unit, self.sink, self.rate, self.channels, self.capacity) = (unit, sink, rate, channels, capacity)
        buffers = AudioBufferList.allocate(maximumBuffers: channels)
        data = (0..<channels).map { _ in
            let channel = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            channel.initialize(repeating: 0, count: capacity)
            return channel
        }
        mono = .allocate(capacity: capacity)
        mono.initialize(repeating: 0, count: capacity)
        _ = VoiceTap.now
    }

    deinit {
        data.forEach { $0.deallocate() }
        mono.deallocate()
        free(buffers.unsafeMutablePointer)
    }

    /// On the real-time audio thread, for every hardware buffer.
    func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>,
                _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        let count = Int(frames)
        guard count > 0, count <= capacity else { return noErr }
        for index in 0..<channels {
            buffers[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: data[index])
        }
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, buffers.unsafeMutablePointer)
        guard status == noErr else { return status }
        let samples: UnsafeMutablePointer<Float>
        if channels == 1 {
            samples = data[0]
        } else {
            let scale = 1 / Float(channels)
            for frame in 0..<count {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[channel][frame] }
                mono[frame] = sum * scale
            }
            samples = mono
        }
        let hostTime = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : mach_absolute_time()
        sink.receive(UnsafeBufferPointer(start: samples, count: count), rate: rate, hostTime: hostTime)
        return noErr
    }
}

private let inputCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, bus, frames)
}

/// The one piece of state shared across threads. The audio thread writes into a lock-free ring, and whoever reads the
/// capture, main or the microphone's queue, first moves what the ring holds into the samples, converted to 16 kHz.
final class SampleSink: LiveAudio {
    private struct State {
        var open = false
        /// The rate the ring's samples are at.
        var rate = 48_000.0
        var converter: SampleConverter?
        var samples: [Float] = []
        var firstAudio: Instant?
        var pending: [Float] = []
    }

    private let state = Mutex(State())
    /// About 20 s at 48 kHz, far more than goes unread between two reads.
    private let ring = SampleRing(capacity: 1 << 20)
    /// True only while a started unit should feed the active capture, so trailing buffers after `close` are ignored.
    private let accepting = Atomic<Bool>(false)
    /// The host time of the first buffer since `open`, zero before it.
    private let firstHostTime = Atomic<UInt64>(0)
    /// Measured on the audio thread, in 10 ms hops.
    let voice = VoiceTap(latency: 0.03)

    var firstAudio: Instant? {
        state.withLock { state in
            collect(&state)
            return state.firstAudio
        }
    }

    var count: Int {
        state.withLock { state in
            collect(&state)
            return state.samples.count
        }
    }

    func samples(_ range: Range<Int>) -> [Float] {
        state.withLock { state in
            collect(&state)
            return Array(state.samples[range.clamped(to: 0..<state.samples.count)])
        }
    }

    func open() {
        state.withLock { state in
            accepting.store(false, ordering: .releasing)
            ring.discard()
            firstHostTime.store(0, ordering: .relaxed)
            state = State(open: true, rate: state.rate)
        }
    }

    /// Returns the samples so far and keeps recording, starting again from none.
    func take() -> [Float] {
        state.withLock { state in
            collect(&state)
            defer { state.samples = [] }
            return state.samples
        }
    }

    /// Returns the samples and drops anything that arrives afterward.
    func close() -> [Float] {
        state.withLock { state in
            accepting.store(false, ordering: .releasing)
            collect(&state)
            let samples = state.samples
            ring.discard()
            firstHostTime.store(0, ordering: .relaxed)
            state = State(rate: state.rate)
            return samples
        }
    }

    /// Says the rate the next unit delivers. Called while no unit runs, so what the ring holds is at the old rate.
    /// A fresh capture discards any trailing samples and opens the audio thread gate; a mid-capture rebuild keeps them.
    func use(rate: Double, fresh: Bool) {
        state.withLock { state in
            if fresh {
                ring.discard()
                firstHostTime.store(0, ordering: .relaxed)
            } else {
                collect(&state)
            }
            state.rate = rate
            if state.open { accepting.store(true, ordering: .releasing) }
        }
    }

    /// One hardware buffer, mixed to one channel. On the real-time audio thread: no lock, no allocation.
    func receive(_ samples: UnsafeBufferPointer<Float>, rate: Double, hostTime: UInt64) {
        guard accepting.load(ordering: .acquiring) else { return }
        voice.input(samples, rate: rate, hostTime: hostTime)
        _ = firstHostTime.compareExchange(expected: 0, desired: hostTime, ordering: .relaxed)
        ring.write(samples)
    }

    /// Moves what the ring holds into the samples, at 16 kHz.
    private func collect(_ state: inout State) {
        ring.read(into: &state.pending)
        guard !state.pending.isEmpty else { return }
        defer { state.pending.removeAll(keepingCapacity: true) }
        guard state.open else { return }
        let host = firstHostTime.load(ordering: .relaxed)
        if state.firstAudio == nil, host != 0 { state.firstAudio = Instant(seconds: VoiceTap.seconds(forHostTime: host)) }
        if state.converter?.inputFormat.sampleRate != state.rate {
            state.converter = AVAudioFormat(standardFormatWithSampleRate: state.rate, channels: 1).flatMap { try? SampleConverter(from: $0) }
        }
        guard let converter = state.converter,
              let buffer = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(state.pending.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        state.pending.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        buffer.frameLength = AVAudioFrameCount(state.pending.count)
        if let chunk = try? converter.convert(buffer) { state.samples += chunk }
    }
}
