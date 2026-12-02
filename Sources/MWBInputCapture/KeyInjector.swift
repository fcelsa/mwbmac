// Iniezione della tastiera ricevuta dal PC (controllo inverso, docs/controllo-inverso.md §2.3,
// §2.4). Fonte per i pacchetti: PowerToys `Receiver.cs` (ramo `Keyboard`) e
// `InputSimulation.SendKey`: il PC invia il virtual-key Windows e i flag `LLKHF`.
//
// La mappa è l'inversa di `KeyMap` con le stesse impostazioni: a ogni VK corrisponde il
// tasto del Mac che, nella direzione Mac → PC, produrrebbe quel VK. Così i modificatori si
// scambiano in modo simmetrico (Ctrl del PC → ⌘ con le impostazioni predefinite) e i tasti
// di punteggiatura passano per la posizione fisica, quindi AltGr + tasto sul PC e ⌥ destro +
// stesso tasto sul Mac danno lo stesso carattere con i layout italiani.
//
// I modificatori sono tenuti qui e scritti esplicitamente nei flag di ogni evento: macOS
// non ricava lo stato dei modificatori dagli eventi sintetici in modo affidabile.
// Tutti gli eventi portano il marcatore di `SystemLock`. Tutto sul thread principale.

import AppKit
import CoreGraphics
import IOKit
import IOKit.hidsystem
import MWBProtocol

/// Virtual-key Windows → keycode macOS, inversa di `KeyMap`.
public struct ReverseKeyMap: Sendable {
    private struct Key: Hashable, Sendable {
        let vk: Int32
        let extended: Bool
    }

    private var exact: [Key: UInt16] = [:]
    private var byVK: [Int32: UInt16] = [:]

    public init(keyMap: KeyMap) {
        // I modificatori prima, poi gli altri tasti; a parità di VK vince il primo trovato.
        let modifiers: [UInt16] = [MacKey.shift, MacKey.rightShift, MacKey.command, MacKey.rightCommand,
                                   MacKey.control, MacKey.rightControl, MacKey.option, MacKey.rightOption]
        // Sulle tastiere ANSI il tasto 0x0A non esiste: la sua posizione è quella di 0x32.
        let others = (UInt16(0)...UInt16(0x7F)).filter {
            !KeyMap.isModifier($0) && (keyMap.isISOKeyboard || $0 != MacKey.isoSection)
        }
        for code in modifiers + others {
            guard let key = keyMap.windowsKey(forMacKeyCode: code), !ReverseKeyMap.excluded.contains(key.vk) else { continue }
            let k = Key(vk: key.vk, extended: key.extended)
            if exact[k] == nil { exact[k] = code }
            if byVK[key.vk] == nil { byVK[key.vk] = code }
        }
        // VK generici (senza lato): li invia il PC in alcune sequenze; valgono come sinistri.
        for (generic, left) in [(ReverseKeyMap.vkShift, VK.lShift), (ReverseKeyMap.vkControl, VK.lControl),
                                (ReverseKeyMap.vkMenu, VK.lMenu)] {
            if let code = byVK[left] { byVK[generic] = code }
        }
    }

    /// Keycode macOS per il VK; prima con il flag `EXTENDED` esatto (Invio del tastierino),
    /// poi per il solo VK (tasti di navigazione del tastierino con Bloc Num spento).
    public func macKeyCode(vk: Int32, extended: Bool) -> UInt16? {
        exact[Key(vk: vk, extended: extended)] ?? byVK[vk]
    }

    static let vkShift: Int32 = 0x10
    static let vkControl: Int32 = 0x11
    static let vkMenu: Int32 = 0x12
    /// Gestiti a parte (Bloc Maiusc, tasti multimediali) o senza senso sul Mac (Bloc Num:
    /// sul Mac quella posizione è "Clear").
    static let excluded: Set<Int32> = [VK.capital, VK.numLock, VK.volumeMute, VK.volumeDown, VK.volumeUp]
}

/// Cosa iniettare per un tasto ricevuto.
public enum PlannedKey: Equatable {
    /// Tasto normale; `autorepeat` per le ripetizioni (il PC invia "giù" ripetuti).
    case key(code: UInt16, down: Bool, autorepeat: Bool, flags: CGEventFlags)
    /// Modificatore: evento `flagsChanged` con i flag già aggiornati.
    case modifier(code: UInt16, flags: CGEventFlags)
    /// Bloc Maiusc: macOS ne cambia lo stato, non riceve pressioni.
    case capsLockToggle
    /// Tasto multimediale (`NX_KEYTYPE_*`), come i tasti funzione della tastiera Apple.
    case media(type: Int32, down: Bool)
}

