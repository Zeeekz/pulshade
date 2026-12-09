import CryptoKit
import Foundation
#if canImport(PulshadeShared)
import PulshadeShared
#endif
import SwiftUI

// Pinned messages and polls: what they are, the rules for taking a change from someone else, and sending your own.

// MARK: - Pinned messages

/// One message's pin in a chat: on, or taken away again. A mark that is off is kept for a while so an older "pin" that
/// turns up late (sent again, or read out of order) doesn't bring the pin back.
struct PinMark: Codable, Equatable {
    /// The message.
    var id: UUID
    /// Who made this change: a fingerprint, or "me".
    var by: String
    /// Orders the changes to this message (milliseconds): the higher one counts, and at the same stamp it stays unpinned.
    var stamp: UInt64
    var on: Bool
}

extension Conversation {
    /// The most messages pinned in one chat. Pinning one more lets the oldest pin go.
    static let maxPins = 20
    /// The most marks kept, pins taken away included, so what a chat holds about pins stays small whatever is sent.
    static let maxPinMarks = 60

    /// The messages pinned now, newest pin first.
    var pinnedMessages: [PinMark] {
        (pins ?? []).filter(\.on).sorted { ($0.stamp, $0.id.uuidString) > ($1.stamp, $1.id.uuidString) }
    }

    func isPinned(_ message: UUID) -> Bool {
        pins?.contains { $0.id == message && $0.on } == true
    }

    /// Takes a change to one message's pin. Only for a message that is in this chat (and isn't one of the app's own
    /// notes), and only if it is newer than the change held for it: the higher stamp wins, and at the same stamp the
    /// message stays unpinned, so every phone ends up with the same answer whatever order the changes arrive in.
    /// Past `maxPins` the oldest pins are let go, the same ones on every phone. False when nothing changed.
    @discardableResult
    mutating func applyPin(_ message: UUID, on: Bool, stamp: UInt64, by: String) -> Bool {
        guard messages.contains(where: { $0.id == message && !$0.isSystem }) else { return false }
        var marks = pins ?? []
        if let at = marks.firstIndex(where: { $0.id == message }) {
            let held = marks[at]
            guard stamp > held.stamp || (stamp == held.stamp && held.on && !on) else { return false }
            marks[at] = PinMark(id: message, by: by, stamp: stamp, on: on)
        } else {
            marks.append(PinMark(id: message, by: by, stamp: stamp, on: on))
        }
        // The oldest pins past the limit go. Their marks stay, turned off at the stamp they had, so the same "pin"
        // read again later doesn't bring one back on this phone alone.
        let live = marks.filter(\.on).sorted { ($0.stamp, $0.id.uuidString) > ($1.stamp, $1.id.uuidString) }
        for extra in live.dropFirst(Self.maxPins) {
            if let at = marks.firstIndex(where: { $0.id == extra.id }) { marks[at].on = false }
        }
        // And the oldest of the pins taken away, past what is worth remembering.
        if marks.count > Self.maxPinMarks {
            let off = marks.filter { !$0.on }.sorted { ($0.stamp, $0.id.uuidString) < ($1.stamp, $1.id.uuidString) }
            let going = Set(off.prefix(marks.count - Self.maxPinMarks).map(\.id))
            marks.removeAll { going.contains($0.id) }
        }
        guard marks != (pins ?? []) else { return false }
        pins = marks
        return true
    }

    /// A pin goes with its message: called after messages were taken out of the chat (unsent, deleted, timed out).
    mutating func dropPinsOfMissingMessages() {
        guard let marks = pins else { return }
        let here = Set(messages.map(\.id))
        let kept = marks.filter { here.contains($0.id) }
        if kept.count != marks.count { pins = kept.isEmpty ? nil : kept }
    }

    /// Whether you may pin and unpin here, by your role alone: anyone in a direct chat, the owner and admins in a
    /// group, staff who can post in a channel. Never in a broadcast list, a message request or Announcements.
    var rolePins: Bool {
        switch kind {
        case .direct: isRequest != true
        case .group: amAdmin
        case .channel: !isAnnouncements && amAdmin && canPost("me")
        case .broadcast: false
        }
    }
}

