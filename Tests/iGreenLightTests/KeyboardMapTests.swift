import Testing
import Carbon.HIToolbox
@testable import iGreenLight

struct KeyboardMapTests {
    @Test func lettersDigitsAndFunctionKeysMapToWindowsVirtualKeys() {
        #expect(KeyboardInput.windowsVK[kVK_ANSI_A] == 0x41)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_Z] == 0x5A)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_0] == 0x30)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_9] == 0x39)
        #expect(KeyboardInput.windowsVK[kVK_F1] == 0x70)
        #expect(KeyboardInput.windowsVK[kVK_F12] == 0x7B)
    }

    @Test func punctuationNavigationAndModifiersAreMapped() {
        #expect(KeyboardInput.windowsVK[kVK_ANSI_Comma] == 0xBC)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_Slash] == 0xBF)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_Grave] == 0xC0)
        #expect(KeyboardInput.windowsVK[kVK_ANSI_Backslash] == 0xDC)
        #expect(KeyboardInput.windowsVK[kVK_ForwardDelete] == 0x2E)
        #expect(KeyboardInput.windowsVK[kVK_PageDown] == 0x22)
        #expect(KeyboardInput.windowsVK[kVK_Shift] == 0xA0)
        #expect(KeyboardInput.windowsVK[kVK_RightOption] == 0xA5)
        #expect(KeyboardInput.windowsVK[kVK_CapsLock] == 0x14)
    }

    @Test func mouseReportCarriesMovementWheelAndButtons() {
        let d = InputPacket.report(sequence: 1, timestampMs: 0, mouse: [MouseFrame(x: -3, y: 7, wheelX: 0, wheelY: 120, buttons: 0b101)])
        // 14-byte header, a count byte, then 18 bytes per mouse frame.
        #expect(d.count == 14 + 1 + 18)
        #expect(d[0] == UInt8(ReportType.mouse.rawValue))
        #expect(d[14] == 1)
        #expect(Array(d[15..<19]) == [0xFD, 0xFF, 0xFF, 0xFF])
        #expect(d[19] == 7)
        #expect(d[27] == 120)
        #expect(d[31] == 0b101)
        #expect(d[32] == 0)
    }
}

/// Menu held for the stream menu: what the game is told of the button.
@Suite struct MenuHoldTests {
    /// What the game sees of Menu, and whether the stream menu opened, over a list of (time, menu, view).
    private func play(_ steps: [(Double, Bool, Bool)]) -> (sent: [Bool], opened: Int) {
        var hold = MenuHold(), sent: [Bool] = [], opened = 0
        for (t, menu, view) in steps {
            let r = hold.update(menu: menu, view: view, now: t)
            sent.append(r.send)
            if r.opened { opened += 1 }
        }
        return (sent, opened)
    }

    @Test func aPressLetGoInTimeReachesTheGameAsAShortPressAfterwards() {
        let r = play([(0, true, false), (0.2, true, false), (0.25, false, false), (0.30, false, false), (0.36, false, false)])
        #expect(r.sent == [false, false, true, true, false])
        #expect(r.opened == 0)
    }

    @Test func aHoldOpensTheMenuOnceAndTheGameSeesNothingOfIt() {
        let r = play([(0, true, false), (0.59, true, false), (0.6, true, false), (1.5, true, false), (1.6, false, false), (1.7, false, false)])
        #expect(r.sent == [false, false, false, false, false, false])
        #expect(r.opened == 1)
    }

    @Test func menuWithViewIsStillTheXboxButton() {
        // Together, and View a moment after Menu: the game sees Menu at once and no stream menu opens, however long.
        let together = play([(0, true, true), (1, true, true), (1.1, false, false)])
        #expect(together.sent == [true, true, false] && together.opened == 0)
        let after = play([(0, true, false), (0.1, true, true), (1, true, true), (1.1, false, false), (1.3, false, false)])
        #expect(after.sent == [false, true, true, false, false] && after.opened == 0)
    }

    @Test func aSecondHoldOpensItAgain() {
        let r = play([(0, true, false), (0.7, true, false), (0.8, false, false), (1, true, false), (1.7, true, false)])
        #expect(r.opened == 2)
    }
}
