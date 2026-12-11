import Foundation
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// One device: its id and the mailbox it reads.
struct DeviceCard: Codable, Equatable {
    var id: Data
    var sendID: Data
    /// What the device calls itself, for your own linked devices.
    var name: String?
    /// A friend's device, between your own devices only: true while it is held ("ask before new devices"), false once
    /// you allowed it on one of them, nil when it was never held (or from an app before this).
    var held: Bool? = nil
    /// The pin of the device's own keys (`DeviceLink.keyPin`), as the device sending this card has it.
    var key: Data? = nil
    /// On a device introducing itself (`Payload.deviceHello`): another device of the same account vouching for it
    /// (`DeviceVouch`). Apps from before send none and ignore it.
    var vouch: DeviceVouch? = nil
}

/// How to reach someone: their public keys and the send id of a mailbox they read.
struct PeerCard: Codable, Equatable {
    var name: String
    var avatar: Data?
    var color: Int?
    var signingKey: Data
    var agreementKey: Data
    var sendID: Data
    /// The relay `sendID` lives on, when it says one (only ever Pulshade's own in the official app).
    var relay: String?
    /// The device `sendID` belongs to.
    var device: Data?
    /// All their devices, when known (in group rosters).
    var devices: [DeviceCard]?
    /// Their post-quantum keys, signed by both signing keys (see `PQCard`). Hello and request cards carry it; apps from
    /// before leave it out, and nothing is read from them any more.
    var pq: PQCard? = nil

}

struct WireMessage: Codable, Equatable {
    var id: UUID
    /// Nil for one-to-one chats; the shared id for groups and channels.
    var conversation: UUID?
    var kind: ConversationKind
    var text: String
    var image: Data?
    var voice: VoiceNote?
    var date: Date
    /// Seconds until it disappears, if the chat has a timer.
    var expiresIn: TimeInterval?
    /// The quoted message; `author` is a fingerprint, never "me".
    var reply: ReplyRef?
    var preview: LinkPreview?
    /// Set on a video: its clip follows in pieces (`storyPart`, under this message's id), and `image` is a still
    /// from it. Apps from before chat videos leave this out and show the still as a photo.
    var clip: ClipInfo?
    /// A note of the sender's profile, as a card (no words in it). Older apps see only `text`.
    var note: NoteCard?
    /// People @-mentioned in a group message. Older apps ignore it and just show the "@Name" text.
    var mentions: [Mention]?
    /// A file on the relay (see `Attachment`). Apps from before it ignore it and show `text`, which names the file.
    var attachment: Attachment?
    /// The sender asks that this isn't forwarded (their setting when they sent it). Pulshade apps don't offer Forward
    /// or Copy on it; nothing can stop a screenshot. Nil means forwarding is fine.
    var noForward: Bool? = nil
    /// Forwarded from another chat. Says nothing about where from, or who wrote it first.
    var forwarded: Bool? = nil
    /// The photo or voice note follows on its own (`Payload.clipBlob`, or in pieces), under this message's id: `image`
    /// is only a tiny preview, and `voice` has its length and waveform but no sound. Only sent to apps that say they
    /// read it (`Envelope.reads` bit 5).
    var mediaFollows: Attachment.Kind? = nil
    /// A poll (`PollCard`): the question and what can be answered. `text` says the same in plain words, which is what
    /// apps from before polls show. Votes travel on their own (`Payload.pollVote`).
    var poll: PollCard? = nil
}

/// One earlier post of a channel, as apps before build 24 handed it to a newcomer (`Payload.channelHistory`), on the
/// word of the staff member who let them in. No longer taken: it could be made up. Kept so that payload still decodes
/// when an older app sends it.
struct ChannelHistoryPost: Codable, Equatable {
    /// The staff member who posted it, by their group key in the channel.
    var author: Data
    var wire: WireMessage
}

/// One earlier post of a group or channel, handed to a newcomer by the admin who let them in (`Payload.groupHistory`):
/// the post as its author signed it in the group's mailbox, so the newcomer checks it against the author's key.
struct SignedHistoryPost: Codable, Equatable {
    /// A `Payload.message`, sealed and signed by its author.
    var post: SignedGroupPost
    /// When its photo, voice note or video followed on its own: the author's signed `Payload.clipBlob` for it. The
    /// newcomer takes the media the admin sends afterwards only if its hash is the one in here.
    var media: SignedGroupPost?
}

