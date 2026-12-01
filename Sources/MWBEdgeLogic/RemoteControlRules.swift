// Regole del controllo inverso (PC → Mac): cosa fare di un pacchetto in arrivo a seconda
// dello stato del Mac. Funzione pura, separata dal `Controller` per poterla verificare.
// Fonte: PowerToys `Receiver.cs` (rami `Mouse`, `HideMouse`), `Event.PrepareToSwitchToMachine`;
// decisioni in docs/controllo-inverso.md §4 e §6.

import CoreGraphics
import Foundation
import MWBProtocol

public enum RemoteControlRules {
    /// Stato del Mac rispetto al controllo.
    public enum Mode: Equatable {
        case local
        /// Il Mac controlla la macchina indicata.
        case remote(UInt32)
        /// La macchina indicata controlla il Mac.
        case controlled(UInt32)
    }

    public enum Action: Equatable {
        /// Non riguarda il controllo inverso: prosegue sul percorso di sempre.
        case notHandled
        /// Pacchetto scartato (controllo rifiutato dopo la scorciatoia di emergenza).
        case drop
        /// Il PC prende il controllo del Mac (o lo conferma); se il Mac controllava, torna
        /// prima in locale. Per un `Mouse` l'evento va poi iniettato.
        case takeControl
        /// Il PC controlla già il Mac: iniettare.
        case inject
        /// Il PC lascia il Mac: rilasciare tutto e tornare in locale.
        case release
    }

    /// - Parameters:
    ///   - enabled: opzione `acceptRemoteControl`.
    ///   - localID: MachineId del Mac.
    ///   - refused: dopo la scorciatoia di emergenza il Mac rifiuta l'input del PC fino al
    ///     prossimo `MachineSwitched`.
    public static func action(for type: PackageType?, src: UInt32, des: UInt32, localID: UInt32,
                              mode: Mode, refused: Bool, enabled: Bool) -> Action {
        // Spento: tutto come prima, nessun pacchetto cambia percorso.
        // `ByeBye` va a tutte le macchine (255), il resto al Mac.
        guard enabled, let type, des == localID || (des == MachineID.all && type == .byeBye) else { return .notHandled }
        switch type {
        case .machineSwitched:
            // Passaggio esplicito del PC al Mac: chiude anche un rifiuto in corso.
            return .takeControl
        case .mouse:
            if refused { return .drop }
            // "Chi riceve input smette di controllare altri" (`Receiver.cs`): anche un Mouse
            // senza MachineSwitched, o mentre il Mac controlla il PC, porta al controllo.
            return mode == .controlled(src) ? .inject : .takeControl
        case .keyboard:
            // I tasti non prendono il controllo: valgono solo mentre il PC controlla il Mac
            // con il mouse (in PowerToys il cambio macchina lo fa il mouse o una scorciatoia
            // che il PC gestisce da sé, seguita da `MachineSwitched`).
            if refused { return .drop }
            return mode == .controlled(src) ? .inject : .notHandled
        case .hideMouse, .byeBye:
            return mode == .controlled(src) ? .release : .notHandled
        default:
            return .notHandled
        }
    }
}

/// Ritorno al PC in modo relativo ("Move mouse relatively" attivo sul PC): è la macchina
/// controllata a rilevare il bordo e a chiedere il cambio con `NextMachine`
/// (`Receiver.cs`, ramo `Mouse` → `MoveToMyNeighbourIfNeeded` → `Common.SendNextMachine`).
/// In modo assoluto decide il PC e questo rilevatore non viene mai interpellato.
///
/// Stesso bordo, ritardo, resistenza, porzione attiva e angoli del bordo del Mac, così il
/// passaggio si sente uguale qualunque mouse muova il cursore. Non valgono il modificatore
/// (la tastiera del PC non è ancora iniettata) né il blocco con app a tutto schermo: come
/// in PowerToys, il cursore del PC non deve restare intrappolato sul Mac.
public struct ControlledReturn {
    private var detector: EdgeDetector
    private var lastSent: TimeInterval = -1_000
    /// `Common.SendNextMachine`: al massimo un `NextMachine` ogni 100 ms.
    static let minimumInterval: TimeInterval = 0.1

    public init(detector: EdgeDetector) {
        self.detector = detector
        // All'ingresso il cursore del PC compare a ridosso del bordo: si arma solo dopo che
        // se ne è allontanato, per non rimbalzare subito al PC.
        self.detector.disarm()
    }

    /// Da chiamare all'ingresso nello stato controllato.
    public mutating func reset() {
        detector.disarm()
        lastSent = -1_000
    }

    /// Posizione lungo il bordo (0…1) quando il cursore iniettato spinge oltre il bordo
    /// verso il PC abbastanza a lungo: è il momento di inviare `NextMachine`.
    public mutating func update(position: CGPoint, deltaX: Double, deltaY: Double,
                                displays: [CGRect], now: TimeInterval) -> Double? {
        guard let fraction = detector.update(position: position, deltaX: deltaX, deltaY: deltaY,
                                             displays: displays, now: now),
              now - lastSent >= ControlledReturn.minimumInterval else { return nil }
        lastSent = now
        return fraction
    }

    /// `NextMachine` per il PC che controlla: `Des` = controllore, `WheelDelta` = macchina a
    /// cui passare (il PC stesso), X/Y = punto d'arrivo 0…65535 sul desktop del PC, appena
    /// dentro il bordo verso il Mac (`MoveLeft`/`MoveRight`, `ConvertToUniversalValue`).
    public func nextMachinePacket(controller: UInt32, next: UInt32, fraction: Double) -> Packet {
        let entry = detector.entryPoint(fraction: fraction)
        var packet = Packet(type: .nextMachine, des: controller)
        packet.mouse = MouseData(x: entry.x, y: entry.y, wheelDelta: Int32(truncatingIfNeeded: next), flags: 0)
        return packet
    }
}
