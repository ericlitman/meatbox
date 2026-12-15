import SwiftUI

struct ReplacedAnswerNotice: View {
    let lines: [String]
    let reload: () -> Void
    let replace: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Updated on another device", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)
            ForEach(lines.indices, id: \.self) { Text(verbatim: lines[$0]) }
            HStack {
                Button("Start from latest answer", action: reload)
                Button("Replace latest answer", action: replace)
            }
        }
    }
}
