import Foundation
import Testing
@testable import iGreenLight

@Suite struct InputPacketTests {
    @Test func axisClampsRoundsAndSurvivesNaN() {
        #expect(InputPacket.axis(1) == 32767)
        #expect(InputPacket.axis(-1) == -32767)
        #expect(InputPacket.axis(2.5) == 32767)
        #expect(InputPacket.axis(-9) == -32767)
        #expect(InputPacket.axis(0) == 0)
        #expect(InputPacket.axis(0.5) == 16384)
        #expect(InputPacket.axis(.nan) == 0)
        #expect(InputPacket.axis(.infinity) == 32767)
    }

    @Test func triggerClampsAndSurvivesNaN() {
        #expect(InputPacket.trigger(0) == 0)
        #expect(InputPacket.trigger(-1) == 0)
        #expect(InputPacket.trigger(1) == 65535)
        #expect(InputPacket.trigger(7) == 65535)
        #expect(InputPacket.trigger(0.5) == 32767)
        #expect(InputPacket.trigger(.nan) == 0)
    }

    @Test func buttonMaskBits() {
        #expect(GamepadFrame().buttonMask == 0)
        #expect(GamepadFrame(a: true).buttonMask == 16)
        #expect(GamepadFrame(nexus: true, rightThumb: true).buttonMask == 2 | 32768)
        var all = GamepadFrame()
        all.nexus = true; all.menu = true; all.view = true; all.a = true; all.b = true; all.x = true; all.y = true
        all.dpadUp = true; all.dpadDown = true; all.dpadLeft = true; all.dpadRight = true
        all.leftShoulder = true; all.rightShoulder = true; all.leftThumb = true; all.rightThumb = true
        #expect(all.buttonMask == 0xFFFE)
    }

    @Test func gamepadReportLayout() {
        var pad = GamepadFrame(index: 1, a: true)
        pad.leftX = 1; pad.leftY = -1; pad.rightTrigger = 1
        let d = [UInt8](InputPacket.report(sequence: 5, timestampMs: 1.0, gamepads: [pad]))
        // 14-byte header + count + one 23-byte record.
        #expect(d.count == 14 + 1 + 23)
        #expect(Array(d[0..<2]) == [2, 0])                      // type: gamepad, little-endian
        #expect(Array(d[2..<6]) == [5, 0, 0, 0])                // sequence
        #expect(Array(d[6..<14]) == [0, 0, 0, 0, 0, 0, 0xF0, 0x3F])   // 1.0 as little-endian double
        #expect(d[14] == 1)                                     // one gamepad
        #expect(d[15] == 1)                                     // index
        #expect(Array(d[16..<18]) == [16, 0])                   // buttons: A
        #expect(Array(d[18..<20]) == [0xFF, 0x7F])              // leftX = 32767
        #expect(Array(d[20..<22]) == [0x01, 0x80])              // leftY = -32767
        #expect(Array(d[22..<26]) == [0, 0, 0, 0])              // right stick centred
        #expect(Array(d[26..<28]) == [0, 0])                    // left trigger
        #expect(Array(d[28..<30]) == [0xFF, 0xFF])              // right trigger
        #expect(Array(d[30..<34]) == [1, 0, 0, 0])              // physical physicality, little-endian
        #expect(Array(d[34..<38]) == [0, 0, 0, 1])              // virtual physicality, big-endian
    }

    @Test func combinedReportSetsBothTypeBitsAndAppendsKeyboard() {
        let d = [UInt8](InputPacket.report(sequence: 0, timestampMs: 0, gamepads: [GamepadFrame()],
                                           keyboard: [KeyboardFrame(pressed: true, vkey: 0x41)]))
        #expect(Array(d[0..<2]) == [2 | 64, 0])
        #expect(d.count == 14 + 1 + 23 + 1 + 3)
        #expect(Array(d.suffix(4)) == [1, 2, 1, 0x41])
    }

