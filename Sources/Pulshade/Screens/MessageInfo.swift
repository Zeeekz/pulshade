import SwiftUI

/// Holding one of your messages and choosing Info: when it was sent, when it reached them and when they read it, as on
/// WhatsApp. The times are noted on this iPhone as each tick arrives (`Message.advance`) and kept in the vault.
///
/// Only a direct chat (or a broadcast, which ticks on the first person to confirm) knows them: a group's or channel's
/// posts go to one shared mailbox and nobody confirms them one by one, so there only the sending time shows.
struct MessageInfoSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let message: UUID
    let conversation: Conversation.ID

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Message info")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Ink.text)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(IconButtonStyle(size: 26))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close")
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Rectangle().fill(Ink.line).frame(height: 1)

            if let c = model.conversation(conversation), let m = c.messages.first(where: { $0.id == message }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(Self.snippet(of: m))
                            .font(.system(size: 15))
                            .foregroundStyle(Ink.onAccent)
                            .lineLimit(4)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(theme.gradient, in: .rect(cornerRadius: 18, style: .continuous))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        let receipts = model.data.security.readReceipts
                        let rows = Self.rows(for: m, in: c.kind, readReceiptsOn: receipts)
                        Card(title: nil, footer: Self.footer(for: c.kind, readReceiptsOn: receipts, waiting: Self.waiting(m))) {
                            ForEach(rows) { row in
                                line(row)
                                if row.id != rows.last?.id { Rectangle().fill(Ink.line).frame(height: 1) }
                            }
                        }
                    }
                    .padding(20)
                }
            } else {
                // Unsent, or it disappeared while this was open.
                Text("This message is no longer here.")
                    .font(.system(size: 14))
                    .foregroundStyle(Ink.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Ink.base)
        .preferredColorScheme(Ink.scheme)
        .presentationDetents([.medium, .large])
    }

    private func line(_ row: Row) -> some View {
        HStack(spacing: 12) {
            StatusTicks(status: row.step, size: 12)
                .foregroundStyle(Ink.faint)
                .frame(width: 22, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text)
                Text(row.when).font(.system(size: 13)).foregroundStyle(Ink.dim)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    struct Row: Identifiable, Equatable {
        var step: MessageStatus
        var title: String
        var when: String
        var id: MessageStatus { step }
    }

    /// What the sheet lists, newest step first, as WhatsApp does. Testable without drawing anything.
    static func rows(for m: Message, in kind: ConversationKind, readReceiptsOn: Bool, now: Date = Date()) -> [Row] {
        let sent = m.sentAt ?? (m.status.rank >= MessageStatus.sent.rank ? m.date : nil)
        let sentRow = Row(step: .sent, title: "Sent", when: sent.map { stamp($0, now: now) } ?? "Waiting to send")
        guard kind == .direct || kind == .broadcast else { return [sentRow] }
        var rows: [Row] = []
        // With read receipts off you don't see theirs either (see `AppModel`), so the row isn't offered at all.
        if readReceiptsOn {
            rows.append(Row(step: .read, title: "Read", when: when(m.readAt, reached: m.status == .read, now: now)))
        }
        rows.append(Row(step: .delivered, title: "Delivered",
                        when: when(m.shownDeliveredAt, reached: m.shownStatus.rank >= MessageStatus.delivered.rank, now: now)))
        rows.append(sentRow)
        return rows
    }

    private static func when(_ date: Date?, reached: Bool, now: Date) -> String {
        if let date { return stamp(date, now: now) }
        // Reached before this iPhone noted times (builds before 24).
        return reached ? "Yes, time not noted" : "Not yet"
    }

    /// Sent and not yet known to have reached them: one tick.
    static func waiting(_ m: Message) -> Bool {
        m.status.rank >= MessageStatus.sent.rank && m.shownStatus.rank < MessageStatus.delivered.rank
    }

    /// Why a message can sit on one tick with nothing wrong. Said of nobody in particular: this iPhone doesn't know
    /// whether a friend uses Tor, and shouldn't.
    static let oneTick = "On the server. If they use Tor, the full pulse comes when they open PULSHADE."

    static func footer(for kind: ConversationKind, readReceiptsOn: Bool, waiting: Bool = false) -> String? {
        let said = footer(for: kind, readReceiptsOn: readReceiptsOn)
        guard waiting, kind == .direct || kind == .broadcast else { return said }
        return [Self.oneTick, said].compactMap { $0 }.joined(separator: " ")
    }

    static func footer(for kind: ConversationKind, readReceiptsOn: Bool) -> String? {
        switch kind {
        case .group, .channel:
            "Posts here go to one shared mailbox, so when each person got or read it isn't known."
        case .broadcast:
            readReceiptsOn ? "Times are for the first person it reached, and the first who read it."
                           : "Times are for the first person it reached. Read times show only with read receipts on."
        case .direct:
            readReceiptsOn ? "Read shows only if they have read receipts on too."
                           : "Read receipts are off, so you don't see when your messages are read either."
        }
    }

    /// "Today, 14:02", "Yesterday, 09:15", or the date for anything older.
    static func stamp(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if cal.isDate(date, inSameDayAs: now) { return "Today, \(time)" }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(time)"
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year()) + ", \(time)"
    }

    private static func snippet(of m: Message) -> String {
        if let poll = m.poll { return poll.card.summary }
        if !m.text.isEmpty { return m.text }
        if m.voice != nil { return "🎤 Voice note" }
        if m.isVideo { return "🎬 Video" }
        if m.image != nil || m.imageFile != nil { return "📷 Photo" }
        if m.attachment != nil { return "📎 File" }
        if m.gift != nil { return "🎁 Gift" }
        if m.note != nil { return "📝 Note" }
        return "Message"
    }
}
