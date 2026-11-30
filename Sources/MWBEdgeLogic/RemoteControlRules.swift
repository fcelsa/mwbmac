// Regole del controllo inverso (PC → Mac): cosa fare di un pacchetto in arrivo a seconda
// dello stato del Mac. Funzione pura, separata dal `Controller` per poterla verificare.
// Fonte: PowerToys `Receiver.cs` (rami `Mouse`, `HideMouse`), `Event.PrepareToSwitchToMachine`;
// decisioni in docs/controllo-inverso.md §4 e §6.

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
        case .hideMouse, .byeBye:
            return mode == .controlled(src) ? .release : .notHandled
        default:
            return .notHandled
        }
    }
}