enum ChannelHistory {
    /// The most earlier posts a newcomer is handed.
    static let maxPosts = 100
    /// Posts in one hand-over message, and about how many bytes, so each fits easily in an envelope.
    static let perMessage = 20
    static let bytesPerMessage = 300_000
    /// How long after joining a follower takes earlier posts, and fills in their media.
    static let window: TimeInterval = 3600
    static let mediaWindow: TimeInterval = 86_400
    /// Newcomers per channel an hour whose earlier posts come with full photos, voice notes and videos; past it, words
    /// and small previews only, so throwaway accounts on a channel code can't make a staff phone upload the same media
    /// over and over.
    static let withMediaPerHour = 10
    /// Past that: the posts whose sealed form is no bigger than this (words, a tiny preview), and no media after.
    static let wordsOnlyBytes = 16 * 1024
}

/// As a follower just let into a channel: what the staff member who let them in may still hand over.
struct ChannelHistoryWindow: Codable, Equatable {
    var opened: Date
    /// The inviter's group key in the channel (from their `StaffVouch`): history counts only while it is staff.
    var inviter: Data
    var taken: Int = 0
    /// The posts that came this way: the only ones whose media the inviter may fill in.
    var ids: [UUID] = []
    /// The SHA-256 each of those posts' photo, voice note or video must have (by post id), from its author's signed
    /// `clipBlob`: media that doesn't match isn't taken, from the inviter or anyone else. Nil from before build 24.
    var media: [String: Data]?
}

/// What a message says about the video that follows it.
struct ClipInfo: Codable, Equatable {
    var seconds: Double
}

/// Everything that can travel inside an envelope.
///
/// Only the session setup cases travel bare. Everything people actually say goes inside
/// `.ratchet`, so it gets a fresh key per message.
extension Payload {
    /// The payload as it travels. `framed` (only for someone whose app says it reads frames, see `Envelope.reads`)
    /// sends the one big field of a ratchet message or a video piece raw, after the rest as JSON; everything else,
    /// and everything for an older app, is plain JSON as before.
    func wire(framed: Bool) throws -> Data {
        if framed {
            switch self {
            case let .ratchet(message) where !message.ciphertext.isEmpty:
                let rest = Payload.ratchet(RatchetMessage(header: message.header, ciphertext: Data()))
                return Frame.join(try JSONEncoder.pulshade.encode(rest), message.ciphertext)
            case let .storyPart(id, index, of, bytes) where !bytes.isEmpty:
                return Frame.join(try JSONEncoder.pulshade.encode(Payload.storyPart(id: id, index: index, of: of, bytes: Data())), bytes)
            default: break
            }
        }
        return try JSONEncoder.pulshade.encode(self)
    }

    /// Reads either form.
    static func fromWire(_ data: Data) throws -> Payload {
        guard data.first == Frame.mark else { return try JSONDecoder.pulshade.decode(Payload.self, from: data) }
        guard let (header, tail) = Frame.split(data) else { throw EnvelopeError.malformed }
        switch try JSONDecoder.pulshade.decode(Payload.self, from: header) {
        case let .ratchet(message): return .ratchet(RatchetMessage(header: message.header, ciphertext: tail))
        case let .storyPart(id, index, of, _): return .storyPart(id: id, index: index, of: of, bytes: tail)
        case let .request(card, ask, note) where note.isEmpty:
            guard tail.count <= Self.maxRequestNoteBytes, let words = String(data: tail, encoding: .utf8) else { throw EnvelopeError.malformed }
            return .request(card, ask, note: words)
        default: throw EnvelopeError.malformed
        }
    }

    /// A friend request's note as it travels: everything but the note as JSON, then the note's own bytes after it, so the
    /// envelope's post-quantum signature can cover the key setup and leave the note out (`Envelope.seal`). Nil for
    /// anything else, and for a request without a note.
    func requestWire() throws -> (body: Data, note: Int)? {
        guard case let .request(card, ask, note) = self, !note.isEmpty else { return nil }
        let words = Data(note.utf8)
        guard words.count <= Self.maxRequestNoteBytes else { throw EnvelopeError.malformed }
        return (Frame.join(try JSONEncoder.pulshade.encode(Payload.request(card, ask, note: "")), words), words.count)
    }

    /// A note is at most 280 characters; this leaves room for any of them in UTF-8.
    static let maxRequestNoteBytes = 280 * 4
}

