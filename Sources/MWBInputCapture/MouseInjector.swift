// Iniezione del mouse ricevuto dal PC (controllo inverso, docs/controllo-inverso.md).
// Fonte per il significato dei pacchetti: PowerToys `Receiver.cs` (ramo `Mouse`) e
// `InputSimulation.SendMouse` / `MoveMouseRelative`.
//
// Tutti gli eventi generati portano il marcatore di `SystemLock` in `eventSourceUserData`:
// il tap dell'app li lascia passare senza interpretarli (niente rilevamento del bordo,
// niente inoltro al PC). Tutto sul thread principale.

import AppKit
import CoreGraphics
import Foundation
import MWBProtocol

/// Coordinate del PC → punto sul desktop del Mac.
public enum DesktopMapper {
    /// Modo assoluto: 0…65535 sull'intero desktop (unione dei display), come `SendMouse`
    /// su Windows, che usa `DesktopBounds`. Il punto viene poi portato su un display.
    public static func point(x: Int32, y: Int32, displays: [CGRect]) -> CGPoint? {
        guard let union = displays.first.map({ displays.dropFirst().reduce($0) { $0.union($1) } }) else { return nil }
        let fx = Double(min(max(x, 0), 65535)) / 65535
        let fy = Double(min(max(y, 0), 65535)) / 65535
        let raw = CGPoint(x: union.minX + fx * union.width, y: union.minY + fy * union.height)
        return clamp(raw, to: displays)
    }

    /// Il punto se cade su un display, altrimenti il punto più vicino del display più
    /// vicino (desktop irregolari: display di altezze diverse, zone vuote).
    public static func clamp(_ point: CGPoint, to displays: [CGRect]) -> CGPoint {
        var best = point
        var bestDistance = Double.infinity
        for display in displays {
            // L'ultimo punto valido è a un punto dal bordo destro e inferiore.
            let x = min(max(point.x, display.minX), display.maxX - 1)
            let y = min(max(point.y, display.minY), display.maxY - 1)
            let distance = Double((x - point.x) * (x - point.x) + (y - point.y) * (y - point.y))
            if distance == 0 { return CGPoint(x: x, y: y) }
            if distance < bestDistance {
                bestDistance = distance
                best = CGPoint(x: x, y: y)
            }
        }
        return best
    }
}

/// Conteggio dei clic per il doppio e triplo clic: Windows invia solo giù/su, macOS vuole
/// `clickState` sugli eventi.
public struct ClickCounter {
    public var interval: TimeInterval
    /// Distanza massima fra due clic dello stesso gruppo, in punti.
    public var tolerance: Double = 4
    private var last: (button: Int, time: TimeInterval, point: CGPoint, count: Int)?

    public init(interval: TimeInterval) {
        self.interval = interval
    }

    /// Da chiamare a ogni pressione; restituisce il numero del clic (1, 2, 3…).
    public mutating func press(button: Int, at point: CGPoint, now: TimeInterval) -> Int {
        var count = 1
        if let last, last.button == button, now - last.time <= interval,
           abs(last.point.x - point.x) <= tolerance, abs(last.point.y - point.y) <= tolerance {
            count = last.count + 1
        }
        last = (button, now, point, count)
        return count
    }

    /// Numero del clic in corso per il rilascio.
    public func current(button: Int) -> Int {
        guard let last, last.button == button else { return 1 }
        return last.count
    }
}

/// Spostamento relativo appena iniettato: serve al rilevamento del bordo in modo relativo,
/// dove è il Mac a decidere il ritorno al PC (`NextMachine`).
public struct InjectedMovement: Equatable {
    /// Posizione del cursore dopo lo spostamento, già riportata su un display.
    public var position: CGPoint
    /// Spostamento richiesto dal PC, in pixel del PC applicati come punti.
    public var deltaX: Double
    public var deltaY: Double
}

public final class MouseInjector {
    /// Pulsanti premuti dal PC e non ancora rilasciati (0 sinistro, 1 destro, 2 centrale,
    /// 3 e 4 laterali).
    public private(set) var pressedButtons = Set<Int>()
    private var clicks = ClickCounter(interval: NSEvent.doubleClickInterval)
    /// Resti della rotella sotto la tacca (rotelle ad alta risoluzione: meno di 120).
    private var wheelRemainder = (vertical: Int32(0), horizontal: Int32(0))
    private let source = CGEventSource(stateID: .hidSystemState)
    /// Modificatori tenuti dal PC (`KeyInjector`): Ctrl+clic del PC → ⌘-clic sul Mac.
    /// Vuoto: gli eventi restano con i flag che dà il sistema.
    public var modifierFlags: CGEventFlags = []

    public init() {}

    /// Applica un pacchetto `Mouse` ricevuto. `displays` in coordinate globali.
    /// Restituisce lo spostamento se il pacchetto era un movimento relativo.
    @discardableResult
    public func apply(_ data: MouseData, displays: [CGRect]) -> InjectedMovement? {
        let now = ProcessInfo.processInfo.systemUptime
        let current = CGEvent(source: nil)?.location ?? .zero
        for event in events(for: data, current: current, displays: displays, now: now) {
            event.post(tap: .cghidEventTap)
        }
        return Self.relativeMovement(for: data, current: current, displays: displays)
    }

