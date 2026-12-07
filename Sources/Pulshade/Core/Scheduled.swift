import Foundation

/// A message written now to go out later. Text only. It waits in the vault and is sent by this phone when its time
/// comes: nothing is handed to the relay early, so the relay never holds a message it has been told to deliver later.
struct ScheduledMessage: Codable, Identifiable, Equatable {
    var id = UUID()
    var conversation: Conversation.ID
    var text: String
    var sendAt: Date
}

extension AppModel {
    /// The most messages that can be waiting at once, all chats together.
    static let scheduledLimit = 50
    /// The soonest and the furthest ahead a message can be set to go.
    static let scheduleSoonest: TimeInterval = 60
    static let scheduleFurthest: TimeInterval = 365 * 86_400

    /// The messages waiting to go in one chat, soonest first.
    func scheduled(in id: Conversation.ID) -> [ScheduledMessage] {
        (data.scheduled ?? []).filter { $0.conversation == id }.sorted { $0.sendAt < $1.sendAt }
    }

    /// Sets a message to go out at `date`. False if there's nothing to send, the chat can't be posted in, the time has
    /// passed or is too far off, or too many are waiting already.
    @discardableResult
    func schedule(_ text: String, at date: Date, in id: Conversation.ID, now: Date = Date()) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let c = conversation(id), canPost(in: c),
              date > now, date <= now.addingTimeInterval(Self.scheduleFurthest),
              (data.scheduled ?? []).count < Self.scheduledLimit else { return false }
        data.scheduled = (data.scheduled ?? []) + [ScheduledMessage(conversation: id, text: trimmed, sendAt: date)]
        save()
        return true
    }

    /// Takes a waiting message back: it is never sent.
    func cancelScheduled(_ id: UUID) {
        guard data.scheduled?.contains(where: { $0.id == id }) == true else { return }
        data.scheduled?.removeAll { $0.id == id }
        if data.scheduled?.isEmpty == true { data.scheduled = nil }
        save()
    }

    /// Sends a waiting message now instead of at its time.
    func sendScheduledNow(_ id: UUID) {
        guard let one = data.scheduled?.first(where: { $0.id == id }), send(one.text, in: one.conversation) else { return }
        cancelScheduled(id)
    }

    /// Called every tick: sends what has come due. Only while the app is unlocked, so a message set for a time when the
    /// phone was locked or the app closed goes the next time it is opened. One for a chat that is gone is dropped; one
    /// the chat won't take right now (you can't post there at the moment) waits.
    func scheduledTick(now: Date = Date()) {
        guard phase == .unlocked, let waiting = data.scheduled, waiting.contains(where: { $0.sendAt <= now }) else { return }
        var left: [ScheduledMessage] = []
        for one in waiting.sorted(by: { $0.sendAt < $1.sendAt }) {
            guard one.sendAt <= now else { left.append(one); continue }
            guard conversation(one.conversation) != nil else { continue }
            if !send(one.text, in: one.conversation) { left.append(one) }
        }
        guard left != waiting.sorted(by: { $0.sendAt < $1.sendAt }) else { return }
        data.scheduled = left.isEmpty ? nil : left
        save()
    }
}
