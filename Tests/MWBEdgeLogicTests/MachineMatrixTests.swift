import Foundation
import Testing
import MWBProtocol
@testable import MWBEdgeLogic

struct MachineMatrixTests {
    /// Pacchetto `Matrix` come quelli di `SendMachineMatrix`: `Src` = casella 1…4.
    private func matrixPacket(slot: UInt32, name: String, flags: UInt8 = 0) -> Packet {
        var packet = Packet(rawType: PackageType.matrix.rawValue | flags)
        packet.src = slot
        packet.des = MachineID.all
        packet.machineName = name
        return packet
    }

    @Test func oneRowNeighbours() {
        let matrix = MachineMatrix(slots: ["PC1", "mac", "LINUX", ""])
        #expect(matrix.neighbor(of: "mac", toward: .left) == "PC1")
        #expect(matrix.neighbor(of: "mac", toward: .right) == "LINUX")
        #expect(matrix.neighbor(of: "mac", toward: .top) == nil)
        #expect(matrix.neighbor(of: "mac", toward: .bottom) == nil)
        // Ai capi della riga, senza circolarità, non c'è nessuno.
        #expect(matrix.neighbor(of: "PC1", toward: .left) == nil)
        #expect(matrix.neighbor(of: "LINUX", toward: .right) == nil)
    }

    @Test func oneRowWrapsAroundAndSkipsEmptySlots() {
        let matrix = MachineMatrix(slots: ["mac", "", "PC1", ""], circle: true)
        #expect(matrix.neighbor(of: "mac", toward: .right) == "PC1")
        #expect(matrix.neighbor(of: "mac", toward: .left) == "PC1")
        #expect(matrix.neighbor(of: "PC1", toward: .right) == "mac")
    }

    @Test func oneRowSkipsMachinesThatAreNotConnected() {
        // `LiveMachineMatrix`: su una riga le macchine non connesse vengono saltate.
        let matrix = MachineMatrix(slots: ["mac", "PC1", "LINUX", "PC2"])
        #expect(matrix.neighbor(of: "mac", toward: .right, isAvailable: { $0 != "PC1" }) == "LINUX")
        #expect(matrix.neighbor(of: "mac", toward: .right, isAvailable: { _ in false }) == nil)
    }

    @Test func twoRowNeighbours() {
        // mac  PC1
        // LIN  PC2
        let matrix = MachineMatrix(slots: ["mac", "PC1", "LIN", "PC2"], twoRows: true)
        #expect(matrix.edges(of: "mac") == [.right: "PC1", .bottom: "LIN"])
        #expect(matrix.edges(of: "PC2") == [.left: "LIN", .top: "PC1"])
        // Su due righe il vicino è fisso: se non è connesso non si salta oltre.
        #expect(matrix.neighbor(of: "mac", toward: .right, isAvailable: { $0 != "PC1" }) == nil)
    }

    @Test func twoRowsWrapAround() {
        let matrix = MachineMatrix(slots: ["mac", "PC1", "LIN", "PC2"], circle: true, twoRows: true)
        #expect(matrix.edges(of: "mac") == [.left: "PC1", .right: "PC1", .top: "LIN", .bottom: "LIN"])
    }

    @Test func namesMatchLikePowerToys() {
        let matrix = MachineMatrix(slots: [" MAC ", "pc1", "", ""])
        #expect(matrix.slot(of: "mac") == 0)
        #expect(matrix.slot(of: "Mac.local") == 0)
        #expect(matrix.edges(of: "MAC") == [.right: "pc1"])
        #expect(matrix.edges(of: "altro") == nil)
        #expect(matrix.machineNames == ["MAC", "pc1"])
    }

    @Test func assemblerBuildsTheMatrixOnTheFourthSlot() {
        var assembler = MatrixAssembler()
        #expect(assembler.receive(matrixPacket(slot: 1, name: "PC1")) == nil)
        #expect(assembler.receive(matrixPacket(slot: 2, name: "mac")) == nil)
        #expect(assembler.receive(matrixPacket(slot: 3, name: "")) == nil)
        let matrix = assembler.receive(matrixPacket(slot: 4, name: "LINUX", flags: 2 | 4))
        #expect(matrix == MachineMatrix(slots: ["PC1", "mac", "", "LINUX"], circle: true, twoRows: true))
        // Una nuova matrice senza flag: una riga, non circolare.
        _ = assembler.receive(matrixPacket(slot: 1, name: "mac"))
        _ = assembler.receive(matrixPacket(slot: 2, name: "PC1"))
        _ = assembler.receive(matrixPacket(slot: 3, name: ""))
        #expect(assembler.receive(matrixPacket(slot: 4, name: "")) == MachineMatrix(slots: ["mac", "PC1", "", ""]))
    }

    @Test func assemblerIgnoresInvalidSlotsAndOtherPackets() {
        var assembler = MatrixAssembler()
        #expect(assembler.receive(matrixPacket(slot: 0, name: "x")) == nil)
        #expect(assembler.receive(matrixPacket(slot: 5, name: "x")) == nil)
        #expect(assembler.receive(Packet(type: .heartbeat, machineName: "x")) == nil)
    }

    @Test func matrixPacketsSurviveTheWireFormat() throws {
        let packet = matrixPacket(slot: 4, name: "LINUX", flags: 4)
        let decoded = try Packet(bytes: packet.serialized(magic: 0x1234_0000), magic: 0x1234_0000)
        #expect(decoded.type == .matrix)
        #expect(decoded.src == 4 && decoded.machineName == "LINUX" && decoded.rawType & 4 != 0)
    }

    @Test func entryEdgeFromNextMachinePoint() {
        #expect(ScreenEdge.entry(universalX: 200, y: 30000) == .left)
        #expect(ScreenEdge.entry(universalX: 65300, y: 30000) == .right)
        #expect(ScreenEdge.entry(universalX: 30000, y: 100) == .top)
        #expect(ScreenEdge.entry(universalX: 30000, y: 65400) == .bottom)
    }

    @Test func savesAndLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("matrix-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let matrix = MachineMatrix(slots: ["mac", "PC1"], circle: true)
        try matrix.save(to: url)
        #expect(MachineMatrix.load(from: url) == MachineMatrix(slots: ["mac", "PC1", "", ""], circle: true))
        #expect(MachineMatrix.load(from: url.appendingPathExtension("missing")) == nil)
    }

    @Test func followMatrixIsOffByDefault() throws {
        #expect(!Settings().followMatrix)
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"remoteHost":"pc"}"#.utf8))
        #expect(!old.followMatrix)
    }
}
