import SwiftUI

/// What holding a chat in the list asks for: a look at it, and what can be done with it.
struct ChatPeekRequest {
    struct Action: Identifiable {
        let id = UUID()
        var title: String
        var symbol: String
        var destructive = false
        var run: () -> Void
    }

    var id: Conversation.ID
    var actions: [Action]
    /// Opens the chat properly (which is when its messages count as read).
    var open: () -> Void
}

/// Holding a chat in the list: its last messages over the blurred list, with the chat's actions under them.
///
/// It is only a look. Nothing here marks the chat read, sends a read receipt, clears its notifications or starts a
/// disappearing message's timer; those happen when the chat is opened. A message whose timer starts when it is seen is
/// not shown at all, so looking can't be a way to read it without the clock starting. Pictures, videos, voice messages
/// and files are named, not opened, so nothing is unsealed or kept for it. It is drawn inside the app like any other
/// screen (not by iOS's own menu), so the lock screen, the cover in the app switcher and screenshot blocking all apply.
struct ChatPeek: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var request: ChatPeekRequest
    var close: () -> Void
    @State private var shown = false

    /// How many of the newest messages are shown.
    static let depth = 14
    private static let rowHeight: CGFloat = 44

    var body: some View {
        GeometryReader { geo in
            let width = min(geo.size.width - 32, 420)
            let menuHeight = CGFloat(request.actions.count) * Self.rowHeight
            let transcript = max(150, min(400, geo.size.height - 62 - 26 - 12 - menuHeight - 48))
            ZStack {
                Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.28))
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }
                    .opacity(shown ? 1 : 0)
                    .accessibilityLabel("Close preview")
                    .accessibilityAddTraits(.isButton)
                VStack(spacing: 12) {
                    if let c = model.conversation(request.id) {
                        Button { dismiss(); request.open() } label: { card(c, height: transcript) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Preview of \(c.title). Opens the chat")
                    }
                    if !request.actions.isEmpty { menu.frame(width: min(width, 260)) }
                }
                .frame(width: width)
                .scaleEffect(shown || reduceMotion ? 1 : 0.9)
                .opacity(shown ? 1 : 0)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onAppear { withAnimation(.spring(duration: 0.32, bounce: 0.18)) { shown = true } }
        .accessibilityAction(.escape) { dismiss() }
    }

    private func dismiss() {
        withAnimation(.easeOut(duration: 0.18)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { close() }
    }

    // MARK: The chat

    private func card(_ c: Conversation, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Avatar(image: c.avatar ?? (c.kind == .direct ? model.contact(c.members.first ?? "")?.avatar : nil),
                       seed: c.kind == .direct ? (c.members.first ?? c.id.uuidString) : c.id.uuidString,
                       size: 38, symbol: c.kind == .direct ? nil : c.kind.symbol, showsStory: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
                    // Who is typing right now, as the chat list already knows it; looking sends nothing back.
                    let typing = model.typers(in: c.id).map(model.displayName)
                    if !typing.isEmpty {
                        Text(Self.typingLine(typing, direct: c.kind == .direct))
                            .font(.system(size: 12.5)).foregroundStyle(theme.accent).lineLimit(1)
                    } else {
                        Text(c.unread > 0 ? "\(c.unread) unread" : "No new messages")
                            .font(.system(size: 12.5)).foregroundStyle(c.unread > 0 ? theme.accent : Ink.faint)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 62)
            Rectangle().fill(Ink.line).frame(height: 1)
            // The newest messages, from the bottom up; older ones run off the top.
            VStack(spacing: 6) {
                let recent = Array(c.messages.suffix(Self.depth))
                if recent.isEmpty {
                    Text("No messages yet").font(.system(size: 14)).foregroundStyle(Ink.faint).padding(.bottom, height / 2 - 20)
                }
                ForEach(recent) { m in line(m, in: c) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: height, alignment: .bottom)
            .clipped()
            Rectangle().fill(Ink.line).frame(height: 1)
            Text("Preview. Nothing is marked as read until you open the chat.")
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 12)
                .frame(height: 26)
        }
        .background(Ink.base)
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
        .contentShape(.rect(cornerRadius: 18, style: .continuous))
    }

    /// "typing…" in a direct chat; in a group, who: "Ann is typing…", "Ann and Bo are typing…", "Ann and 2 others are typing…".
    static func typingLine(_ names: [String], direct: Bool) -> String {
        guard !direct, let first = names.first else { return "typing…" }
        switch names.count {
        case 1: return "\(first) is typing…"
        case 2: return "\(first) and \(names[1]) are typing…"
        default: return "\(first) and \(names.count - 1) others are typing…"
        }
    }

    /// What a message says here, and whether it's the message's own words or a description of it.
    static func summary(of m: Message) -> (text: String, symbol: String?) {
        // Its timer starts when it's seen, and this isn't seeing it.
        if m.expiresAfter != nil { return ("Disappearing message. Open the chat to read it.", "timer") }
        if let poll = m.poll { return (poll.card.summary, "chart.bar") }
        if !m.text.isEmpty { return (m.text, nil) }
        if m.voice != nil { return ("Voice message", "waveform") }
        if m.video != nil || m.videoFile != nil { return ("Video", "video") }
        if m.image != nil || m.imageFile != nil { return ("Photo", "photo") }
        if m.note != nil { return ("Note", "doc.text") }
        if m.gift != nil { return ("Gift", "gift") }
        if m.attachment != nil || m.awaiting != nil { return ("Attachment", "paperclip") }
        return ("Message", nil)
    }

    @ViewBuilder private func line(_ m: Message, in c: Conversation) -> some View {
        if m.isSystem {
            Text(m.text).font(.system(size: 12)).foregroundStyle(Ink.faint)
                .multilineTextAlignment(.center).lineLimit(2)
                .padding(.vertical, 2)
        } else if model.foldedAsBlocked(m, in: c) {
            bubble(text: "Message from someone you blocked", symbol: "hand.raised", mine: false, described: true, sender: nil)
        } else {
            let summary = Self.summary(of: m)
            bubble(text: summary.text, symbol: summary.symbol, mine: m.isMine, described: summary.symbol != nil,
                   sender: c.kind != .direct && !m.isMine ? model.displayName(m.sender) : nil)
        }
    }

    private func bubble(text: String, symbol: String?, mine: Bool, described: Bool, sender: String?) -> some View {
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: .leading, spacing: 2) {
                if let sender {
                    Text(sender).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(theme.accent).lineLimit(1)
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .medium)) }
                    Text(text).font(.system(size: 15)).italic(described).lineLimit(8)
                        .multilineTextAlignment(.leading)
                }
                .foregroundStyle(mine ? Ink.onAccent : (described ? Ink.dim : Ink.text))
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(mine ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.raised), in: .rect(cornerRadius: 16, style: .continuous))
            if !mine { Spacer(minLength: 48) }
        }
    }

    // MARK: Actions

    private var menu: some View {
        VStack(spacing: 0) {
            ForEach(Array(request.actions.enumerated()), id: \.element.id) { index, action in
                if index > 0 { Rectangle().fill(Ink.line).frame(height: 1) }
                Button {
                    Haptics.tick()
                    dismiss()
                    action.run()
                } label: {
                    HStack {
                        Text(action.title).font(.system(size: 16))
                        Spacer()
                        Image(systemName: action.symbol).font(.system(size: 15, weight: .medium))
                    }
                    .foregroundStyle(action.destructive ? Color.red : Ink.text)
                    .padding(.horizontal, 16)
                    .frame(height: Self.rowHeight - (index > 0 ? 1 : 0))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(Ink.raised, in: .rect(cornerRadius: 14, style: .continuous))
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
    }
}
