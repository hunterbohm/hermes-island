import Testing
@testable import IslandCore

@Suite("Input unit plan") struct InputUnitPlanTests {
    private func binding(_ uid: String = "usb-mic", id: UInt32 = 10, kind: MicrophoneInput.Kind = .wired,
                         rate: Double = 48_000, channels: Int = 1) -> InputBinding {
        InputBinding(uid: uid, deviceID: id, kind: kind, format: InputFormat(sampleRate: rate, channels: channels))
    }

    @Test func onlyWiredAndBuiltInMicrophonesWaitReady() {
        #expect(InputUnitPlan.preparesWhileIdle(.wired))
        #expect(InputUnitPlan.preparesWhileIdle(.builtIn))
        #expect(!InputUnitPlan.preparesWhileIdle(.bluetooth))
        #expect(!InputUnitPlan.preparesWhileIdle(.other))
    }

    @Test func aWiredTargetGetsAUnitWhileIdle() {
        #expect(InputUnitPlan.idle(prepared: nil, target: binding()) == .prepare)
        #expect(InputUnitPlan.idle(prepared: nil, target: binding(kind: .builtIn)) == .prepare)
    }

    /// A device or default-input change that leaves the target as it was must not rebuild the unit: each rebuild
    /// touched the devices again, and the old engine-based microphone rebuilt on every such change.
    @Test func anUnchangedTargetKeepsItsUnit() {
        #expect(InputUnitPlan.idle(prepared: binding(), target: binding()) == .keep)
    }

    /// A Bluetooth headset never gets a unit while idle, and one left over is freed, so the headset stays in playback
    /// quality between captures.
    @Test func aBluetoothTargetNeverHoldsAUnitWhileIdle() {
        let headset = binding("headset", id: 20, kind: .bluetooth, rate: 24_000)
        #expect(InputUnitPlan.idle(prepared: nil, target: headset) == .keep)
        #expect(InputUnitPlan.idle(prepared: headset, target: headset) == .release)
        #expect(InputUnitPlan.idle(prepared: binding(), target: headset) == .release)
    }

    @Test func otherInputsWaitForTheKeyDown() {
        let virtual = binding("virtual", id: 30, kind: .other)
        #expect(InputUnitPlan.idle(prepared: nil, target: virtual) == .keep)
        #expect(InputUnitPlan.idle(prepared: virtual, target: virtual) == .release)
    }

    @Test func noInputFreesTheUnit() {
        #expect(InputUnitPlan.idle(prepared: binding(), target: nil) == .release)
        #expect(InputUnitPlan.idle(prepared: nil, target: nil) == .keep)
    }

    @Test func aChangedTargetGetsANewUnit() {
        let prepared = binding()
        #expect(InputUnitPlan.idle(prepared: prepared, target: binding(rate: 44_100)) == .prepare)
        #expect(InputUnitPlan.idle(prepared: prepared, target: binding(channels: 2)) == .prepare)
        // Plugged back in: same UID, new ID.
        #expect(InputUnitPlan.idle(prepared: prepared, target: binding(id: 11)) == .prepare)
        #expect(InputUnitPlan.idle(prepared: prepared, target: binding("built-in", id: 5, kind: .builtIn)) == .prepare)
    }

    @Test func aKeyDownStartsTheReadyUnitOnlyWhenItStillFits() {
        let prepared = binding()
        #expect(InputUnitPlan.startsPrepared(prepared, for: binding()))
        #expect(!InputUnitPlan.startsPrepared(nil, for: binding()))
        #expect(!InputUnitPlan.startsPrepared(prepared, for: binding(rate: 96_000)))
        #expect(!InputUnitPlan.startsPrepared(prepared, for: binding("other-mic", id: 12)))
    }

    @Test func aCaptureStaysOnItsDeviceUntilItIsGone() {
        let running = binding()
        #expect(InputUnitPlan.live(running: running, now: binding()) == .keep)
        #expect(InputUnitPlan.live(running: running, now: binding(rate: 44_100)) == .rebuild)
        #expect(InputUnitPlan.live(running: running, now: binding(id: 11)) == .rebuild)
        #expect(InputUnitPlan.live(running: running, now: nil) == .fallBack)
    }
}
