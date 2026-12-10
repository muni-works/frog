import SwiftUI

/// The context ring; click it for how full the context is and to compact it.
struct ContextButton: View {
    let conversation: Conversation
    let status: Status
    @State private var shown = false

    private var fraction: Double {
        guard let used = status.contextTokens, status.contextWindow > 0 else { return 0 }
        return min(1, Double(used) / Double(status.contextWindow))
    }

    private var codexPlan: CodexPlan? {
        guard status.model.hasPrefix("codex/") else { return nil }
        return conversation.turns.reversed().compactMap { $0.usage?.codexPlan }.first
    }

    #if os(macOS)
    private static let explainer = "Summarizes the conversation so far to free up room (⇧⌘K)."
    #else
    private static let explainer = "Summarizes the conversation so far to free up room."
    #endif

    var body: some View {
        Button { shown.toggle() } label: {
            ContextRing(status: status).hoverPlate(h: 4, v: 4)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $shown, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Context").font(.headline)
                    Spacer()
                    Text("\(Int(fraction * 100))%").font(.headline.monospacedDigit())
                        .foregroundStyle(fraction > 0.8 ? .red : fraction > 0.6 ? .orange : .primary)
                }
                ProgressView(value: fraction)
                    .tint(fraction > 0.8 ? .red : fraction > 0.6 ? .orange : .accentColor)
                Text("\((status.contextTokens ?? 0).tokens) of \(status.contextWindow.tokens) tokens")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let plan = codexPlan {
                    Divider()
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Codex plan").font(.headline)
                        Text(plan.planType.capitalized).font(.callout).foregroundStyle(.secondary)
                        if let primary = plan.primary { limitRow("Primary", primary) }
                        if let secondary = plan.secondary { limitRow("Secondary", secondary) }
                        if let credits = plan.credits {
                            Text("Credits: \(credits)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        if [plan.primary, plan.secondary].compactMap({ $0 }).contains(where: { $0.usedPercent >= 100 }), plan.credits != nil {
                            Label("Using credits", systemImage: "exclamationmark.circle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                Divider()
                Button {
                    shown = false
                    conversation.compact()
                } label: {
                    Label("Compact Now", systemImage: "arrow.down.right.and.arrow.up.left")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(conversation.busy || conversation.turns.isEmpty)
                Text(Self.explainer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(width: 260)
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            .presentationBackground(Color.windowBackground)
            #endif
        }
        .help("Context: \(Int(fraction * 100))% used")
    }

    @ViewBuilder
    private func limitRow(_ title: String, _ limit: CodexLimit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(limit.usedPercent))% used").monospacedDigit()
            }.font(.caption)
            ProgressView(value: min(1, max(0, limit.usedPercent / 100)))
                .tint(limit.usedPercent >= 100 ? .orange : .accentColor)
            if let resetsAt = limit.resetsAt {
                Text("resets in \(Self.remaining(until: resetsAt))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private static func remaining(until timestamp: Int64) -> String {
        let seconds = max(0, Int(timestamp - Date().timeIntervalSince1970))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        return "\(days)d \(hours)h"
    }
}