enum Payload: Codable, Equatable {
    /// First message on a new invite: "this is me, write back here, and here's a handshake".
    case hello(PeerCard, SessionInit)
    /// "These are my post-quantum keys", to a contact made before they existed (or one that lost them): sent in the one
    /// classical envelope still allowed, and answered with the other side's.
    case pqIntro(PQCard)
    /// A friend request to a public profile: like hello, with a note, and nothing happens until accepted.
    case request(PeerCard, SessionInit, note: String)
    case sessionInit(SessionInit)
    /// A device introducing itself and opening a session: "I'm this device of the account you know; reach me here".
    case deviceHello(DeviceCard, SessionInit)
    case sessionAccept(SessionAccept)
    /// "I took the spare key you left for me (see `SpareSlot`), and here's my answer; I'm this device, reach me here."
    /// The answer opens the session on your side: the sender is already writing on it. Older apps can't read it.
    case spareAccept(DeviceCard, SessionAccept)
    case ratchet(RatchetMessage)

    /// `handle` is only a claim: the receiver checks it against the directory before showing it.
    /// Apps from before collectibles were removed also send `badge` and `collectibles`: the decoder skips keys it
    /// doesn't know, so the rest of their profile still arrives. Collectibles came back as `showcase` (format 2 copies,
    /// signed by the relay's issuer key); older apps skip it in turn.
    /// `stamp` (milliseconds, never lower than the last one this device sent) lets the receiver ignore an older profile that
    /// arrives after a newer one. Apps from before don't send it, and skip it.
    /// `handles` are their other @handles in use, claims like `handle` and checked the same way. Apps from before skip them.
    case profile(name: String, avatar: Data?, color: Int?, banner: Data? = nil, bio: String? = nil, handle: String? = nil,
                 links: [ProfileLink]? = nil, notes: [ProfileNote]? = nil, showcase: Showcase? = nil, stamp: UInt64? = nil,
                 handles: [String]? = nil)
    case message(WireMessage)
    /// The messages reached the device (`read` nil or false), or were seen in the open chat. Older apps ignore
    /// `read`, so a read receipt still counts as delivered there.
    /// `head` is the newest head of the relay's name record the sender has (`NameRecord`), sent along now and then so
    /// friends can tell whether the relay shows them the same record. Apps from before skip it.
    case receipt(ids: [UUID], read: Bool? = nil, head: SeenHead? = nil)
    /// Over a 1:1 chat: you're being added to a group that shares one mailbox (see `GroupInvite`). Only sent to apps
    /// that said they take part in those.
    case groupInvite(GroupInvite)
    /// The same, for a group whose settings are too big to travel inline: they are on the blob store (`SettingsRef`), and
    /// the invite is taken once they have been fetched and checked. Apps from before can't read it and drop it.
    case groupInviteRef(GroupInviteRef)
    /// Over a 1:1 chat, the answer to an invite: the card the newcomer will use in that group.
    case groupJoin(group: UUID, card: MemberCard)
    /// In a group's mailbox: a new version of its settings.
    case groupSettings(GroupSettings)
    /// In a group's mailbox: a new version of its settings, too big to go inline, on the blob store (`SettingsRef`). Read
    /// like `groupSettings` once fetched. Apps from before can't read it and drop it.
    case groupSettingsRef(SettingsRef)
    /// In a group's mailbox: the next epoch's key, sealed to each member who stays.
    case groupRekey(GroupRekey)
    /// In a group's mailbox: the group's join links and bans, signed by an admin. Apps from before links don't read it.
    case groupLinks(GroupLinks)
    /// In a channel's mailbox: the people following it, sealed so only staff can open it (see `GroupRoster`). Apps from
    /// before channels shared a mailbox don't read it.
    case groupRoster(GroupRoster)
    /// In a group's mailbox: "this device never got epoch `epoch`'s key", posted on a key it has, so an admin's phone
    /// sends it again, sealed to that member alone. Apps from before ignore it.
    case groupKeyWanted(group: UUID, epoch: Int)
    /// In a group's mailbox: "I was away longer than the relay keeps mail: whoever has posts from after `since` that I
    /// may have missed, post them again." Members' phones answer with the same sealed posts. Apps from before ignore it.
    case groupCatchUp(group: UUID, since: Date)
    /// In a group's mailbox: an invite to be friends for one member (`to`, their group key), sealed so only they can open
    /// it (a `FriendInviteBody`). Apps from before ignore it.
    case friendAsk(to: Data, sealed: Data)
    /// In a group's mailbox, from an admin: these people were just invited (their names, as the admin knows them), so
    /// everyone sees it at once instead of when each one's app answers. Apps from before ignore it.
    case membersAdded(names: [String])
    /// In a group's mailbox: a member's own card with their picture (the settings carry it without).
    case memberCard(MemberCard)
    /// In a group's mailbox, as a direct post (`GroupSeal.sealDirect`): items for single member devices, each sealed by the
    /// pairwise session with it (or asking for one), carrying where the sender device's chains start.
    case groupDirect([GroupDirect])
    /// A story, or a new version of one already sent (same id, edited text or lifetime). `lasts` is in seconds;
    /// older apps leave it out, meaning a day. `loops` is a video that plays again from the start when it ends; older
    /// apps ignore it and play it once.
    case story(id: UUID, style: StoryStyle, date: Date, lasts: TimeInterval? = nil, loops: Bool? = nil)
    case storyRemoved(id: UUID)
    /// Every story the sender had up is taken back, when their device was wiped (Detach) and doesn't remember which
    /// they were. Builds from before can't read it and leave it, so their copies run out with the day.
    case storiesCleared
    /// The sender's account was recovered on a device that has none of the stories it had seen (Detach wipes them, and a
    /// backup never holds stories): send the ones you still have up for them again, to the people each is shared with.
    /// Apps from before ignore it, and the stories then come only as their authors post new ones.
    case storiesWanted
    /// The sender viewed this story of yours. The author's app answers every one with `storyViewedAck`, so a
    /// viewer that gets no answer can try again.
    case storyViewed(id: UUID)
    /// The author's app has dealt with a view of this story, whether or not it recorded one: nothing more is owed.
    case storyViewedAck(id: UUID)
    /// The sender has this story of yours, whole (a video: with its clip), so you needn't send it again. Sent only
    /// with delivery receipts on. Apps from before this never send it, and are sent a story a few times instead.
    case storyReceived(id: UUID)
    /// One piece of a video story's clip (the story itself, sent first, has an empty clip). Pieces are small enough
    /// for one relay message each, and the receiver puts them together once all `of` have arrived.
    case storyPart(id: UUID, index: Int, of: Int, bytes: Data)
    /// "Your video stopped arriving": the pieces still missing (nil for all of them), asked of whoever posted it.
    /// They send the story again with those pieces. Builds from before it can't read it and leave it.
    case storyWant(id: UUID, parts: [Int]?)
    /// A video's clip (a story's, or a chat video's, under the same id as `storyPart`) kept sealed on the relay: fetch it
    /// from there instead of waiting for pieces. Only sent to apps that said they read files (`Envelope.reads`).
    case clipBlob(id: UUID, clip: Attachment)
    /// Delete for everyone: the sender takes their own messages back.
    case unsend(ids: [UUID])
    /// Nil emoji clears your reaction.
    case reaction(message: UUID, emoji: String?)
    /// "I'm typing" in a direct chat (nil) or a group. Never stored.
    case typing(conversation: UUID?)
    /// "I'm here" about once a minute while the sender has Pulshade open, and "I've gone" when they leave. Never stored.
    case presence(online: Bool)
    /// "Send me your online status" (true) or "don't" (false). Presence only goes to contacts who asked for it,
    /// so an app that doesn't know it is never sent it.
    case wantsPresence(Bool)
    /// Turns the disappearing timer on (seconds) or off (nil) for a direct chat (nil) or group. `stamp` orders the changes
    /// of the two people in a chat (`AppModel.timerChangeWins`); apps from before build 26 don't send it, and skip it.
    case disappearing(conversation: UUID?, seconds: TimeInterval?, stamp: UInt64? = nil)
    /// Forget the sender and your chat with them: their burner self-destructed, or they removed you as a contact.
    case burn
    /// "Request accepted: from now on, write to this mailbox instead of my public one."
    case accepted(sendID: Data)
    /// "This device reads you on a new mailbox from now on: write here." Sent inside the session with each of your devices,
    /// so only the device it came from can move. Builds before 22 ignore it and keep writing to the old one, which is read
    /// for as long as they do (`FormerMailbox`).
    case mailbox(sendID: Data)
    /// Between your own devices only: keep each other up to date.
    case sync(SyncEvent)
    /// The sender deleted this chat: nil for your direct chat with them. In a group's own mailbox it carries the group's id
    /// and only counts from the owner.
    case chatDeleted(conversation: UUID?)
    /// The sender left a group or channel.
    case left(conversation: UUID)
    /// Over a 1:1 chat, from a follower of a channel to the staff member who invited them: "I'm leaving this channel".
    /// Only that staff member's phone knows which roster entry the sender is, and it acts only if the sender (by the
    /// chat's own session, never by anything in here) is a follower it invited to this channel. Apps from before ignore it.
    case channelLeave(group: UUID)
    /// Over a 1:1 chat, from a follower to the staff member who invited them: "the channel moved on while I was away and
    /// I never got the new key; the newest epoch I hold is `epoch`". Answered with an ordinary invite, sealed by the chat,
    /// at most once every ten minutes per follower. Apps from before ignore it.
    case channelKeyWanted(group: UUID, epoch: Int)
    /// Over a 1:1 chat, from a follower of a channel to the staff member who invited them: "I hold posts I can't open:
    /// these staff devices' chains from these messages on". Answered with `groupChainKeys`, from the staff member's own
    /// chain or by asking the staff device that posted over their pairwise session.
    case groupChainWanted(group: UUID, wants: [GroupChainWant])
    /// Over a 1:1 chat, from the staff member who invited a follower: where staff devices' chains are, so the follower
    /// can read their posts in the channel. Followers never post, so this is how they get every chain.
    case groupChainKeys(group: UUID, keys: [GroupChainKey])
    /// What apps before build 24 sent a follower they let into a channel: its earlier posts on their word alone. Received
    /// and ignored, since they could be made up (`groupHistory` replaced it); the case stays so it still decodes.
    case channelHistory(group: UUID, posts: [ChannelHistoryPost])
    /// The same from build 24 on, for a group or a channel: each earlier post as its author signed it in the mailbox
    /// (`SignedHistoryPost`), checked by the newcomer against the author's key; anything that doesn't check is dropped.
    /// The old `channelHistory`, which rested on the inviter's word alone, is no longer taken. Only sent to apps that say
    /// they read it (`Envelope.readsMore` bit 1), and only while the group's settings allow it (`GroupSettings.history`).
    case groupHistory(group: UUID, posts: [SignedHistoryPost])
    /// "I missed versions of this group's settings: everything after `since`, please." Posted directly in the group's
    /// mailbox by a member who sees a version it can't take (more than one on from what it holds), or over the 1:1 chat
    /// to the staff member who invited a channel's follower. Answered with `groupSettingsChain`. Apps from before ignore it.
    case groupSettingsWanted(group: UUID, since: Int)
    /// Versions of a group's settings, oldest first, as the sender kept them (`SharedGroup.earlier`): an answer to
    /// `groupSettingsWanted`, or to a member seen posting a version from a branch the group left. Each signed by whoever
    /// made it, and taken only as the next step from the version held, exactly as if it had been posted then. In the
    /// mailbox (a direct post) or over a 1:1 chat. Apps from before ignore it.
    case groupSettingsChain(group: UUID, versions: [GroupSettings])
    /// The sender logged out of the device this came from: stop sending to it.
    case deviceRemoved
    /// The sender unlinked these devices of theirs (ids as this account knows them), said by one of their devices still
    /// linked, over its own session: drop them and never take them back (`Contact.revoked`). `kept` lists the account's
    /// devices the sender still has (itself included): any other device of theirs is held until you allow it. Apps from
    /// before send none and ignore it.
    case devicesUnlinked([Data], kept: [Data]? = nil)
    /// The sender erased their account: forget them completely, with everything they ever sent.
    case erased
    /// An abuse report, sent only to the operator's report mailbox.
    case report(ReportCard)
    /// Ringing: where to meet on the relay and the key for the audio.
    case callOffer(CallInvite)
    /// Picked up, or declined (or busy).
    case callAnswer(id: UUID, accepted: Bool)
    /// Hung up, or stopped ringing.
    case callEnd(id: UUID)
    /// From a friend's notification helper while their phone is locked: "this device has these envelopes of yours",
    /// each named by `LockedDelivery.digest(of:)`. Sent outside the chat's keys, which the helper never holds, so it
    /// can't say which message: the sender's app knows from the envelope. Older apps can't read it and drop it.
    case collected(digests: [Data])
    /// A collectible given in a direct chat: `token` (32 bytes) is what the relay hands the copy over for, once, to
    /// whoever shows it first. `id` is the message it appears as. Only sent to apps that said they open gifts
    /// (`Envelope.readsMore`); builds before 24 can't read it and drop it.
    case gift(id: UUID, item: String, serial: UInt32, token: Data, note: String? = nil)
    /// "I opened your gift": the copy is in the sender's collection now.
    case giftOpened(id: UUID)
    /// Pins a message for everyone in the chat (`on`), or takes its pin away. In a direct chat either person may; in a
    /// group's mailbox it counts only from the owner or an admin, in a channel's from staff who can post. `stamp`
    /// (milliseconds) orders the changes to one message: the higher wins, and at the same stamp it stays unpinned. In a
    /// direct chat only sent to apps that say they read it (`Envelope.readsMore` bit 2); apps from before drop it.
    case pin(message: UUID, on: Bool, stamp: UInt64)
    /// The sender's answer to a poll (`WireMessage.poll`): the options chosen, by their place in the list; none takes
    /// the vote back. `card` names the poll it answers (`PollCard.digest`); a vote for any other card is dropped. Each
    /// voter's newest `stamp` (milliseconds) counts. In a direct chat only sent to apps that say they read it
    /// (`Envelope.readsMore` bit 2); apps from before drop it.
    case pollVote(message: UUID, choices: [Int], card: Data, stamp: UInt64)

