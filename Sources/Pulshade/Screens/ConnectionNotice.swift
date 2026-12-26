import SwiftUI

/// Shown once to someone who used Tor in an older build, before anything connects: Tor is gone, what that shows the server,
/// and a yes or a not now. See `Connection`.
struct ConnectionNotice: View {
    var agree: () -> Void
    /// Puts it off: Pulshade stays offline. Nil where there is nothing to read without a connection (signing in).
    var later: (() -> Void)?

    var body: some View {
        OnboardingPage(title: "Tor has been removed",
                       subtitle: "PULSHADE now connects straight to its server. Nothing connects until you say so.", back: nil) {
            VStack(alignment: .leading, spacing: 20) {
                line("eye", "The server sees your IP address, and roughly where you are. If you have personas, it can tell they're on the same phone.")
                line("wifi", "Your internet provider can see that you use PULSHADE. A VPN hides both, but the VPN company sees them instead.")
                line("lock", "Your messages stay end-to-end encrypted, and your friends never see your IP address.")
            }
            .padding(20)
            .background(Ink.surface, in: .rect(cornerRadius: 16))
        } actions: {
            Button("Connect directly", action: agree)
                .buttonStyle(PrimaryButtonStyle())
            if let later {
                Button("Not now", action: later)
                    .font(.system(size: 16))
                    .buttonStyle(.plain)
                    .foregroundStyle(Ink.dim)
                    .frame(minHeight: 44)
            }
        }
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(Ink.dim).frame(width: 26)
            Text(branded: text).font(.system(size: 16)).foregroundStyle(Ink.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
