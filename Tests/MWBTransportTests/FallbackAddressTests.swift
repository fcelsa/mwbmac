import Foundation
import Network
import Testing
import MWBProtocol
@testable import MWBTransport

/// Ripiego sull'ultimo indirizzo noto del PC quando il nome configurato non si risolve,
/// e indirizzo numerico esposto per il menu solo quando la connessione non passa dal nome.
@Suite(.serialized)
struct FallbackAddressTests {
    private static let key = "MwbEncryptionTestKey1234"

    /// Il "PC" ascolta su `pcPort` e si collega al Mac su `macPort`, come PowerToys.
    private func makePC(pcPort: UInt16, macPort: UInt16) -> Session {
        let pc = Session(configuration: .init(localName: "pc-finto", machineID: 1111, securityKey: Self.key,
                                              remoteHost: "127.0.0.1", basePort: macPort - 1, listenPort: pcPort,
                                              heartbeatInterval: 1, reconnectInterval: 0.5))
        pc.log.sink = { _ in }
        return pc
    }

    private func makeMac(host: String, pcPort: UInt16, macPort: UInt16?) -> Session {
        let mac = Session(configuration: .init(localName: "mac-finto", machineID: 2222, securityKey: Self.key,
                                               remoteHost: host, basePort: pcPort - 1, listenPort: macPort,
                                               heartbeatInterval: 1, reconnectInterval: 0.5))
        mac.log.sink = { _ in }
        return mac
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    @Test func unresolvableNameFallsBackToTheLastKnownAddress() async {
        // `.invalid` non si risolve mai (RFC 2606): come il DNS che ha perso il record.
        let pc = makePC(pcPort: 25121, macPort: 25122)
        let mac = makeMac(host: "pc-finto.invalid", pcPort: 25121, macPort: 25122)
        pc.start()
        mac.start()
        // Il PC si collega al Mac; il Mac impara l'indirizzo e lo usa per la connessione uscente.
        let fellBack = await waitUntil(timeout: 15) { mac.trustedOutgoing.viaFallback }
        #expect(fellBack)
        #expect(mac.connectedMachines.map(\.name) == ["pc-finto"])
        #expect(mac.numericAddress(of: 1111) == "127.0.0.1")
        mac.stop()
        pc.stop()
    }

    @Test func resolvedNameShowsNoAddress() async {
        let pc = makePC(pcPort: 25123, macPort: 25124)
        let mac = makeMac(host: "localhost", pcPort: 25123, macPort: 25124)
        pc.start()
        mac.start()
        let connected = await waitUntil(timeout: 15) { mac.trustedOutgoing.exists }
        #expect(connected)
        #expect(!mac.trustedOutgoing.viaFallback)
        #expect(mac.numericAddress(of: 1111) == nil)
        mac.stop()
        pc.stop()
    }

    @Test func numericHostShowsTheAddress() async {
        let pc = makePC(pcPort: 25125, macPort: 25126)
        let mac = makeMac(host: "127.0.0.1", pcPort: 25125, macPort: nil)
        pc.start()
        mac.start()
        let connected = await waitUntil(timeout: 15) { mac.trustedOutgoing.exists }
        #expect(connected)
        #expect(mac.numericAddress(of: 1111) == "127.0.0.1")
        mac.stop()
        pc.stop()
    }

    @Test func numericHostsAreRecognized() {
        #expect(Session.isNumeric("192.168.1.73"))
        #expect(Session.isNumeric("fe80::1"))
        #expect(!Session.isNumeric("primeghost"))
        #expect(!Session.isNumeric("primeghost.local"))
    }
}
