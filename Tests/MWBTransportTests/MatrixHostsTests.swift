import Foundation
import Network
import Testing
import MWBProtocol
@testable import MWBTransport

/// Il Mac si collega anche alle macchine della matrice ricevuta da Windows, oltre al PC
/// configurato: qui una sessione senza PC configurato raggiunge la "macchina Linux" solo
/// tramite `setMatrixHosts`, e riceve da lei i pacchetti `Matrix`.
@Suite(.serialized)
struct MatrixHostsTests {
    @Test func connectsToMatrixMachinesAndReceivesTheMatrix() async {
        let port: UInt16 = 25411
        let linux = Session(configuration: .init(localName: "linux-finta", machineID: 3333,
                                                 securityKey: "MwbEncryptionTestKey1234", remoteHost: nil,
                                                 basePort: port - 1, listenPort: port))
        let mac = Session(configuration: .init(localName: "mac-finto", machineID: 2222,
                                               securityKey: "MwbEncryptionTestKey1234", remoteHost: nil,
                                               basePort: port - 1, listenPort: nil,
                                               heartbeatInterval: 1, reconnectInterval: 0.5))
        linux.log.sink = { _ in }
        mac.log.sink = { _ in }
        let lock = NSLock()
        var names: [String] = []
        linux.onMachineConnected = { _ in
            for (slot, name) in ["mac-finto", "linux-finta", "", ""].enumerated() {
                var packet = Packet(rawType: PackageType.matrix.rawValue | (slot == 3 ? 4 : 0))
                packet.des = MachineID.all
                packet.machineName = name
                // `Src` = casella: lo imposta la sessione, quindi qui si prova solo il nome.
                linux.send(packet)
            }
        }
        mac.onPacket = { packet in
            guard packet.type == .matrix else { return }
            lock.lock()
            names.append(packet.machineName)
            lock.unlock()
        }
        linux.start()
        mac.start()
        // Il Mac stesso viene escluso; l'indirizzo numerico non prova anche ".local".
        mac.setMatrixHosts(["mac-finto", "127.0.0.1"])
        let deadline = Date().addingTimeInterval(10)
        var received: [String] = []
        while Date() < deadline {
            lock.lock()
            received = names
            lock.unlock()
            if received.count == 4 { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(mac.connectedMachines.map(\.name) == ["linux-finta"])
        #expect(received == ["mac-finto", "linux-finta", "", ""])
        mac.stop()
        linux.stop()
    }

    @Test func shortNamesIgnoreDomainAndCase() {
        #expect(Session.shortName(" Linux.local ") == "linux")
        #expect(Session.shortName("PC") == "pc")
    }
}
