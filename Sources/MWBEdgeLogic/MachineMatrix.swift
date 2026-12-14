// Matrice delle macchine di Mouse Without Borders, così come la comunica Windows.
// Fonte: PowerToys `MachineStuff.SendMachineMatrix` / `UpdateMachineMatrix` (pacchetti
// `Matrix`) e `MoveRight` / `MoveLeft` / `MoveUp` / `MoveDown` (vicini). Vedi
// docs/matrice.md.
//
// Sul filo la matrice viaggia in quattro pacchetti `Matrix` a ALL, uno per casella:
// `Src` = numero della casella (1…4, non il mittente), `MachineName` = nome della macchina
// (vuoto se la casella è libera). Il quarto porta i flag: `MatrixSwapFlag` (2) = circolare,
// `MatrixTwoRowFlag` (4) = due righe. PowerToys li invia all'avvio, quando la matrice
// cambia nelle impostazioni e quando una macchina nuova entra nel pool.

import Foundation
import MWBProtocol

public struct MachineMatrix: Codable, Equatable, Sendable {
    /// `MachineStuff.MAX_MACHINE`.
    public static let size = 4

    /// Nomi delle caselle 1…4; stringa vuota = casella libera. Su due righe le caselle
    /// sono disposte 1 2 / 3 4.
    public private(set) var slots: [String]
    /// Dall'ultima macchina si passa alla prima ("Wrap mouse" di PowerToys).
    public var circle: Bool
    /// Griglia 2×2 invece di una riga da quattro.
    public var twoRows: Bool

    public init(slots: [String], circle: Bool = false, twoRows: Bool = false) {
        var normalized = slots.prefix(MachineMatrix.size).map { $0.trimmingCharacters(in: .whitespaces) }
        while normalized.count < MachineMatrix.size { normalized.append("") }
        self.slots = normalized
        self.circle = circle
        self.twoRows = twoRows
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(slots: try c.decodeIfPresent([String].self, forKey: .slots) ?? [],
                  circle: try c.decodeIfPresent(Bool.self, forKey: .circle) ?? false,
                  twoRows: try c.decodeIfPresent(Bool.self, forKey: .twoRows) ?? false)
    }

    /// Nessuna macchina nella matrice.
    public var isEmpty: Bool { slots.allSatisfy(\.isEmpty) }

    /// Macchine presenti, nell'ordine delle caselle.
    public var machineNames: [String] { slots.filter { !$0.isEmpty } }

    /// Casella (0…3) della macchina, confrontando i nomi come PowerToys (senza
    /// distinzione di maiuscole) e ignorando un eventuale dominio.
    public func slot(of name: String) -> Int? {
        slots.firstIndex { !$0.isEmpty && MachineMatrix.sameMachine($0, name) }
    }

    public static func sameMachine(_ a: String, _ b: String) -> Bool {
        shortName(a).caseInsensitiveCompare(shortName(b)) == .orderedSame
    }

