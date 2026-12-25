import SwiftUI

/// Links in chat leave Pulshade (and Tor), so every one of them is confirmed first, with the host it really goes to
/// shown, the same as links on a profile.
extension View {
    /// Asks before opening `url`. Set it to a link to ask; it is cleared when answered.
    func confirmsExternalLink(_ url: Binding<URL?>) -> some View {
        confirmationDialog(LinkPreviews.openable(url.wrappedValue) == nil ? "Link not opened" : "Leave Pulshade?",
                           isPresented: Binding(get: { url.wrappedValue != nil }, set: { if !$0 { url.wrappedValue = nil } }),
                           presenting: url.wrappedValue) { link in
            if let safe = LinkPreviews.openable(link) {
                Button("Open \(safe.host() ?? "link")") { Platform.open(safe) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { link in
            if let safe = LinkPreviews.openable(link) {
                Text("This goes to \(safe.host() ?? "a website"). Pulshade can't protect you there.\n\(String(safe.absoluteString.prefix(120)))")
            } else {
                Text("This isn't a plain web address, so Pulshade won't open it.")
            }
        }
    }

    /// Taps on links inside text (rather than on a button) go through the same question.
    /// `held`: the text is being held for its menu, and letting go isn't a tap on the link under the finger.
    func confirmsLinkTaps(held: Bool = false) -> some View { modifier(LinkTapGate(held: held)) }
}

private struct LinkTapGate: ViewModifier {
    @Environment(AppModel.self) private var model
    var held: Bool
    @State private var asking: URL?
    /// `held` as it is now. The text can keep the action below from an earlier drawing, so the action asks this.
    @State private var now = Now()

    private final class Now { var held = false }

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                if now.held { return .discarded }
                // Pulshade's own links stay in Pulshade: a name or invite opens its screen, which asks before anything.
                if WebLinks.parse(url) != nil { model.open(url) } else { asking = url }
                return .handled
            })
            .onChange(of: held, initial: true) { now.held = held }
            .confirmsExternalLink($asking)
    }
}