extension GroupSettings {
    /// Whether a post that pins or unpins counts from this key: the owner and admins in a group, staff who can post in
    /// a channel.
    func canPin(_ key: Data) -> Bool {
        guard isMember(key), isAdmin(key) else { return false }
        return kind != .channel || canPost(key)
    }
}

// MARK: - Polls

/// A poll as it travels in a message (`WireMessage.poll`): the question, what can be answered, and whether more than
/// one answer may be chosen.
struct PollCard: Codable, Equatable {
    var question: String
    var options: [String]
    var multiple: Bool

    static let maxQuestion = 255
    static let maxOption = 100
    static let minOptions = 2
    static let maxOptions = 10

    /// A poll from what someone typed: the question and each option trimmed and put on one line, empty option rows
    /// left out. Nil if what is left isn't a poll (see `cleaned`).
    static func make(question: String, options: [String], multiple: Bool) -> PollCard? {
        PollCard(question: question, options: options.map(oneLine).filter { !$0.isEmpty }, multiple: multiple).cleaned
    }

    /// This card tidied (trimmed, each part on one line), or nil if it breaks a limit: a question of 1 to 255
    /// characters, 2 to 10 options of 1 to 100 characters each, no two options the same. What arrives from someone
    /// else is never trusted to keep to them. The byte limits are for characters built from endless combining marks.
    var cleaned: PollCard? {
        let question = Self.oneLine(question)
        let options = options.map(Self.oneLine)
        guard (1...Self.maxQuestion).contains(question.count), question.utf8.count <= Self.maxQuestion * 4,
              (Self.minOptions...Self.maxOptions).contains(options.count),
              options.allSatisfy({ (1...Self.maxOption).contains($0.count) && $0.utf8.count <= Self.maxOption * 4 }),
              Set(options.map(Self.folded)).count == options.count else { return nil }
        return PollCard(question: question, options: options, multiple: multiple)
    }

