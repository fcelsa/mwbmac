import CoreGraphics
import Foundation
import Testing
import MWBProtocol
@testable import MWBEdgeLogic

/// Regole del controllo inverso: opzione spenta, conflitti, rifiuto, rilascio.
struct RemoteControlRulesTests {
    let mac: UInt32 = 2222
    let pc: UInt32 = 1111

    private func action(_ type: PackageType, des: UInt32? = nil, mode: RemoteControlRules.Mode,
                        refused: Bool = false, enabled: Bool = true) -> RemoteControlRules.Action {
        RemoteControlRules.action(for: type, src: pc, des: des ?? mac, localID: mac, mode: mode,
                                  refused: refused, enabled: enabled)
    }

    @Test func disabledOptionKeepsTheOldPath() {
        for type in [PackageType.machineSwitched, .mouse, .hideMouse, .byeBye] {
            for mode in [RemoteControlRules.Mode.local, .remote(pc), .controlled(pc)] {
                #expect(action(type, mode: mode, enabled: false) == .notHandled)
            }
        }
    }

    @Test func thePCTakesControl() {
        #expect(action(.machineSwitched, mode: .local) == .takeControl)
        #expect(action(.mouse, mode: .local) == .takeControl)
        #expect(action(.mouse, mode: .controlled(pc)) == .inject)
        // Pacchetti per altre macchine o tipi estranei: percorso di sempre.
        #expect(action(.mouse, des: 3333, mode: .local) == .notHandled)
        #expect(action(.mouse, des: 3333, mode: .controlled(pc)) == .notHandled)
        #expect(action(.nextMachine, mode: .remote(pc)) == .notHandled)
    }

    @Test func lastUserWinsWhileTheMacControlsThePC() {
        // Qualcuno usa il mouse del PC mentre il Mac lo controlla.
        #expect(action(.mouse, mode: .remote(pc)) == .takeControl)
        // ByeBye e HideMouse in stato remoto restano al percorso di sempre.
        #expect(action(.byeBye, des: MachineID.all, mode: .remote(pc)) == .notHandled)
        #expect(action(.hideMouse, mode: .remote(pc)) == .notHandled)
    }

    @Test func keysOnlyWhileThePCControlsTheMac() {
        #expect(action(.keyboard, mode: .controlled(pc)) == .inject)
        // I tasti da soli non prendono il controllo: percorso di sempre (blocco schermo).
        #expect(action(.keyboard, mode: .local) == .notHandled)
        #expect(action(.keyboard, mode: .remote(pc)) == .notHandled)
        // Tasti a ALL (scorciatoia di blocco premuta due volte sul PC): mai iniettati.
        #expect(action(.keyboard, des: MachineID.all, mode: .controlled(pc)) == .notHandled)
        #expect(action(.keyboard, mode: .controlled(pc), refused: true) == .drop)
        #expect(action(.keyboard, mode: .controlled(pc), enabled: false) == .notHandled)
    }

    @Test func emergencyRefusalLastsUntilTheNextSwitch() {
        #expect(action(.mouse, mode: .local, refused: true) == .drop)
        #expect(action(.machineSwitched, mode: .local, refused: true) == .takeControl)
    }

    @Test func thePCLeavesTheMac() {
        #expect(action(.hideMouse, mode: .controlled(pc)) == .release)
        #expect(action(.byeBye, des: MachineID.all, mode: .controlled(pc)) == .release)
        #expect(action(.hideMouse, mode: .local) == .notHandled)
        // HideMouse da un'altra macchina non chiude il controllo del PC.
        #expect(RemoteControlRules.action(for: .hideMouse, src: 4444, des: mac, localID: mac,
                                          mode: .controlled(pc), refused: false, enabled: true) == .notHandled)
    }

    @Test func optionIsOffByDefaultAndForOldSettingsFiles() throws {
        #expect(!Settings().acceptRemoteControl)
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"remoteHost":"winpc"}"#.utf8))
        #expect(!old.acceptRemoteControl)
    }
}

/// Modo relativo: il Mac rileva il bordo verso il PC e chiede il ritorno con `NextMachine`.
struct ControlledReturnTests {
    let display = [CGRect(x: 0, y: 0, width: 1512, height: 982)]

