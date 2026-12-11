import Foundation

/// A request to search inside one chat, and the search itself. It reads the messages already open in memory; the words
/// are never saved and nothing is sent.
struct ChatFind: Equatable {
    var conversation: Conversation.ID
    var query: String
    /// A message to open at.
    var target: UUID?

    /// The messages whose text has every word of `query`, oldest first, whatever the case or accents. Notices the app
    /// wrote itself aren't messages, and ones `hidden` says are folded away (from someone blocked) aren't searched.
    static func hits(_ query: String, in messages: [Message], hidden: (Message) -> Bool = { _ in false }) -> [UUID] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        return messages.filter { m in
            !m.isSystem && !m.text.isEmpty && !hidden(m)
                && words.allSatisfy { m.text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }.map(\.id)
    }
}
