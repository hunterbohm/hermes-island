/// The format a device records in: its rate and its input channels. An input unit records only in the format it was
/// built for, so a device that changes either needs a new unit.
public struct InputFormat: Equatable, Sendable {
    public var sampleRate: Double
    public var channels: Int

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

/// The device an input unit is bound to, as it was when the unit was built or as it is now. A device plugged back in
/// keeps its UID and gets a new ID.
public struct InputBinding: Equatable, Sendable {
    public var uid: String
    public var deviceID: UInt32
    public var kind: MicrophoneInput.Kind
    public var format: InputFormat

    public init(uid: String, deviceID: UInt32, kind: MicrophoneInput.Kind, format: InputFormat) {
        self.uid = uid
        self.deviceID = deviceID
        self.kind = kind
        self.format = format
    }
}

/// When the microphone builds, keeps and frees its one input unit. A unit is built and initialized ahead of a capture
/// only for a wired or built-in microphone, so a key-down only starts it. Any other input, above all a Bluetooth
/// headset, gets a unit only from key-down to the end of the capture: a headset whose microphone is touched leaves
/// playback quality for call quality, and an iPhone or a virtual device gains nothing from waiting ready.
public enum InputUnitPlan {
    /// Whether a unit for this kind of input is built before the key-down.
    public static func preparesWhileIdle(_ kind: MicrophoneInput.Kind) -> Bool {
        kind == .wired || kind == .builtIn
    }

    public enum Idle: Equatable, Sendable {
        /// Leave the unit as it is, or leave none.
        case keep
        /// Free the unit and build none.
        case release
        /// Free any unit and build one for the target.
        case prepare
    }

    /// What to do while nothing records, given the unit ready now, if any, and the input the next capture would record
    /// from as it is now. A device or default change that leaves the target as it was changes nothing.
    public static func idle(prepared: InputBinding?, target: InputBinding?) -> Idle {
        guard let target, preparesWhileIdle(target.kind) else { return prepared == nil ? .keep : .release }
        return prepared == target ? .keep : .prepare
    }

    /// Whether a key-down can start the ready unit rather than build one: it is bound to the target, in its format now.
    public static func startsPrepared(_ prepared: InputBinding?, for target: InputBinding) -> Bool {
        prepared == target
    }

    public enum Live: Equatable, Sendable {
        /// The device records as it did.
        case keep
        /// The device is still there but records differently, or came back with a new ID: a new unit on it.
        case rebuild
        /// The device is gone: record from what the choice picks now.
        case fallBack
    }

    /// What a capture does after a device change, given the binding it runs on and its device as it is now, found by
    /// UID: nil once it is gone.
    public static func live(running: InputBinding, now: InputBinding?) -> Live {
        guard let now else { return .fallBack }
        return now == running ? .keep : .rebuild
    }

    /// The most times one capture rebuilds its unit. A device whose format keeps changing ends the capture instead of
    /// rebuilding forever.
    public static let rebuildLimit = 3
}
