import SwiftUI

// What the agent on this Mac is doing right now, or did before it stopped.
struct Step: Equatable {
    let text: String, said: Bool
    static func list(_ value: Any?) -> [Step] {
        (value as? [[String: Any]] ?? []).compactMap { step in (step["text"] as? String).map { Step(text: $0, said: step["said"] as? Bool ?? false) } }
    }
}

struct StepsView: View {
    let steps: [Step], live: Bool
    @State private var all = false
    private var shown: [Step] { all ? steps : Array(steps.suffix(4)) }
    var body: some View {
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if !live { Text("What it did last").font(.callout.weight(.semibold)).foregroundStyle(.secondary) }
                ForEach(Array(shown.enumerated()), id: \.offset) { index, step in
                    Text(verbatim: step.text)
                        .font(step.said ? .callout : .system(.caption, design: .monospaced))
                        .foregroundStyle(live && index == shown.count - 1 ? .primary : .secondary)
                        .lineLimit(step.said ? 3 : 1).truncationMode(.tail).help(step.text).textSelection(.enabled)
                }
                if steps.count > 4 { Button(all ? "Show fewer steps" : "Show \(steps.count - 4) earlier") { all.toggle() }.buttonStyle(.link).font(.callout) }
            }.padding(.top, 2).accessibilityElement(children: .contain).accessibilityLabel(live ? "What your agent is doing" : "What your agent did last")
        }
    }
}