    /// Signals that are worthless late: only the newest one waiting for a mailbox is kept, and one that fails
    /// to send is dropped, not retried.
    var isRequest: Bool { if case .request = self { true } else { false } }
    var isIntroduction: Bool { if case .pqIntro = self { true } else { false } }
    var isRatchet: Bool { if case .ratchet = self { true } else { false } }

    /// The post-quantum card this payload carries, if it is one of the three that may travel in a classical envelope.
    var introducedCard: PQCard? {
        switch self {
        case let .hello(card, _), let .request(card, _, _): card.pq
        case let .pqIntro(card): card
        default: nil
        }
    }
    var carriesPQCard: Bool {
        switch self {
        case .hello, .request, .pqIntro: true
        default: false
        }
    }

    /// A message that says nothing: the first one to a friend's device you haven't allowed, so its session can start
    /// (the device that answered a handshake can't write until it has heard once). Read as a note that nothing was
    /// collected.
    static let opener = Payload.collected(digests: [])

    /// Only of use the moment it's sent: signals and call set-up. Not kept for a device that can't have them yet.
    var isPassing: Bool {
        switch self {
        case .typing, .presence, .callOffer, .callAnswer, .callEnd: true
        default: false
        }
    }

    /// A delivery or read receipt: sent on a connection used for nothing else (see `Lanes`).
    var isReceipt: Bool {
        if case .receipt = self { return true }
        return false
    }

