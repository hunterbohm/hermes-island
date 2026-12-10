import CoreAudio
import IslandCore
import Foundation
import IOKit
import Synchronization

/// Devices as CoreAudio reports them. Read fresh on each call, since devices come and go.
enum AudioDevices {
    struct Input: Equatable, Identifiable {
        var id: String { uid }
        let uid: String
        let name: String
        let deviceID: AudioDeviceID
        var kind = MicrophoneInput.Kind.other

        var choiceInput: MicrophoneInput { MicrophoneInput(uid: uid, kind: kind, name: name) }
    }

    private static let order = Mutex(AutomaticOrder())
    private static let forced = Mutex<MicrophoneInput.Kind?>(nil)

    /// Makes every input report this kind, so a Mac with no Bluetooth runs the Bluetooth path. `--mic-start
    /// --as-bluetooth` sets it, to check that path on a Mac without a headset.
    static var forcedInputKind: MicrophoneInput.Kind? {
        get { forced.withLock { $0 } }
        set { forced.withLock { $0 = newValue } }
    }

    /// The order the user set for Automatic, kept here so every capture and the menu pick by it without being handed
    /// it. Like the lid and the system default, it is read fresh each time Automatic picks. Preferences keeps it current.
    static var automaticOrder: AutomaticOrder {
        get { order.withLock { $0 } }
        set { order.withLock { $0 = newValue } }
    }

    /// Where `choice` records from now, among `inputs`.
    static func source(for choice: MicrophoneChoice, among inputs: [Input]) -> MicrophoneSource {
        choice.source(among: inputs.map(\.choiceInput), systemDefault: defaultInput(among: inputs)?.uid, lidClosed: lidClosed(),
                      order: automaticOrder)
    }

    /// The input `source` records from: the chosen one, or the system default.
    static func input(for source: MicrophoneSource, among inputs: [Input]) -> Input? {
        if case .device(let uid) = source { inputs.first { $0.uid == uid } } else { defaultInput(among: inputs) }
    }

    /// True while a MacBook's lid is closed, which disconnects its microphone in hardware.
    static func lidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (state?.takeRetainedValue() as? Bool) ?? false
    }

    static func inputs() -> [Input] {
        guard let ids: [AudioDeviceID] = arrayProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        else { return [] }
        return ids.compactMap { id in
            guard inputChannelCount(id) > 0, let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, kAudioObjectPropertyName)
            else { return nil }
            return Input(uid: uid, name: name, deviceID: id, kind: forcedInputKind ?? kind(of: id))
        }
    }

    static func defaultInput() -> Input? { defaultInput(among: inputs()) }

    static func defaultInput(among inputs: [Input]) -> Input? {
        defaultInputID().flatMap { id in inputs.first { $0.deviceID == id } }
    }

    private static func defaultInputID() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = defaultInputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    private static let defaultInputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                                        mElement: kAudioObjectPropertyElementMain)

    private static func kind(of id: AudioDeviceID) -> MicrophoneInput.Kind {
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return .other }
        return switch transport {
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeAVB: .wired
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        default: .other
        }
    }

    static func input(uid: String) -> Input? { inputs().first { $0.uid == uid } }

    /// The input as an input unit would bind to it now, in the format it records in. Nil once it is gone or while it
    /// reports no rate or no input channels. Reads properties only, which never opens the device.
    static func binding(for input: Input) -> InputBinding? {
        var alive = UInt32(0)
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        var aliveAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(input.deviceID, &aliveAddress, 0, nil, &aliveSize, &alive) == noErr, alive != 0 else { return nil }
        var rate = Float64(0)
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(input.deviceID, &rateAddress, 0, nil, &rateSize, &rate) == noErr, rate > 0 else { return nil }
        let channels = inputChannelCount(input.deviceID)
        guard channels > 0 else { return nil }
        return InputBinding(uid: input.uid, deviceID: input.deviceID, kind: input.kind,
                            format: InputFormat(sampleRate: rate, channels: channels))
    }

    /// Calls `handler` on `queue` when one device goes away or changes its rate or input channels, until `remove`.
    final class DeviceWatch {
        private let device: AudioDeviceID
        private let queue: DispatchQueue
        private let block: AudioObjectPropertyListenerBlock
        private var addresses = [
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain),
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
                                       mElement: kAudioObjectPropertyElementMain),
        ]
        private var watching = true

        init(_ device: AudioDeviceID, queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
            (self.device, self.queue) = (device, queue)
            block = { _, _ in handler() }
            for index in addresses.indices { AudioObjectAddPropertyListenerBlock(device, &addresses[index], queue, block) }
        }

        /// Stops calling the handler. A device already gone refuses, which is fine: it calls nothing more.
        func remove() {
            guard watching else { return }
            watching = false
            for index in addresses.indices { AudioObjectRemovePropertyListenerBlock(device, &addresses[index], queue, block) }
        }

        deinit { remove() }
    }

    /// Whether the default output is headphones, which the microphone can't hear: Bluetooth, such as AirPods, or
    /// headphones plugged into the Mac's own jack. Anything else may be speakers.
    static func outputIsHeadphones() -> Bool {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0
        else { return false }
        switch kind(of: id) {
        case .bluetooth: return true
        case .builtIn:
            var source = UInt32(0)
            var sourceSize = UInt32(MemoryLayout<UInt32>.size)
            var sourceAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput,
                                                           mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &sourceAddress, 0, nil, &sourceSize, &source) == noErr else { return false }
            return source == 0x6864_706E // 'hdpn'
        default: return false
        }
    }

    /// Sets the mute of the output with this UID. False when it is gone or refuses.
    @discardableResult static func setOutputMute(_ muted: Bool, uid: String) -> Bool {
        guard let ids: [AudioDeviceID] = arrayProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices),
              let id = ids.first(where: { stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }), outputMuted(id) != nil
        else { return false }
        var address = muteAddress
        var value = UInt32(muted ? 1 : 0)
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// Calls `handler` on `queue` whenever a device is added or removed, for as long as the app runs.
    static func onDeviceListChange(queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in handler() }
    }

    /// Calls `handler` on `queue` whenever the system default input changes, for as long as the app runs.
    static func onDefaultInputChange(queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
        var address = defaultInputAddress
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in handler() }
    }

    private static let muteAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                                                mElement: kAudioObjectPropertyElementMain)

    /// Nil when the device has no settable output mute.
    private static func outputMuted(_ id: AudioDeviceID) -> Bool? {
        var address = muteAddress
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(id, &address), AudioObjectIsPropertySettable(id, &address, &settable) == noErr,
              settable.boolValue else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    private static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func arrayProperty<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [T]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        return [T](unsafeUninitializedCapacity: Int(size) / MemoryLayout<T>.stride) { buffer, count in
            count = 0
            var bytes = size
            if AudioObjectGetPropertyData(id, &address, 0, nil, &bytes, buffer.baseAddress!) == noErr {
                count = Int(bytes) / MemoryLayout<T>.stride
            }
        }
    }
}