    /// Movimento relativo (delta ±100000) → posizione di arrivo e delta; `nil` per il modo
    /// assoluto, dove il ritorno lo decide il PC, e per clic e rotella.
    static func relativeMovement(for data: MouseData, current: CGPoint, displays: [CGRect]) -> InjectedMovement? {
        guard data.flags == WM.mouseMove, RelativeMouse.isRelative(x: data.x, y: data.y), !displays.isEmpty else { return nil }
        let dx = Double(RelativeMouse.decode(data.x))
        let dy = Double(RelativeMouse.decode(data.y))
        let position = DesktopMapper.clamp(CGPoint(x: current.x + dx, y: current.y + dy), to: displays)
        return InjectedMovement(position: position, deltaX: dx, deltaY: dy)
    }

    /// Rilascia tutti i pulsanti premuti dal PC, nel punto in cui si trova il cursore.
    public func releaseAll() {
        let current = CGEvent(source: nil)?.location ?? .zero
        for event in releaseEvents(at: current) {
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: Costruzione degli eventi (senza effetti, per i test)

    func events(for data: MouseData, current: CGPoint, displays: [CGRect], now: TimeInterval) -> [CGEvent] {
        let relative = RelativeMouse.isRelative(x: data.x, y: data.y)
        switch data.flags {
        case WM.mouseMove:
            let target: CGPoint?
            if relative {
                target = Self.relativeMovement(for: data, current: current, displays: displays)?.position
            } else {
                target = DesktopMapper.point(x: data.x, y: data.y, displays: displays)
            }
            guard let target else { return [] }
            return [moveEvent(to: target, from: current)].compactMap { $0 }
        case WM.lButtonDown: return buttonEvent(0, down: true, at: current, now: now)
        case WM.lButtonUp: return buttonEvent(0, down: false, at: current, now: now)
        case WM.rButtonDown: return buttonEvent(1, down: true, at: current, now: now)
        case WM.rButtonUp: return buttonEvent(1, down: false, at: current, now: now)
        case WM.mButtonDown: return buttonEvent(2, down: true, at: current, now: now)
        case WM.mButtonUp: return buttonEvent(2, down: false, at: current, now: now)
        // `WheelDelta` dice quale laterale: XBUTTON1 = 1, XBUTTON2 = 2.
        case WM.xButtonDown: return buttonEvent(data.wheelDelta == 2 ? 4 : 3, down: true, at: current, now: now)
        case WM.xButtonUp: return buttonEvent(data.wheelDelta == 2 ? 4 : 3, down: false, at: current, now: now)
        case WM.mouseWheel: return wheelEvent(vertical: data.wheelDelta, horizontal: 0)
        case WM.mouseHWheel: return wheelEvent(vertical: 0, horizontal: data.wheelDelta)
        default: return []
        }
    }

    func releaseEvents(at point: CGPoint) -> [CGEvent] {
        let buttons = pressedButtons.sorted()
        return buttons.flatMap { buttonEvent($0, down: false, at: point, now: ProcessInfo.processInfo.systemUptime) }
    }

    private func moveEvent(to target: CGPoint, from current: CGPoint) -> CGEvent? {
        // Con un pulsante premuto macOS vuole un evento di trascinamento, altrimenti le
        // app non vedono il drag (selezioni, finestre spostate).
        let type: CGEventType
        let button: CGMouseButton
        if pressedButtons.contains(0) {
            (type, button) = (.leftMouseDragged, .left)
        } else if pressedButtons.contains(1) {
            (type, button) = (.rightMouseDragged, .right)
        } else if let other = pressedButtons.min() {
            (type, button) = (.otherMouseDragged, CGMouseButton(rawValue: UInt32(other)) ?? .center)
        } else {
            (type, button) = (.mouseMoved, .left)
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: target,
                                  mouseButton: button) else { return nil }
        // Delta coerenti per le app che li leggono (giochi, editor 3D).
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64((target.x - current.x).rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64((target.y - current.y).rounded()))
        return marked(event)
    }

    private func buttonEvent(_ number: Int, down: Bool, at point: CGPoint, now: TimeInterval) -> [CGEvent] {
        // Un rilascio senza pressione (pressione persa o già rilasciata) non si inietta.
        if !down && !pressedButtons.contains(number) { return [] }
        let type: CGEventType
        let button: CGMouseButton
        switch number {
        case 0: (type, button) = (down ? .leftMouseDown : .leftMouseUp, .left)
        case 1: (type, button) = (down ? .rightMouseDown : .rightMouseUp, .right)
        default: (type, button) = (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(number)) ?? .center)
        }
        let count = down ? clicks.press(button: number, at: point, now: now) : clicks.current(button: number)
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: button) else { return [] }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        if number >= 2 { event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number)) }
        if down { pressedButtons.insert(number) } else { pressedButtons.remove(number) }
        return [marked(event)]
    }

    /// Windows: +120 per tacca in avanti (contenuto verso l'alto), `HWHEEL` +120 verso
    /// destra. macOS: righe positive = in alto; asse 2 positivo = a sinistra.
    private func wheelEvent(vertical: Int32, horizontal: Int32) -> [CGEvent] {
        wheelRemainder.vertical += vertical
        wheelRemainder.horizontal += horizontal
        let lines = wheelRemainder.vertical / WM.wheelDelta
        let columns = wheelRemainder.horizontal / WM.wheelDelta
        wheelRemainder.vertical -= lines * WM.wheelDelta
        wheelRemainder.horizontal -= columns * WM.wheelDelta
        guard lines != 0 || columns != 0,
              let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                  wheel1: lines, wheel2: -columns, wheel3: 0) else { return [] }
        return [marked(event)]
    }

    private func marked(_ event: CGEvent) -> CGEvent {
        if !modifierFlags.isEmpty { event.flags = modifierFlags }
        event.setIntegerValueField(.eventSourceUserData, value: SystemLock.eventMarker)
        return event
    }
}