    static func shortName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.split(separator: ".").first.map(String.init) ?? trimmed
    }

    /// Macchina oltre il bordo `edge` di `name`, come la calcola PowerToys.
    /// - Parameter isAvailable: vero per le macchine raggiungibili (connesse). Su una riga
    ///   PowerToys salta le macchine non connesse (`LiveMachineMatrix`); su due righe il
    ///   vicino è fisso e, se non è connesso, non si passa.
    public func neighbor(of name: String, toward edge: ScreenEdge,
                         isAvailable: (String) -> Bool = { _ in true }) -> String? {
        guard let i = slot(of: name) else { return nil }
        func usable(_ j: Int) -> String? {
            let candidate = slots[j]
            return !candidate.isEmpty && !MachineMatrix.sameMachine(candidate, name) && isAvailable(candidate)
                ? candidate : nil
        }
        if !twoRows {
            switch edge {
            case .right:
                if let found = (i + 1 ..< MachineMatrix.size).compactMap(usable).first { return found }
                return circle ? (0 ..< i).compactMap(usable).first : nil
            case .left:
                if let found = (0 ..< i).reversed().compactMap(usable).first { return found }
                return circle ? (i + 1 ..< MachineMatrix.size).reversed().compactMap(usable).first : nil
            case .top, .bottom:
                return nil
            }
        }
        // Due righe: 0 1 / 2 3.
        let column = i % 2
        let row = i / 2
        switch edge {
        case .right:
            return column == 0 ? usable(i + 1) : (circle ? usable(i - 1) : nil)
        case .left:
            return column == 1 ? usable(i - 1) : (circle ? usable(i + 1) : nil)
        case .bottom:
            return row == 0 ? usable(i + 2) : (circle ? usable(i - 2) : nil)
        case .top:
            return row == 1 ? usable(i - 2) : (circle ? usable(i + 2) : nil)
        }
    }

    /// Bordi di `name` che portano a un'altra macchina, con la macchina; `nil` se `name`
    /// non è nella matrice.
    public func edges(of name: String, isAvailable: (String) -> Bool = { _ in true }) -> [ScreenEdge: String]? {
        guard slot(of: name) != nil else { return nil }
        var result: [ScreenEdge: String] = [:]
        for edge in ScreenEdge.allCases {
            if let target = neighbor(of: name, toward: edge, isAvailable: isAvailable) { result[edge] = target }
        }
        return result
    }

    /// Descrizione per il log: "[mac, pc, -, -] one row" e simili.
    public var summary: String {
        let names = slots.map { $0.isEmpty ? "-" : $0 }.joined(separator: ", ")
        return "[\(names)] \(twoRows ? "two rows" : "one row")\(circle ? ", wrap" : "")"
    }

    // MARK: Persistenza

    /// La matrice ricevuta sta in un file a parte, non in config.json: arriva dalla rete
    /// in qualsiasi momento e non deve scontrarsi con la finestra delle impostazioni.
    public static var defaultURL: URL {
        Settings.defaultURL.deletingLastPathComponent().appendingPathComponent("matrix.json")
    }

    public static func load(from url: URL = MachineMatrix.defaultURL) -> MachineMatrix? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MachineMatrix.self, from: data)
    }

    public func save(to url: URL = MachineMatrix.defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Ricompone la matrice dai quattro pacchetti `Matrix`, come `UpdateMachineMatrix`: le
/// caselle si aggiornano una per volta e la matrice vale quando arriva la quarta.
public struct MatrixAssembler: Sendable {
    /// `PackageType.MatrixSwapFlag` e `MatrixTwoRowFlag`, nel primo byte del pacchetto.
    static let swapFlag: UInt8 = 2
    static let twoRowFlag: UInt8 = 4

    private var pending: [String]

    public init(current: MachineMatrix? = nil) {
        pending = current?.slots ?? Array(repeating: "", count: MachineMatrix.size)
    }

    /// Restituisce la matrice completa all'arrivo della quarta casella; `nil` altrimenti
    /// (anche per un numero di casella non valido, che PowerToys scarta).
    public mutating func receive(_ packet: Packet) -> MachineMatrix? {
        guard packet.type == .matrix, (1...UInt32(MachineMatrix.size)).contains(packet.src) else { return nil }
        let index = Int(packet.src) - 1
        pending[index] = packet.machineName.trimmingCharacters(in: .whitespaces)
        guard index == MachineMatrix.size - 1 else { return nil }
        return MachineMatrix(slots: pending,
                             circle: packet.rawType & MatrixAssembler.swapFlag != 0,
                             twoRows: packet.rawType & MatrixAssembler.twoRowFlag != 0)
    }
}

extension ScreenEdge {
    /// Bordo d'ingresso indicato dal punto 0…65535 di un `NextMachine`: chi lo invia mette
    /// il cursore appena dentro il bordo da cui si entra (`MoveLeft`/`MoveRight`, `JUMP_PIXELS`).
    public static func entry(universalX x: Int32, y: Int32) -> ScreenEdge {
        let fx = Double(min(max(x, 0), 65535)) / 65535
        let fy = Double(min(max(y, 0), 65535)) / 65535
        let distances: [(ScreenEdge, Double)] = [(.left, fx), (.right, 1 - fx), (.top, fy), (.bottom, 1 - fy)]
        return distances.min { $0.1 < $1.1 }!.0
    }
}
