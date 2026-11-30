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
        #expect(action(.keyboard, mode: .controlled(pc)) == .notHandled)
        #expect(action(.nextMachine, mode: .remote(pc)) == .notHandled)
    }

    @Test func lastUserWinsWhileTheMacControlsThePC() {
        // Qualcuno usa il mouse del PC mentre il Mac lo controlla.
        #expect(action(.mouse, mode: .remote(pc)) == .takeControl)
        // ByeBye e HideMouse in stato remoto restano al percorso di sempre.
        #expect(action(.byeBye, des: MachineID.all, mode: .remote(pc)) == .notHandled)
        #expect(action(.hideMouse, mode: .remote(pc)) == .notHandled)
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
