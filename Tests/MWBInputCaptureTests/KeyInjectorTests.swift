import CoreGraphics
import Testing
import MWBProtocol
@testable import MWBInputCapture

/// Controllo inverso, tastiera: mappa inversa e sequenze osservate sul campo (§2.4).
/// Gli eventi vengono solo pianificati, mai inviati.
struct KeyInjectorTests {
    /// Impostazioni predefinite: ⌘ ↔ Ctrl, ⌃ ↔ Win, ⌥ ↔ Alt, ⌥ destro ↔ AltGr, layout italiano.
    let map = ReverseKeyMap(keyMap: KeyMap())

    let command = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)
    let rightOption = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)

    @Test func inverseOfTheForwardMap() {
        #expect(map.macKeyCode(vk: VK.lControl, extended: false) == MacKey.command)
        #expect(map.macKeyCode(vk: VK.rControl, extended: true) == MacKey.rightCommand)
        #expect(map.macKeyCode(vk: VK.lWin, extended: true) == MacKey.control)
        #expect(map.macKeyCode(vk: VK.lMenu, extended: false) == MacKey.option)
        #expect(map.macKeyCode(vk: VK.rMenu, extended: true) == MacKey.rightOption)
        #expect(map.macKeyCode(vk: VK.lShift, extended: false) == MacKey.shift)
        // VK generici dei modificatori: come i sinistri.
        #expect(map.macKeyCode(vk: 0x11, extended: false) == MacKey.command)
        #expect(map.macKeyCode(vk: Int32(Character("A").asciiValue!), extended: false) == 0x00)
        #expect(map.macKeyCode(vk: Int32(Character("7").asciiValue!), extended: false) == 0x1A)
        // Punteggiatura per posizione fisica sul layout italiano: ò, è, < >.
        #expect(map.macKeyCode(vk: VK.oem3, extended: false) == 0x29)
        #expect(map.macKeyCode(vk: VK.oem1, extended: false) == 0x21)
        #expect(map.macKeyCode(vk: VK.oem102, extended: false) == 0x32)
        // Invio e Invio del tastierino; Home dal tastierino con Bloc Num spento (non esteso).
        #expect(map.macKeyCode(vk: VK.return, extended: false) == 0x24)
        #expect(map.macKeyCode(vk: VK.return, extended: true) == 0x4C)
        #expect(map.macKeyCode(vk: VK.home, extended: false) == 0x73)
        #expect(map.macKeyCode(vk: VK.f1, extended: false) == 0x7A)
        // Esclusi: Bloc Num, Bloc Maiusc e volume hanno un trattamento a parte.
        #expect(map.macKeyCode(vk: VK.numLock, extended: true) == nil)
        #expect(map.macKeyCode(vk: VK.capital, extended: false) == nil)
    }

    @Test func usLayoutAndOtherModifierChoices() {
        let us = ReverseKeyMap(keyMap: KeyMap(layout: .us, command: .windows, control: .control, option: .alt,
                                              rightOptionIsAltGr: false, isISOKeyboard: false))
        #expect(us.macKeyCode(vk: VK.lWin, extended: true) == MacKey.command)
        #expect(us.macKeyCode(vk: VK.lControl, extended: false) == MacKey.control)
        #expect(us.macKeyCode(vk: VK.rMenu, extended: true) == MacKey.rightOption)
        // ; sul layout americano, tasto dopo la L.
        #expect(us.macKeyCode(vk: VK.oem1, extended: false) == 0x29)
        #expect(us.macKeyCode(vk: VK.oem3, extended: false) == 0x32)
    }

    @Test func ctrlCBecomesCommandC() {
        var planner = KeyPlanner(map: map)
        var events: [PlannedKey] = []
        for (vk, flags) in [(VK.lControl, 0), (Int32(Character("C").asciiValue!), 0),
                            (Int32(Character("C").asciiValue!), LLKHF.up), (VK.lControl, LLKHF.up)] {
            events += planner.plan(vk: vk, flags: flags)
        }
        #expect(events == [
            .modifier(code: MacKey.command, flags: command),
            .key(code: 0x08, down: true, autorepeat: false, flags: command),
            .key(code: 0x08, down: false, autorepeat: false, flags: command),
            .modifier(code: MacKey.command, flags: []),
        ])
        #expect(planner.pressed.isEmpty)
    }

    @Test func altGrDropsTheFakeControl() {
        // Sequenza osservata: AltGr tenuto (Ctrl fittizio + Alt destro ripetuti), è con AltGr
        // (VK_OEM_1 con ALTDOWN) che sul layout italiano dà [, poi i rilasci.
        var planner = KeyPlanner(map: map)
        let packets: [(Int32, Int32)] = [
            (VK.lControl, 0x20), (VK.rMenu, 0x21), (VK.lControl, 0x20), (VK.rMenu, 0x21),
            (VK.oem1, 0x20), (VK.oem1, 0xA0), (VK.lControl, 0x80), (VK.rMenu, 0x81),
        ]
        var events: [PlannedKey] = []
        for (vk, flags) in packets { events += planner.plan(vk: vk, flags: flags) }
        #expect(events == [
            .modifier(code: MacKey.rightOption, flags: rightOption),
            .key(code: 0x21, down: true, autorepeat: false, flags: rightOption),
            .key(code: 0x21, down: false, autorepeat: false, flags: rightOption),
            .modifier(code: MacKey.rightOption, flags: []),
        ])
        #expect(planner.pressed.isEmpty)
    }

    @Test func realControlWithAltHeldIsKept() {
        // Alt sinistro tenuto, poi Ctrl (con ALTDOWN) e X: Ctrl vero, non AltGr.
        var planner = KeyPlanner(map: map)
        var events: [PlannedKey] = []
        for (vk, flags) in [(VK.lMenu, Int32(0x20)), (VK.lControl, 0x20), (Int32(Character("X").asciiValue!), 0x20)] {
            events += planner.plan(vk: vk, flags: flags)
        }
        #expect(events.count == 3)
        #expect(events[1] == .modifier(code: MacKey.command,
                                       flags: CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20
                                                           | CGEventFlags.maskCommand.rawValue | 0x08)))
        if case .key(let code, true, false, let flags) = events[2] {
            #expect(code == 0x07)
            #expect(flags.contains(.maskCommand) && flags.contains(.maskAlternate))
        } else {
            Issue.record("X non pianificato: \(events)")
        }
    }

    @Test func autorepeatAndModifierRepeats() {
        var planner = KeyPlanner(map: map)
        let a = Int32(Character("A").asciiValue!)
        let first = planner.plan(vk: VK.lShift, flags: 0)
        let repeatedShift = planner.plan(vk: VK.lShift, flags: 0)
        let down = planner.plan(vk: a, flags: 0)
        let again = planner.plan(vk: a, flags: 0)
        #expect(first.count == 1)
        #expect(repeatedShift.isEmpty)
        if case .key(_, true, false, let flags) = down.first { #expect(flags.contains(.maskShift)) } else { Issue.record("\(down)") }
        if case .key(_, true, true, _) = again.first {} else { Issue.record("ripetizione: \(again)") }
        // Rilascio di un tasto mai premuto (iniziato prima del controllo): niente.
        let stray = planner.plan(vk: Int32(Character("B").asciiValue!), flags: LLKHF.up)
        #expect(stray.isEmpty)
    }

    @Test func releaseAllLiftsKeysThenModifiers() {
        // Caso di campo: Ctrl+Alt+F1 di PowerToys lascia Ctrl e Alt giù, poi HideMouse.
        var planner = KeyPlanner(map: map)
        _ = planner.plan(vk: VK.lControl, flags: 0)
        _ = planner.plan(vk: VK.lMenu, flags: 0x20)
        _ = planner.plan(vk: Int32(Character("Z").asciiValue!), flags: 0x20)
        let released = planner.releaseAll()
        #expect(released.count == 3)
        if case .key(0x06, false, false, _) = released[0] {} else { Issue.record("\(released)") }
        if case .modifier(_, _) = released[2] {} else { Issue.record("\(released)") }
        if case .modifier(_, let flags) = released.last { #expect(flags.isEmpty) }
        #expect(planner.pressed.isEmpty)
        #expect(planner.releaseAll().isEmpty)
    }

    @Test func capsLockAndMediaKeys() {
        var planner = KeyPlanner(map: map)
        #expect(planner.plan(vk: VK.capital, flags: 0) == [.capsLockToggle])
        // Ripetizione mentre è tenuto: un solo cambio di stato.
        #expect(planner.plan(vk: VK.capital, flags: 0).isEmpty)
        #expect(planner.plan(vk: VK.capital, flags: LLKHF.up).isEmpty)
        #expect(planner.plan(vk: VK.volumeUp, flags: LLKHF.extended) == [.media(type: 0, down: true)])
        #expect(planner.plan(vk: 0xB3, flags: LLKHF.extended | LLKHF.up) == [.media(type: 16, down: false)])
    }

    @Test func arrowsCarryTheAppleKeyboardFlags() {
        var planner = KeyPlanner(map: map)
        let left = planner.plan(vk: VK.left, flags: LLKHF.extended)
        #expect(left == [.key(code: 0x7B, down: true, autorepeat: false, flags: [.maskNumericPad, .maskSecondaryFn])])
    }

    @Test func keyNamesForTheLog() {
        #expect(KeyPlanner.name(of: MacKey.command) == "left ⌘")
        #expect(KeyPlanner.name(of: 0x7B) == "←")
        #expect(KeyPlanner.name(of: 0x08) == "keycode 0x08")
    }
}