    @Test func clientMetadataIsFifteenBytes() {
        let d = [UInt8](InputPacket.clientMetadata(sequence: 0x01020304, timestampMs: 0))
        #expect(d.count == 15)
        #expect(Array(d[0..<2]) == [8, 0])
        #expect(Array(d[2..<6]) == [4, 3, 2, 1])
        #expect(d[14] == 1)
    }

    @Test func frameMetadataCountsAndConvertsToTenthsOfMs() {
        let f = FrameMetadata(serverDataKey: 7, firstPacketArrivalMs: 1.5, submittedMs: 2, decodedMs: -4, renderedMs: 3)
        let d = [UInt8](InputPacket.frameMetadata(sequence: 0, timestampMs: 10, frames: [f]))
        #expect(d.count == 14 + 1 + 28)
        #expect(d[14] == 1)
        #expect(Array(d[15..<19]) == [7, 0, 0, 0])
        #expect(Array(d[19..<23]) == [15, 0, 0, 0])   // 1.5 ms
        #expect(Array(d[27..<31]) == [0, 0, 0, 0])    // negative times clamp to 0
        #expect(Array(d[35..<39]) == [100, 0, 0, 0])  // 10 ms
    }

    @Test func mergedTakesPressedButtonsAndTheLargerDeflection() {
        var pad = GamepadFrame(a: true); pad.leftX = 0.2; pad.leftTrigger = 0.9
        var keys = GamepadFrame(b: true); keys.leftX = -1; keys.leftTrigger = 0.1
        let m = pad.merged(with: keys)
        #expect(m.a && m.b)
        #expect(m.leftX == -1)
        #expect(m.leftTrigger == 0.9)
    }

    private func rumble(_ l: Float, _ r: Float, _ lt: Float, _ rt: Float, duration: Int = 100, delay: Int = 0, repeats: Int = 0) -> InputChannel.Vibration {
        InputChannel.Vibration(gamepadIndex: 0, leftMotor: l, rightMotor: r, leftTrigger: lt, rightTrigger: rt,
                               durationMs: duration, delayMs: delay, repeatCount: repeats)
    }

    @Test func rumbleKeepsFourMotorsOnAPadWithTriggerMotors() {
        let m = rumble(0.5, 0.2, 1, 0.4).motors(hasTriggers: true)
        #expect(m.left == 0.5 && m.right == 0.2 && m.leftTrigger == 1 && m.rightTrigger == 0.4)
    }

    /// The numbers xbox.com/play gets: weak = right + min((0.6 - right) / 2, (lt + rt) / 4).
    @Test func rumbleFoldsTriggersIntoTheRightMotorWithoutTriggerMotors() {
        let quiet = rumble(0.5, 0.2, 1, 1).motors(hasTriggers: false)
        #expect(quiet.left == 0.5 && quiet.leftTrigger == 0 && quiet.rightTrigger == 0)
        #expect(abs(quiet.right - 0.4) < 1e-6)                       // room (0.2) is the smaller
        #expect(abs(rumble(0, 0, 0.2, 0.2).motors(hasTriggers: false).right - 0.1) < 1e-6)   // trigger share (0.1) is the smaller
        #expect(rumble(0, 0.7, 1, 1).motors(hasTriggers: false).right == 0.7)                 // already strong: nothing added
    }

    @Test func rumbleRepeatsWithTheDelayBetweenPulses() {
        let p = rumble(1, 0, 0, 0, duration: 100, delay: 50, repeats: 2).pulses
        #expect(p.count == 3)
        #expect(zip(p, [0.05, 0.2, 0.35]).allSatisfy { abs($0.start - $1) < 1e-9 && abs($0.duration - 0.1) < 1e-9 })
        #expect(rumble(1, 0, 0, 0).pulses.count == 1)
        #expect(rumble(1, 0, 0, 0, duration: 0).pulses.isEmpty)
        // Longer than one continuous haptic event may be: 30 s + 30 s + 5 s, back to back.
        let long = rumble(1, 0, 0, 0, duration: 65_000).pulses
        #expect(long.map(\.start) == [0, 30, 60] && long.map(\.duration) == [30, 30, 5])
    }
}