/// Traduzione dei pacchetti `Keyboard` in eventi del Mac, senza effetti (per i test).
public struct KeyPlanner {
    public var map: ReverseKeyMap
    /// Tasti del Mac premuti dal PC e non ancora rilasciati, modificatori compresi.
    public private(set) var pressed = Set<UInt16>()
    /// Ctrl sinistro con `LLKHF_ALTDOWN` in attesa: se il pacchetto successivo è Alt destro
    /// è il Ctrl fittizio che Windows aggiunge ad AltGr e va scartato (§2.4).
    private var pendingAltGrControl = false
    private var fakeControlDown = false

    public init(map: ReverseKeyMap) {
        self.map = map
    }

    /// Flag dei modificatori premuti, con i bit "di lato" che alcune app distinguono.
    public var modifierFlags: CGEventFlags {
        var flags = CGEventFlags()
        for code in pressed {
            guard let bits = KeyPlanner.modifierBits[code] else { continue }
            flags.insert(CGEventFlags(rawValue: bits.independent | bits.side))
        }
        return flags
    }

    public mutating func plan(vk: Int32, flags: Int32) -> [PlannedKey] {
        let down = flags & LLKHF.up == 0
        let extended = flags & LLKHF.extended != 0
        var result: [PlannedKey] = []

        // AltGr: Ctrl sinistro fittizio (con ALTDOWN) subito seguito da Alt destro.
        if pendingAltGrControl {
            pendingAltGrControl = false
            if vk == VK.rMenu && down {
                fakeControlDown = true
            } else {
                result += keyEvents(vk: VK.lControl, extended: false, down: true)
            }
        }
        if vk == VK.lControl && down && flags & KeyPlanner.altDown != 0 && !pressedVK(VK.lControl) {
            pendingAltGrControl = true
            return result
        }
        // Rilascio del Ctrl fittizio: mai iniettato, niente da rilasciare.
        if vk == VK.lControl && !down && fakeControlDown {
            fakeControlDown = false
            return result
        }

        if vk == VK.capital {
            if down && !capsHeld { result.append(.capsLockToggle) }
            capsHeld = down
            return result
        }
        if let type = KeyPlanner.mediaKeys[vk] {
            result.append(.media(type: type, down: down))
            return result
        }
        return result + keyEvents(vk: vk, extended: extended, down: down)
    }

    private var capsHeld = false

    private func pressedVK(_ vk: Int32) -> Bool {
        guard let code = map.macKeyCode(vk: vk, extended: false) else { return false }
        return pressed.contains(code)
    }

    private mutating func keyEvents(vk: Int32, extended: Bool, down: Bool) -> [PlannedKey] {
        guard let code = map.macKeyCode(vk: vk, extended: extended) else { return [] }
        if KeyPlanner.modifierBits[code] != nil {
            // La ripetizione dei modificatori tenuti premuti non cambia nulla.
            if down == pressed.contains(code) { return [] }
            if down { pressed.insert(code) } else { pressed.remove(code) }
            return [.modifier(code: code, flags: modifierFlags)]
        }
        if down {
            let repeated = pressed.contains(code)
            pressed.insert(code)
            return [.key(code: code, down: true, autorepeat: repeated, flags: modifierFlags.union(KeyPlanner.extraFlags(code)))]
        }
        // Un rilascio senza pressione (iniziata prima del controllo) non si inietta.
        guard pressed.remove(code) != nil else { return [] }
        return [.key(code: code, down: false, autorepeat: false, flags: modifierFlags.union(KeyPlanner.extraFlags(code)))]
    }

    /// Rilascia tutto: prima i tasti normali, poi i modificatori.
    public mutating func releaseAll() -> [PlannedKey] {
        pendingAltGrControl = false
        fakeControlDown = false
        capsHeld = false
        var result: [PlannedKey] = []
        for code in pressed.sorted() where KeyPlanner.modifierBits[code] == nil {
            pressed.remove(code)
            result.append(.key(code: code, down: false, autorepeat: false, flags: modifierFlags.union(KeyPlanner.extraFlags(code))))
        }
        for code in pressed.sorted() {
            pressed.remove(code)
            result.append(.modifier(code: code, flags: modifierFlags))
        }
        return result
    }

    // MARK: Tabelle

    /// Nome leggibile di un tasto del Mac per il log (diagnosi dei tasti rilasciati).
    public static func name(of code: UInt16) -> String {
        if let name = names[code] { return name }
        return String(format: "keycode 0x%02X", code)
    }

    private static let names: [UInt16: String] = [
        MacKey.command: "left ⌘", MacKey.rightCommand: "right ⌘", MacKey.shift: "left ⇧",
        MacKey.rightShift: "right ⇧", MacKey.option: "left ⌥", MacKey.rightOption: "right ⌥",
        MacKey.control: "left ⌃", MacKey.rightControl: "right ⌃", 0x24: "Return", 0x30: "Tab",
        0x31: "Space", 0x33: "Delete", 0x35: "Esc", 0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
    ]

    /// `LLKHF_ALTDOWN`.
    static let altDown: Int32 = 0x20

