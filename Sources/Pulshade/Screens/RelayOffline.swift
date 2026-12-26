import SwiftUI

/// A thin strip along the top of the app while PULSHADE can't talk to its server: while it first reaches it
/// after unlocking, and whenever it can't get through after that. The chats stay
/// open either way, anything sent waits in the outbox, and the strip goes once the server answers.
struct ConnectionStrip: View {
    /// Brings back what has to be agreed to before anything connects.
    var review: () -> Void = {}

    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            if model.asksBeforeConnecting {
                Text("Not connected").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.dim)
                Button("Connect…", action: review)
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.accent)
            } else if model.relayUnreachable {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(.orange)
                Text(branded: "Can't reach the server · Retrying…")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.dim)
                Button { Task { await model.retryRelay() } } label: {
                    if model.retryingRelay { ProgressView().controlSize(.mini) } else { Text("Retry") }
                }
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
                .disabled(model.retryingRelay)
            } else {
                ProgressView().controlSize(.small)
                Text("Connecting…").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.dim)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}