@Suite struct ControllerNavigationTests {
    @MainActor @Test func bumpersOnlySwitchTabsInTheActiveMenu() {
        let nav = PadNavigator.shared
        let home = nav.onTab
        defer {
            nav.onTab = home
            nav.pointerUsed()
        }
        var homeSteps = [Int]()
        var menuSteps = [Int]()
        nav.onTab = { homeSteps.append($0) }
        nav.pushScope("test-menu", onBack: nil, onTab: { menuSteps.append($0) })
        nav.handle(.nextTab)
        nav.pushScope("test-dialog", onBack: nil)
        nav.handle(.previousTab)
        nav.popScope("test-dialog")
        nav.handle(.previousTab)
        nav.popScope("test-menu")
        nav.handle(.nextTab)
        #expect(menuSteps == [1, -1])
        #expect(homeSteps == [1])
    }

    @MainActor @Test func bumpersWalkAPagesOwnTabsBeforeTheNextScreen() {
        let nav = PadNavigator.shared
        let home = nav.onTab, inner = nav.onInnerTab
        defer {
            nav.onTab = home
            nav.onInnerTab = inner
            nav.arrivedBy = 0
            nav.pointerUsed()
        }
        var homeSteps = [Int]()
        var page = 0
        nav.onTab = { homeSteps.append($0) }
        // A page with three tabs of its own.
        nav.onInnerTab = { step in
            guard (0...2).contains(page + step) else { return false }
            page += step
            return true
        }
        nav.handle(.nextTab)
        nav.handle(.nextTab)
        #expect(page == 2 && homeSteps.isEmpty)
        nav.handle(.nextTab)
        #expect(page == 2 && homeSteps == [1] && nav.arrivedBy == 1)
        nav.handle(.previousTab)
        nav.handle(.previousTab)
        nav.handle(.previousTab)
        #expect(page == 0 && homeSteps == [1, -1] && nav.arrivedBy == -1)
        // A menu over the page keeps the bumpers to itself.
        nav.pushScope("test-menu", onBack: nil)
        nav.handle(.nextTab)
        nav.popScope("test-menu")
        #expect(page == 0 && homeSteps == [1, -1])
    }
}

@Suite struct SystemEchoTests {
    private func state(padHeld: Bool = false, pad: TimeInterval? = nil, touch: TimeInterval? = nil) -> SystemEcho.State {
        var s = SystemEcho.State(); s.padHeld = padHeld; s.lastPad = pad; s.lastTouch = touch; return s
    }

    @Test func anActionRightAfterAComesUpIsTheSystems() {
        #expect(state(pad: 100).isEcho(now: 100.025))
        #expect(state(pad: 100).isEcho(now: 100.9))
    }

    @Test func anActionWhileAIsHeldIsTheSystemsHoweverLongItIsHeld() {
        #expect(state(padHeld: true, pad: 100).isEcho(now: 105))
    }

    @Test func aTapIsNeverDropped() {
        // No controller at all, a controller idle for a while, and a tap while the game is being played.
        #expect(!state(touch: 100).isEcho(now: 100.1))
        #expect(!state(pad: 90, touch: 100).isEcho(now: 100.1))
        #expect(!state(pad: 100.05, touch: 100).isEcho(now: 100.1))
        #expect(!state(padHeld: true, pad: 99, touch: 100).isEcho(now: 100.1))
    }

    @Test func anOldTouchDoesNotExcuseTheSystemsPress() {
        #expect(state(pad: 100, touch: 95).isEcho(now: 100.025))
    }

    @Test func anActionLongAfterTheControllerIsNotDropped() {
        #expect(!state(pad: 100).isEcho(now: 101.5))
        #expect(!state().isEcho(now: 100))
    }

    @Test func aClockThatWentBackDropsNothing() {
        #expect(!state(pad: 100).isEcho(now: 99))
    }
}