    /// PC a sinistra, ritardo 50 ms, resistenza 120 punti, nessun angolo escluso.
    private func makeReturn(delay: TimeInterval = 0.05, resistance: Double = 120) -> ControlledReturn {
        ControlledReturn(detector: EdgeDetector(edge: .left, delay: delay, resistance: resistance))
    }

    /// Spinte di 40 punti verso sinistra a 8 ms l'una, a metà altezza.
    private func push(_ r: inout ControlledReturn, times: Int, from start: TimeInterval) -> Double? {
        var result: Double?
        for i in 0..<times {
            let step = r.update(position: CGPoint(x: 0, y: 491), deltaX: -40, deltaY: 0,
                                displays: display, now: start + Double(i) * 0.008)
            if let step { result = step }
        }
        return result
    }

    @Test func noBounceRightAfterTheEntry() {
        var r = makeReturn()
        // Il cursore del PC entra sul bordo sinistro e continua a spingere: niente ritorno.
        #expect(push(&r, times: 30, from: 1) == nil)
        // Si allontana dal bordo: il rilevamento si arma.
        let away = r.update(position: CGPoint(x: 300, y: 491), deltaX: 40, deltaY: 0, displays: display, now: 2)
        #expect(away == nil)
        // Ora la spinta oltre il bordo restituisce la posizione lungo il bordo.
        let fraction = push(&r, times: 10, from: 3)
        #expect(fraction != nil)
        #expect(abs((fraction ?? 0) - 0.5) < 0.01)
    }

    @Test func resistanceAndDelayApply() {
        var r = makeReturn()
        _ = r.update(position: CGPoint(x: 300, y: 491), deltaX: 1, deltaY: 0, displays: display, now: 1)
        // Due spinte da 40 (80 punti, 8 ms): sotto resistenza e ritardo.
        #expect(push(&r, times: 2, from: 2) == nil)
        var fresh = makeReturn()
        _ = fresh.update(position: CGPoint(x: 300, y: 491), deltaX: 1, deltaY: 0, displays: display, now: 1)
        #expect(push(&fresh, times: 10, from: 2) != nil)
    }

    @Test func atMostOneNextMachineEvery100ms() {
        var r = makeReturn(delay: 0, resistance: 0)
        _ = r.update(position: CGPoint(x: 300, y: 491), deltaX: 1, deltaY: 0, displays: display, now: 1)
        let first = r.update(position: CGPoint(x: 0, y: 491), deltaX: -40, deltaY: 0, displays: display, now: 2)
        let second = r.update(position: CGPoint(x: 0, y: 491), deltaX: -40, deltaY: 0, displays: display, now: 2.06)
        let third = r.update(position: CGPoint(x: 0, y: 491), deltaX: -40, deltaY: 0, displays: display, now: 2.2)
        #expect(first != nil)
        #expect(second == nil)
        #expect(third != nil)
    }

    @Test func resetDisarmsAgain() {
        var r = makeReturn(resistance: 0)
        _ = r.update(position: CGPoint(x: 300, y: 491), deltaX: 1, deltaY: 0, displays: display, now: 1)
        r.reset()
        #expect(push(&r, times: 20, from: 2) == nil)
    }

    @Test func nextMachinePacketAsPowerToysExpects() {
        let r = makeReturn()
        let packet = r.nextMachinePacket(controller: 1111, next: 987654321, fraction: 0.25)
        #expect(packet.type == .nextMachine)
        #expect(packet.des == 1111)
        // Arrivo appena dentro il bordo destro del PC (il Mac è alla sua destra).
        #expect(packet.mouse.x == 65535 - 400)
        #expect(packet.mouse.y == Int32((0.25 * 65535).rounded()))
        #expect(packet.mouse.wheelDelta == 987654321)
        // Sopravvive alla serializzazione (pacchetto da 64 byte con i dati del mouse).
        let bytes = packet.serialized(magic: 0x1234_5678)
        let decoded = try? Packet(bytes: bytes, magic: 0x1234_5678)
        #expect(decoded?.type == .nextMachine)
        #expect(decoded?.mouse.wheelDelta == 987654321)
    }
}