    var isEphemeral: Bool {
        switch self {
        case .typing, .presence: true
        default: false
        }
    }

    /// Chat itself, or a key that opens chat: what you wrote, a story, earlier posts handed on, where a group's message
    /// keys are, a report's quoted messages, or a signal about a single message. None of it goes in the account's backup
    /// while it waits to be sent (`AppModel.backupContents`).
    var staysOutOfBackup: Bool {
        switch self {
        case .message, .story, .storyPart, .clipBlob, .channelHistory, .groupHistory, .groupChainKeys, .groupDirect,
             .report, .reaction, .pin, .pollVote, .receipt, .collected, .storyViewed, .storyViewedAck, .storyReceived, .storyWant,
             .typing, .presence, .callOffer, .callAnswer, .callEnd:
            true
        default:
            false
        }
    }

    /// For a signal, the kind the relay may replace with the next one like it: only the newest "typing" or "I'm here"
    /// is worth holding for a device that isn't collecting.
    var collapseKind: String? {
        switch self {
        case .typing: "typing"
        case .presence: "presence"
        default: nil
        }
    }

    /// Whether this starts a call, which rings the other phone like a phone call.
    var rings: Bool {
        if case .callOffer = self { true } else { false }
    }

    /// The story this carries, so its upload can be followed.
    var storyID: UUID? {
        switch self {
        case let .story(id, _, _, _, _): id
        case let .storyPart(id, _, _, _): id
        default: nil
        }
    }

