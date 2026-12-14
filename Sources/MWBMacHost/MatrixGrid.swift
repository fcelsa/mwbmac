// Matrice delle macchine ricevuta da Windows, in sola lettura: una riga da quattro o una
// griglia 2×2, con il Mac in evidenza. La matrice si modifica in PowerToys sul PC.

import MWBEdgeLogic
import SwiftUI

struct MatrixGrid: View {
    let matrix: MachineMatrix
    let localName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if matrix.twoRows {
                VStack(spacing: 6) {
                    HStack(spacing: 6) { cell(0); cell(1) }
                    HStack(spacing: 6) { cell(2); cell(3) }
                }
            } else {
                HStack(spacing: 6) { ForEach(0..<MachineMatrix.size, id: \.self) { cell($0) } }
            }
            Text(matrix.circle ? L("Wraps around: the last machine leads back to the first.")
                               : L("No wrap around."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func cell(_ index: Int) -> some View {
        let name = matrix.slots[index]
        let isMac = !name.isEmpty && MachineMatrix.sameMachine(name, localName)
        let shape = RoundedRectangle(cornerRadius: 6)
        return Text(verbatim: name.isEmpty ? "—" : name)
            .font(isMac ? .body.bold() : .body)
            .foregroundStyle(name.isEmpty ? Color.secondary : (isMac ? Color.accentColor : Color.primary))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(shape.fill(isMac ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08)))
            .overlay(shape.stroke(isMac ? Color.accentColor : Color.secondary.opacity(0.4),
                                  style: StrokeStyle(lineWidth: isMac ? 1.5 : 1, dash: name.isEmpty ? [3, 3] : [])))
    }
}
