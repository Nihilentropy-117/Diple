import DipleCore
import SwiftUI

/// What the app did and what went wrong, newest first. For working out a failure after the fact.
struct LogView: View {
    @Environment(\.theme) private var theme

    @State private var lines: [String] = []
    @State private var confirmClear = false

    var body: some View {
        List {
            if lines.isEmpty {
                Text("Nothing logged yet.")
                    .foregroundStyle(.secondary)
                    .listRowBackground(theme.surface)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .listRowBackground(theme.surface)
                    .listRowSeparatorTint(theme.separator)
            }
        }
        .listStyle(.plain)
        .themedScreen()
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: lines.reversed().joined(separator: "\n")) {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(lines.isEmpty)
                .accessibilityLabel("Share the log")
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(lines.isEmpty)
                .accessibilityLabel("Clear the log")
            }
        }
        .confirmationDialog("Clear the log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                AppLog.shared.clear()
                reload()
            }
        }
        .onAppear { reload() }
        .refreshable { reload() }
    }

    private func reload() {
        lines = AppLog.shared.entries.reversed()
    }
}