    /// The story whose view this reports, so one still waiting on an answer can be told from one already sent.
    var storyViewID: UUID? {
        if case let .storyViewed(id) = self { return id }
        return nil
    }

    /// Setup messages are sealed to the identity key directly; the rest need a session.
    var isSetup: Bool {
        switch self {
        case .hello, .request, .sessionInit, .deviceHello, .sessionAccept, .spareAccept, .ratchet: true
        default: false
        }
    }
}

/// What a public profile says. Signed by the identity's Ed25519 key and stored, opaque, by the relay.
struct DirectoryProfile: Codable, Equatable {
    var handle: String
    var name: String
    var bio: String
    var avatar: Data?
    var banner: Data? = nil
    var color: Int?
    var signingKey: Data
    var agreementKey: Data
    /// The public request mailbox.
    var sendID: Data
    var relay: String?
    /// Links and wallets this profile shows as icons. Checked again by whoever reads them.
    var links: [ProfileLink]? = nil
    /// Text notes this profile shows, public or locked with a password. Checked again by whoever reads them.
    var notes: [ProfileNote]? = nil
    /// The other @handles this identity says it uses. Only a claim: each is shown once the directory has it under the
    /// same key (`AppModel.confirmedHandles`). Entries from before don't have it.
    var moreHandles: [String]? = nil