    /// One line, without hidden marks (`ProfileText.strip`): nothing unseen changes how an answer reads or sorts.
    private static func oneLine(_ raw: String) -> String {
        ProfileText.strip(raw).split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// How two options are compared: "Yes", "yes" and a full-width "ｙｅｓ" are the same answer.
    private static func folded(_ option: String) -> String {
        option.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// What a vote names its poll by (`Payload.pollVote`): the first 8 bytes of SHA-256 over whether several answers
    /// are allowed, the question and the options in order, each with its length in front. Taken of the card as it is
    /// kept, which is always a cleaned one.
    var digest: Data {
        var bytes = Data([multiple ? 1 : 0])
        func add(_ text: String) {
            let utf8 = Data(text.utf8)
            withUnsafeBytes(of: UInt32(utf8.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(utf8)
        }
        add(question)
        bytes.append(UInt8(truncatingIfNeeded: options.count))
        options.forEach(add)
        return Data(SHA256.hash(data: bytes).prefix(8))
    }

    /// The poll in plain words: the question, then each option on its own line. This is the message's text, which is
    /// what apps from before polls show, and what search, Copy and Forward use.
    var fallbackText: String {
        ([question] + options.map { "• " + $0 }).joined(separator: "\n")
    }

    /// Whether these are answers this poll allows: each an option's place in the list, none twice, and one at most
    /// unless several are allowed. None at all is allowed too: it takes a vote back.
    func allows(_ choices: [Int]) -> Bool {
        choices.allSatisfy(options.indices.contains) && Set(choices).count == choices.count
            && (multiple || choices.count <= 1)
    }

    /// What stands for a poll where only a line fits: the chat list, a notification, a quote.
    var summary: String { "Poll: " + question.prefix(100) }
}

/// One person's answer to a poll: the options they chose (none once they took it back) and its order stamp.
struct PollVote: Codable, Equatable {
    var choices: [Int]
    var stamp: UInt64
}

/// A poll in a chat (`Message.poll`): the card, and each person's newest answer by fingerprint, or "me" for yours.
struct Poll: Codable, Equatable {
    var card: PollCard
    var votes: [String: PollVote] = [:]

    /// The most people whose answers are kept: as many as a group can hold.
    static let maxVoters = GroupSettings.maxMembers

    /// Takes one person's answer if the poll allows it and it is newer than the one held for them (the higher stamp
    /// wins; the same stamp changes nothing). Someone new is taken only while there is room, except you. False when
    /// nothing changed.
    @discardableResult
    mutating func apply(_ choices: [Int], stamp: UInt64, by voter: String, limit: Int = Poll.maxVoters) -> Bool {
        guard card.allows(choices) else { return false }
        if let held = votes[voter] {
            guard stamp > held.stamp else { return false }
        } else {
            guard voter == "me" || votes.count < limit else { return false }
        }
        votes[voter] = PollVote(choices: choices.sorted(), stamp: stamp)
        return true
    }

    /// How many people chose each option, in the options' order.
    var tally: [Int] {
        var counts = Array(repeating: 0, count: card.options.count)
        for vote in votes.values {
            for choice in vote.choices where counts.indices.contains(choice) { counts[choice] += 1 }
        }
        return counts
    }

    /// How many people have an answer in (not counting those who took theirs back).
    var voters: Int { votes.values.count { !$0.choices.isEmpty } }

    /// What you chose, if anything.
    var mine: [Int] { votes["me"]?.choices ?? [] }

    /// This poll with only the answers of `people` and your own: what is counted in a group, where someone who was
    /// removed or left no longer has a say.
    func counting(only people: [String]) -> Poll {
        let people = Set(people)
        var counted = self
        counted.votes = votes.filter { $0.key == "me" || people.contains($0.key) }
        return counted
    }
}

extension Conversation {
    /// A poll of this chat as it is counted: in a group, by the people in it now.
    func counted(_ poll: Poll) -> Poll {
        kind == .group ? poll.counting(only: members) : poll
    }
}

// MARK: - Sending and receiving

extension AppModel {
    /// Whether every device of a contact reads pins and votes. Anyone else is sent neither in a direct chat.
    func readsPinsAndPolls(_ contact: Contact) -> Bool {
        !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsPinsAndPolls == true }
    }

    /// The other person in a direct chat, to tell about a pin or a vote. A group or channel is told in its mailbox.
    private func pinAudience(_ convo: Conversation) -> [Contact] {
        guard convo.kind == .direct else { return [] }
        return convo.members.compactMap { contact($0, in: convo.persona) }.filter { !$0.isSelf }
    }

    /// A group or channel that can be posted to at all: it shares a mailbox, and you are in it.
    private func isLive(_ convo: Conversation) -> Bool {
        convo.shared.map { !$0.gone && !$0.joining } ?? false
    }

    /// A stamp for a change of yours: now, and above the one it replaces, so it wins over every change seen so far.
    private func nextStamp(after held: UInt64?) -> UInt64 {
        let held = held ?? 0
        return max(nextProfileStamp(), held == .max ? held : held + 1)
    }

    // MARK: Pins

    /// Whether Pin and Unpin are offered in a chat (`Conversation.rolePins`), and it can still be written to.
    func canPin(in convo: Conversation) -> Bool {
        guard convo.rolePins else { return false }
        return convo.kind == .direct || isLive(convo)
    }

    /// Pins a message for everyone in the chat, or takes its pin away. A friend whose app is from before pins isn't
    /// told: the pin is then kept on this phone, and sent once their app says it reads pins (`tellPinsAndVotes`).
    func setPinned(_ on: Bool, message messageID: UUID, in id: Conversation.ID) {
        guard let i = index(of: id), canPin(in: data.conversations[i]) else { return }
        let stamp = nextStamp(after: data.conversations[i].pins?.first { $0.id == messageID }?.stamp)
        var changed = false
        withAnimation(.snappy) { changed = data.conversations[i].applyPin(messageID, on: on, stamp: stamp, by: "me") }
        guard changed else { return }
        let payload = Payload.pin(message: messageID, on: on, stamp: stamp)
        if !postIfGroup(payload, in: id) {
            for member in pinAudience(data.conversations[i]) where readsPinsAndPolls(member) { enqueue(payload, to: member) }
        }
        save()
    }

    /// A pin or unpin from someone else, already checked to be theirs to make in the chat at `i`. One stamped more
    /// than a day ahead of this phone's clock is dropped, so a made-up stamp can't hold a pin in place for good.
    func takePin(_ message: UUID, on: Bool, stamp: UInt64, by fingerprint: String, at i: Int) {
        guard stamp <= Self.latestTimerStamp() else { return }
        withAnimation(.snappy) { _ = data.conversations[i].applyPin(message, on: on, stamp: stamp, by: fingerprint) }
    }

    /// The direct chat a pin or a vote from `sender` is about: only ever their own chat with you, and not while it is
    /// still a message request.
    private func directChat(with sender: Contact) -> Int? {
        guard !sender.isSelf else { return nil }
        return data.conversations.firstIndex {
            $0.kind == .direct && $0.members == [sender.fingerprint] && $0.persona == sender.persona && $0.isRequest != true
        }
    }

    /// A pin or unpin that came over a direct chat: it counts in that chat and nowhere else.
    func receiveDirectPin(_ message: UUID, on: Bool, stamp: UInt64, from sender: Contact) {
        guard let i = directChat(with: sender) else { return }
        takePin(message, on: on, stamp: stamp, by: sender.fingerprint, at: i)
    }

    /// After messages left a chat: their pins go with them.
    func forgetPins(at i: Int) {
        guard data.conversations[i].pins != nil else { return }
        data.conversations[i].dropPinsOfMissingMessages()
    }

    // MARK: Polls

    /// Whether a poll can be made in a chat: a direct chat or a group you can write in. Not a channel (its followers
    /// can't post in its mailbox, so they couldn't answer), a broadcast list or a message request.
    func canPoll(in convo: Conversation) -> Bool {
        guard convo.kind == .group || (convo.kind == .direct && convo.isRequest != true) else { return false }
        return canPost(in: convo)
    }

    /// Whether an answer of yours to a poll in this chat can count: the same chats, as long as you are in them.
    func canVote(in convo: Conversation) -> Bool {
        switch convo.kind {
        case .direct: convo.isRequest != true
        case .group: isLive(convo)
        case .channel, .broadcast: false
        }
    }

    /// Sends a poll as a message. False if it isn't one (see `PollCard.cleaned`) or can't be sent here.
    @discardableResult
    func sendPoll(question: String, options: [String], multiple: Bool, in id: Conversation.ID) -> Bool {
        guard let convo = conversation(id), canPoll(in: convo),
              let card = PollCard.make(question: question, options: options, multiple: multiple) else { return false }
        return send(card.fallbackText, poll: card, in: id)
    }

    /// Answers a poll, changes your answer, or (with nothing chosen) takes it back. A friend whose app is from before
    /// polls isn't told: your answer is then kept on this phone, and sent once their app says it reads votes.
    func vote(_ choices: [Int], on messageID: UUID, in id: Conversation.ID) {
        guard let i = index(of: id), canVote(in: data.conversations[i]),
              let m = data.conversations[i].messages.firstIndex(where: { $0.id == messageID }),
              var poll = data.conversations[i].messages[m].poll else { return }
        let stamp = nextStamp(after: poll.votes["me"]?.stamp)
        guard poll.apply(choices, stamp: stamp, by: "me"), let mine = poll.votes["me"] else { return }
        withAnimation(.snappy) { data.conversations[i].messages[m].poll = poll }
        let payload = Payload.pollVote(message: messageID, choices: mine.choices, card: poll.card.digest, stamp: stamp)
        if !postIfGroup(payload, in: id) {
            for member in pinAudience(data.conversations[i]) where readsPinsAndPolls(member) { enqueue(payload, to: member) }
        }
        save()
    }

    /// An answer to a poll from someone else, already checked to be in the chat at `i`: taken only for a message there
    /// that is a poll, only if it names the card held for that message (`PollCard.digest`), and only if the poll
    /// allows it (`Poll.apply`). One stamped more than a day ahead is dropped, like a pin.
    func takeVote(_ message: UUID, choices: [Int], card: Data, stamp: UInt64, by fingerprint: String, at i: Int) {
        guard choices.count <= PollCard.maxOptions, stamp <= Self.latestTimerStamp(),
              let m = data.conversations[i].messages.firstIndex(where: { $0.id == message }),
              var poll = data.conversations[i].messages[m].poll, poll.card.digest == card,
              poll.apply(choices, stamp: stamp, by: fingerprint) else { return }
        withAnimation(.snappy) { data.conversations[i].messages[m].poll = poll }
    }

    /// An answer that came over a direct chat: it counts in that chat and nowhere else.
    func receiveDirectVote(_ message: UUID, choices: [Int], card: Data, stamp: UInt64, from sender: Contact) {
        guard let i = directChat(with: sender) else { return }
        takeVote(message, choices: choices, card: card, stamp: stamp, by: sender.fingerprint, at: i)
    }

    /// The poll a received message carries, if it is one this chat takes: a card within the limits, in a direct chat
    /// or a group, on a message with nothing else in it. Anything else is left as its text.
    func receivedPoll(_ wire: WireMessage, in convo: Conversation) -> Poll? {
        guard let card = wire.poll?.cleaned, convo.kind == .group || (convo.kind == .direct && convo.isRequest != true),
              wire.image == nil, wire.voice == nil, wire.clip == nil, wire.attachment == nil, wire.note == nil,
              wire.mediaFollows == nil else { return nil }
        return Poll(card: card)
    }

    /// In a direct chat: the friend's name, if their app is from before polls and so can't answer one. Only once
    /// their app has been heard from, so nothing is said about a friend whose first message is still on its way.
    func peerNeedingUpdateToVote(in convo: Conversation) -> String? {
        guard convo.kind == .direct, let fp = convo.members.first, let peer = contact(fp, in: convo.persona), !peer.isSelf,
              peer.devices.contains(where: { $0.readsFrames == true && $0.readsPinsAndPolls != true }) else { return nil }
        return peer.displayName
    }

    /// A friend's app has just said it reads pins and votes (it was updated): what you pinned, unpinned and answered
    /// in your chat with them while it couldn't goes to them now, so both phones show the same. Each carries the stamp
    /// it was made with, so anything they already have changes nothing. Done once for each of their devices
    /// (`DeviceLink.toldPinsAndVotes`), whatever is read from them afterwards.
    func tellPinsAndVotes(to friend: Contact) {
        guard readsPinsAndPolls(friend), let c = contactIndex(friend.fingerprint, friend.persona),
              data.contacts[c].devices.contains(where: { $0.toldPinsAndVotes != true }) else { return }
        for d in data.contacts[c].devices.indices { data.contacts[c].devices[d].toldPinsAndVotes = true }
        guard let i = directChat(with: friend) else { return }
        let convo = data.conversations[i]
        for mark in convo.pins ?? [] where mark.by == "me" {
            enqueue(.pin(message: mark.id, on: mark.on, stamp: mark.stamp), to: friend)
        }
        for message in convo.messages {
            guard let poll = message.poll, let mine = poll.votes["me"] else { continue }
            enqueue(.pollVote(message: message.id, choices: mine.choices, card: poll.card.digest, stamp: mine.stamp), to: friend)
        }
    }

    /// A device's app said it reads pins and votes, on something of its that was opened and not read before. Only ever
    /// turned on from what arrives: an old envelope sent again can't turn it off and have the next one turn it on.
    func notePinsRead(_ opened: Envelope.Opened, from fp: String, persona: UUID?, device: Data) {
        guard opened.readsPinsAndPolls, let i = contactIndex(fp, persona),
              let d = data.contacts[i].devices.firstIndex(where: { $0.id == device }),
              data.contacts[i].devices[d].readsPinsAndPolls != true else { return }
        data.contacts[i].devices[d].readsPinsAndPolls = true
        // Their app was updated: what was pinned and answered here meanwhile reaches them now.
        if !data.contacts[i].isSelf { tellPinsAndVotes(to: data.contacts[i]) }
    }
}