    /// Bit indipendenti dal lato (`CGEventFlags`) e bit del lato (`NX_DEVICE…KEYMASK`).
    static let modifierBits: [UInt16: (independent: UInt64, side: UInt64)] = [
        MacKey.shift: (CGEventFlags.maskShift.rawValue, 0x02),
        MacKey.rightShift: (CGEventFlags.maskShift.rawValue, 0x04),
        MacKey.control: (CGEventFlags.maskControl.rawValue, 0x01),
        MacKey.rightControl: (CGEventFlags.maskControl.rawValue, 0x2000),
        MacKey.option: (CGEventFlags.maskAlternate.rawValue, 0x20),
        MacKey.rightOption: (CGEventFlags.maskAlternate.rawValue, 0x40),
        MacKey.command: (CGEventFlags.maskCommand.rawValue, 0x08),
        MacKey.rightCommand: (CGEventFlags.maskCommand.rawValue, 0x10),
    ]

    /// Flag che macOS aggiunge da sé ai tasti della tastiera Apple: frecce e tastierino
    /// (`NumericPad`), frecce, navigazione e tasti funzione (`SecondaryFn`).
    static func extraFlags(_ code: UInt16) -> CGEventFlags {
        switch code {
        case 0x7B...0x7E: return [.maskNumericPad, .maskSecondaryFn]
        case 0x72, 0x73, 0x74, 0x75, 0x77, 0x79: return .maskSecondaryFn
        case 0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F,
             0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A: return .maskSecondaryFn
        case 0x41, 0x43, 0x45, 0x4B, 0x4C, 0x4E, 0x51, 0x52...0x59, 0x5B, 0x5C: return .maskNumericPad
        default: return []
        }
    }

    /// VK multimediali → `NX_KEYTYPE_*` (IOKit `ev_keymap.h`).
    static let mediaKeys: [Int32: Int32] = [
        VK.volumeUp: 0,     // NX_KEYTYPE_SOUND_UP
        VK.volumeDown: 1,   // NX_KEYTYPE_SOUND_DOWN
        VK.volumeMute: 7,   // NX_KEYTYPE_MUTE
        0xB3: 16,           // VK_MEDIA_PLAY_PAUSE → NX_KEYTYPE_PLAY
        0xB0: 17,           // VK_MEDIA_NEXT_TRACK → NX_KEYTYPE_NEXT
        0xB1: 18,           // VK_MEDIA_PREV_TRACK → NX_KEYTYPE_PREVIOUS
    ]
}

public final class KeyInjector {
    private var planner: KeyPlanner
    private let source = CGEventSource(stateID: .hidSystemState)

    public init(keyMap: KeyMap) {
        planner = KeyPlanner(map: ReverseKeyMap(keyMap: keyMap))
    }

    /// Modificatori tenuti dal PC, da applicare anche ai clic (⌘-clic dal Ctrl del PC).
    public var modifierFlags: CGEventFlags { planner.modifierFlags }

    /// Tasti del Mac premuti dal PC, per nome (per il log).
    public var pressedKeyNames: [String] { planner.pressed.sorted().map(KeyPlanner.name(of:)) }

    public func apply(vk: Int32, flags: Int32) {
        for planned in planner.plan(vk: vk, flags: flags) { post(planned) }
    }

    /// Rilascia tutto ciò che il PC tiene premuto.
    public func releaseAll() {
        for planned in planner.releaseAll() { post(planned) }
    }

    private func post(_ planned: PlannedKey) {
        switch planned {
        case let .key(code, down, autorepeat, flags):
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
            event.flags = flags.union(Self.lockFlags)
            if autorepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            mark(event).post(tap: .cghidEventTap)
        case let .modifier(code, flags):
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else { return }
            event.type = .flagsChanged
            event.flags = flags.union(Self.lockFlags)
            mark(event).post(tap: .cghidEventTap)
        case .capsLockToggle:
            CapsLock.toggle()
        case let .media(type, down):
            let state = down ? 0xA : 0xB
            guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                                 modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8),
                                                 timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                                 data1: Int((type << 16) | Int32(state << 8)), data2: -1)?.cgEvent else { return }
            mark(event).post(tap: .cghidEventTap)
        }
    }

    /// Bloc Maiusc attivo: senza questo flag le lettere iniettate uscirebbero minuscole.
    private static var lockFlags: CGEventFlags {
        CGEventSource.flagsState(.hidSystemState).intersection(.maskAlphaShift)
    }

    private func mark(_ event: CGEvent) -> CGEvent {
        event.setIntegerValueField(.eventSourceUserData, value: SystemLock.eventMarker)
        return event
    }
}

/// Stato di Bloc Maiusc tramite IOKit: un evento sintetico del tasto non lo cambia.
enum CapsLock {
    static func toggle() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }
        var state = false
        guard IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &state) == KERN_SUCCESS else { return }
        _ = IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), !state)
    }
}