    var fingerprint: String { Identity.fingerprint(of: signingKey) }

    /// How many handles an identity can use besides its main one (`AppModel.maxHandles` less one).
    static let moreHandlesLimit = 2

    /// The other handles a profile claims, tidied: valid, without the main one or repeats, and no more than an identity
    /// can have.
    static func claimedExtras(_ list: [String]?, main: String?) -> [String] {
        var seen: Set<String> = []
        return Array((list ?? []).prefix(8).compactMap(validHandle).filter { $0 != main && seen.insert($0).inserted }
            .prefix(moreHandlesLimit))
    }

    /// Short handles and brand names can only be claimed by the creator's key, which the relay enforces.
    static let reservedNames: Set<String> = ["zeekz", "pulshade", "official", "admin", "support", "help", "team", "security",
                                             "abuse", "report", "safety", "moderation"]
    /// Handles that mean "I want to report someone": searching one opens the report form.
    static let reportHandles: Set<String> = ["abuse", "report", "safety", "moderation"]
    static func isReserved(_ handle: String) -> Bool { handle.count < 3 || reservedNames.contains(handle) }
    /// The creator's public signing key, the one the relay lets claim reserved names. Built in, so the Creator badge
    /// doesn't rest on the relay's word alone: a relay that let another key claim one of those names can't give it the badge.
    static let creatorKey = Data(base64Encoded: "6xw8PZWLRS09beLYnx2Pvz3cBEvqZ+Cs8IpTcXOCNZs=")!
    /// Whether a profile with this handle and signing key gets the Creator badge.
    static func isCreator(handle: String, signingKey: Data?) -> Bool { isReserved(handle) && signingKey == creatorKey }

    var card: PeerCard {
        PeerCard(name: name, avatar: avatar, color: color, signingKey: signingKey, agreementKey: agreementKey,
                 sendID: sendID, relay: relay)
    }

    /// The link that opens this handle's profile in Pulshade, for a website's button: `pulshade://u/<handle>`.
    /// With the owner's key it ends `?k=<key check>`, so the link only ever opens that account's profile.
    static func link(_ handle: String, key: Data? = nil) -> String {
        "pulshade://u/" + handle + (key.map { "?k=" + keyCheck(of: $0) } ?? "")
    }

    /// The start of the key's fingerprint: too long to find another key that shares it.
    static func keyCheck(of key: Data) -> String { String(Identity.fingerprint(of: key).prefix(16)) }

    /// Whether this profile is the account a link's key check names.
    func matches(keyCheck: String) -> Bool { Self.keyCheck(of: signingKey) == keyCheck }

    /// The handle in a profile link and its key check, if it has one, or nil if it isn't a profile link.
    static func handle(fromLink url: URL) -> (handle: String, keyCheck: String?)? {
        guard url.scheme?.lowercased() == "pulshade", url.host()?.lowercased() == "u", url.pathComponents.count == 2,
              let handle = validHandle(url.lastPathComponent) else { return nil }
        let check = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "k" }?.value?.lowercased()
        return (handle, check)
    }

    static func validHandle(_ raw: String) -> String? {
        let handle = raw.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "@", with: "")
        guard (1...24).contains(handle.count), handle.allSatisfy({ $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII || $0 == "_" })
        else { return nil }
        return handle
    }
}

// MARK: - Keeping your own devices in sync

/// Which conversation something happened in: a shared group or channel id, or the direct chat with someone.
struct ConvoRef: Codable, Equatable {
    var shared: UUID?
    var peer: String?
    var persona: UUID?
}

/// Everything one of your devices knows about a contact, minus its own mailboxes and sessions.
struct ContactCard: Codable, Equatable {
    var fingerprint: String
    var name: String
    var nickname: String
    var avatar: Data?
    var banner: Data? = nil
    var color: Int?
    var verified: Bool
    var signingKey: Data
    var agreementKey: Data
    var devices: [DeviceCard]
    var relay: String?
    var hidden: Bool
    var awaitingAcceptance: Bool
    var persona: UUID?
    /// Their post-quantum keys as this device pinned them.
    var pq: PQPin? = nil
    /// What the invite that added them committed their post-quantum keys to, for a device that hasn't got the keys yet.
    var pqCommit: Data? = nil
    /// Devices their account unlinked (`Contact.revoked`): `id`, and the pinned keys as `key`.
    var revoked: [DeviceCard]? = nil
    /// Two of their devices unlinked each other (`Contact.contested`).
    var contested: Bool? = nil
    /// Their account has unlinked a device (`Contact.unlinked`).
    var unlinked: Bool? = nil
}

/// A group, channel or list as your other devices should know it (without its messages).
struct ConversationCard: Codable, Equatable {
    var id: UUID
    var kind: ConversationKind
    var title: String
    var avatar: Data?
    var about: String?
    var owner: String
    var admins: [String]
    var postPolicy: PostPolicy
    var version: Int
    var members: [String]
    var persona: UUID?
    var disappearAfter: TimeInterval?
    var pinned: Bool? = nil
    var muted: Bool? = nil
    var mods: [String]? = nil
    /// The group's own id, when `id` is this device's copy for a second persona (`Conversation.groupID`).
    var group: UUID? = nil
}

/// What one of your devices tells the others when you act on it.
enum SyncEvent: Codable, Equatable {
    /// The first message on a new session between two of your devices.
    case hello
    /// A group that shares one mailbox, as this account is in it: its settings and the epochs' keys. Only between your
    /// own devices, which share the group key (it comes from the account's seed and group secret), each with a chain of its own.
    /// `inviter` is the account that invited this one (so a follower's other devices know whom to tell they left).
    case sharedGroup(persona: UUID?, settings: GroupSettings, epochs: [GroupEpoch], staffKey: Data? = nil, inviter: String? = nil)
    case sent(ConvoRef, WireMessage)
    case reaction(message: UUID, emoji: String?)
    case unsend(ids: [UUID])
    case deleted(ConvoRef)
    case disappearing(ConvoRef, seconds: TimeInterval?)
    case contact(ContactCard)
    case conversation(ConversationCard)
    case profile(persona: UUID?, Profile)
    case persona(Persona)
    case personaDeleted(UUID)
    case story(Story)
    case storyRemoved(UUID)
    /// A contact was removed on another device: forget them here too.
    case contactRemoved(fingerprint: String, persona: UUID?)
    case blocked(String)
    /// Someone was unblocked on another device: let them through here too.
    case unblocked(String)
    case read(ConvoRef)
    /// The mailbox behind a persona's public @handle, shared so every device receives requests. Nil when unlisted.
    case publicInvite(persona: UUID?, receiveKey: Data?, relay: String?)
    /// A friend request one device received, so the others show it too.
    case requestReceived(FriendRequest)
    /// A request was accepted, declined or blocked on another device.
    case requestResolved(fingerprint: String, persona: UUID?)
    /// One of your devices logged out, or was unlinked on another of yours.
    case deviceLoggedOut(Data)
    /// A new group secret (`AppData.groupSecret`), made after a device was unlinked: every group moves to keys made with it.
    case groupSecret(Data)
    /// The account was burned: wipe this device too, leaving no trace.
    case accountErased
    /// The account was detached from every device: say goodbye to contacts, then wipe this device.
    case accountDetached
    /// Past messages from one chat, sent to a newly linked device in pieces.
    case history(conversation: UUID, messages: [Message])
    /// A call was answered or declined on one of your devices: the others stop ringing.
    case callHandled(UUID)
    /// Where other members' chains start, as one of your devices was handed them: passed to your other devices, so a device
    /// that asked later than its sibling still reads every post from where the sibling could. A member's phone hands a
    /// device it meets after another of the same member only from where its chain is then (a made-up device reads nothing
    /// said before), so without this the slower of your devices would always miss the post that made both ask.
    case groupChains(persona: UUID?, group: UUID, keys: [GroupChainKey])
}
