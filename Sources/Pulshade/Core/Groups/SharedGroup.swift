import Foundation
import CryptoKit
import os

// What this device keeps about one group that shares a mailbox (`SharedGroup`), and what travels with it: invites,
// posts waiting to go, posts kept for catch-up, held mail.

/// Sent over a 1:1 chat to someone being added: everything they need to read and write in the group from now on.
/// Whoever adds someone to a group starts a new epoch first, so a newcomer reads from when they joined, not what the
/// group said before (in a channel, only once something was said; followers get staff chains from where they came in).
struct GroupInvite: Codable, Equatable {
    var settings: GroupSettings
    var epoch: GroupEpoch
    /// In a channel: the owner wants this follower as staff, so they answer with a card with their name instead of the
    /// nameless one a follower gives. Apps from before ignore it.
    var staff: Bool?
    /// With `staff`: the key of the staff-only mailbox the follower roster is kept in (see `SharedGroup.staffEpoch`).
    var staffKey: Data?
    /// In a channel: a tag made from the channel's code mailbox (`Invite.codeTag`), so someone who followed a code knows
    /// this invite is for the channel that code was for, and not another of the same person's. Nil from apps before it,
    /// and from staff whose device doesn't hold the code; such an invite waits for a yes. Apps from before ignore it.
    var code: Data?
    /// In a channel: the staff member's word that the account sending this invite is theirs (`StaffVouch`). A channel
    /// this account doesn't follow yet is only taken from an invite that carries one naming its sender, so nobody but staff
    /// becomes the account the channel is followed through. Apps from before send none, and their invites are refused.
    var vouch: StaffVouch?
    /// Versions of the settings before `settings`, oldest first, as the sender kept them: someone back after the relay let
    /// go of the versions they missed takes `settings` only if it follows from what they hold through these
    /// (`GroupSettings.reaches`). Apps from before ignore it.
    var chain: [GroupSettings]?
}

/// A post of a group that is gone from this device, still to reach the group's mailbox (`AppData.partingPosts`).
struct PartingPost: Codable, Equatable {
    var post: GroupOutgoing
    /// The persona the group was under, whose connection it goes on.
    var persona: UUID?
    /// Whether this device had posted to that mailbox before, so the relay knows it and no proof of work is needed.
    var known: Bool
}

/// A post waiting to go into a group's mailbox, already sealed (its chain has moved on, so it must go as it is).
struct GroupOutgoing: Codable, Equatable {
    var id = UUID()
    var sendID: Data
    var days: Int
    var blob: Data
    /// The message it carries, so its tick can say "sent" once it's on the relay.
    var message: UUID?
    /// Worth waking phones for (a message), or not (a reaction, typing).
    var wake: Bool
    /// Only worth sending soon (typing): dropped rather than retried later.
    var ephemeral: Bool
    var queued = Date()
    /// The epoch it is posted in.
    var epoch: Int?
    /// This is the same sealed post sent again, because it never came back from the mailbox (`KeptPost.id`).
    var keeps: UUID?
    /// The message it carries, so the kept copy goes when the message does.
    var about: UUID?
    /// Said by people (not housekeeping): worth sending again to a member who was away.
    var catchUp: Bool?
    /// Sent again for a member who was away: nothing to record, the original is already kept.
    var replay: Bool?
    /// A reference to settings on the blob store (`SettingsRef.id`) whose upload isn't done yet: the post waits until it
    /// is, so nobody is pointed at a copy that isn't there.
    var waits: String?
    /// Carries the group's settings (inline or as a reference): one never goes before an earlier one still waiting.
    var settings: Bool?
    /// Carries a channel's follower roster (to the staff mailbox): only the newest one waiting goes, since each holds the
    /// whole list and an older one is worth nothing once a newer one is queued.
    var roster: Bool?
}

/// A post this device made, kept (sealed, as posted) until it has read it back from the mailbox, which shows the relay
/// holds it for every member. If it doesn't come back (the relay lost mail) the same bytes are posted again. Posts people
/// made are also kept for a while longer, so a member who was away longer than the relay keeps mail can ask for them again.
/// Lives only in the device's own encrypted data, and goes with the message it carries.
struct KeptPost: Codable, Equatable {
    var id = UUID()
    var epoch: Int
    var index: UInt32
    var sendID: Data
    var days: Int
    var blob: Data
    var about: UUID?
    var at = Date()
    var lastTry = Date()
    /// How many times it has been posted again.
    var tries = 0
    var seen = false
    /// Said by people, so also kept for catching up.
    var chat: Bool

    static let maxCount = 200
    static let maxBytes = 2 * 1024 * 1024
    /// Bigger than this is not kept (a group's settings; they catch up another way).
    static let maxBlob = 256 * 1024
    /// How long posts people made are kept for catching up, and housekeeping ones for waiting to be read back.
    static let keepFor: TimeInterval = 14 * 86_400
    static let housekeepingFor: TimeInterval = 86_400
    static let maxTries = 6
    /// How long to wait for a post to come back before posting it again, after it has been posted again `tries` times.
    static func gap(_ tries: Int) -> TimeInterval { [120, 600, 3_600, 21_600, 21_600, 43_200][min(max(tries, 0), 5)] }
}

/// A group post kept to read again later: which epoch's mailbox it came from, and the envelope.
struct HeldGroupMail: Codable, Equatable {
    var epoch: Int
    var seq: UInt64
    var blob: Data
    var at: Date
    /// Who posted it, and from which device, so no one member's posts crowd out the others'.
    var from: Data?
    var device: Data?
    /// Held for want of a chain (not because its sender isn't listed yet).
    var chain: Bool?

    static let max = 100
    /// All that is kept for one group, in bytes.
    static let maxBytes = 4 * 1024 * 1024
    /// How long a post waiting for its sender's chain is held: no longer than the sender can still hand that chain over
    /// from before it (`SharedGroup.ownChainKeptFor`). One waiting for settings that list its sender is held eight days.
    static let chainWait: TimeInterval = SharedGroup.ownChainKeptFor
    static let settingsWait: TimeInterval = 8 * 86_400

    /// How long a post waits for its sender's chain: three days when every device of the sender is known to keep its chain
    /// starts only that long (build 24 on, the same apps that say they read signed history, `DeviceLink.readsSignedHistory`);
    /// otherwise eight, since an older app (1.0.6 and before) keeps a chain start about ten days and may hand it over late.
    static func chainWait(senderKeepsChainsShort: Bool) -> TimeInterval {
        senderKeepsChainsShort ? chainWait : settingsWait
    }
}

/// Where a device's own sending chain was at a time: the post at `index` was made at `at`, and every earlier one before.
/// No key, only a position, so the start kept can be stepped on to it (`SharedGroup.chainMarks`).
struct ChainMark: Codable, Equatable {
    var index: UInt32
    var at: Date

    /// A new mark at most this often per epoch, so a post is kept openable at most this much past `ownChainKeptFor`.
    static let every: TimeInterval = 3_600
    static let max = 128
}

/// What this device keeps about a group that shares one mailbox.
struct SharedGroup: Codable, Equatable {
    /// How long this device can open its own posts again from where its chain began (to answer a member device that asks
    /// for a post it can't open, or a member back from away): three days. A phone taken from someone opens no more of
    /// what it posted itself, from a recording of the relay, than that (and at most `ChainMark.every` more). A reader
    /// holds a post waiting for its sender's chain no longer than this either (`HeldGroupMail.chainWait`).
    static let ownChainKeptFor: TimeInterval = 3 * 86_400


    var settings: GroupSettings
    /// The epochs this device knows, oldest first. Earlier ones are kept until a week after the next began, for mail
    /// that was late, then erased (`AppModel.tendGroups`).
    var epochs: [GroupEpoch]
    /// This device's sending chain in each epoch, by epoch number (as text, for the vault's JSON).
    var chains: [String: SenderChain] = [:]
    /// Where this device's chain in each epoch began, kept while the epoch is read, to answer a member device that asks
    /// for a post of this device's it can't open (`GroupChainWant`). Opens only what this device itself said.
    var chainStarts: [String: SenderChain]?
    /// Where this device's chain in each epoch was at times, by epoch number: the start above moves on to the newest
    /// position from at least `ownChainKeptFor` ago, so nothing this device posted before then opens with what it holds.
    var chainMarks: [String: [ChainMark]]?
    /// This device's pairwise sessions with other member devices, by `GroupPeer.id`.
    var peers: [String: GroupPeer]?
    /// Chains this device asked for, by `GroupChainWant.chainID`, and when (asked again ten minutes on).
    var chainAsked: [String: Date]?
    /// As staff of a channel: followers who asked this device for another staff device's chain, by chain id, then by
    /// account, with the position each wants. Passed on once the chain comes, then let go.
    var followerWants: [String: [String: UInt32]]?
    var reader = GroupReader()
    /// The newest envelope read from each epoch's mailbox.
    var cursors: [String: UInt64] = [:]
    var outbox: [GroupOutgoing] = []
    /// Added but not yet in the settings: this device can read, but not post, until an admin puts its card in.
    var joining = false
    /// Taken out (or the group was ended): nothing more is read or sent.
    var gone = false
    /// In a channel, as staff: the people following it, as this device last knew them (merged from what the other staff
    /// post). Never on a follower's device, and never in the channel's settings.
    var roster: GroupRoster.Body?
    /// The epoch this device last posted the roster in, so each new epoch's mailbox has one for staff who join late.
    var rosterEpoch: Int?
    /// In a channel, the key of its staff-only mailbox: the owner makes it, and gives it to each admin over the chat they
    /// were asked in. Followers never have it, so the roster is posted where they can't read, and not in the channel's own
    /// mailbox where they would see every join and leave happen.
    var staffKey: Data?
    /// The account the channel's first invite came from: the only one whose later invites may give or change `staffKey`.
    var ownerAccount: String?
    /// As a follower newly let in: the channel's earlier posts the inviter may still hand over (`takeGroupHistory`).
    var historyWindow: ChannelHistoryWindow?
    /// After a follower was taken out: the epoch then, until a newer one exists without them (tried again until it does).
    var rekeyAfter: Int?
    var rekeyTried: Date?
    /// After followers left: the time the one new epoch for all of them is made (leaves close together share it).
    var rekeyDue: Date?
    /// As staff of a channel: people who followed through its code and are waiting to be let in (an hourly limit was
    /// reached), by account fingerprint.
    var joinWaiting: [String]?
    /// As the owner of a channel: followers asked to become staff, by account fingerprint, until they answer.
    var staffInvited: [String: Date]?
    /// The staff the roster was last sealed to, so a new admin gets a copy.
    var rosterStaff: [Data]?
    /// As an admin: people invited over a 1:1 chat whose card hasn't come back yet, by account fingerprint.
    var invited: [String: Date] = [:]
    /// As an admin: who joined through this device, by account fingerprint, as which member. Only on this device:
    /// nobody else in the group learns who a member is outside it.
    var knownAs: [String: String] = [:]
    /// As staff of a channel: where each staff device's chain was (by `GroupReader.id`) when this device let a follower
    /// in, by the follower's account fingerprint. Nothing from before goes to them.
    var admittedAt: [String: [String: UInt32]]?
    /// The account's group secret this group's keys are still made with (`AppData.groupSecret` from before it was
    /// replaced; empty for the seed alone), until the settings move this account to keys made with the current one
    /// (`GroupSettings.renewal`). Nil: the current one.
    var memberSecret: Data?
    /// The tag this device signs its posts with: random, made the first time it posts, and never copied to another
    /// device (a backup or a newly linked device makes its own), so no two ever use the same chain.
    var myTag: Data?
    /// Someone has said something in the current epoch (as far as this device has read). A channel's newcomer is then
    /// given a new epoch; a group's always gets one.
    var chatInEpoch = false
    /// How many chat posts this device has seen in the current epoch (its own and others'), for a new epoch by count.
    var chatsInEpoch: Int?
    /// When an admin device last tried to start a new epoch because the current one had grown old or long.
    var rotationTried: Date?
    /// Epoch keys handed out (a new epoch's) but not yet named by settings this device took. Kept until settings with
    /// the matching check arrive; two admins starting one at once leave two here, and the settings decide.
    var candidates: [GroupEpoch] = []
    /// The version before the one held, to judge a competing version of the same number against.
    var previous: GroupSettings?
    /// Versions this device took before the one held, oldest first (the newest is `previous`): a member who missed some
    /// is handed them (`Payload.groupSettingsChain`), and checks each as the next step from what it holds. At most
    /// `GroupSettings.keptVersions`, and about `keptBytes`. Nil from before build 25.
    var earlier: [GroupSettings]?
    /// When this device last asked the others for versions it missed (`Payload.groupSettingsWanted`).
    var settingsAskedAt: Date?
    /// As an admin: people this device took out (by group key, in hex), and when; watched for ten minutes, and done
    /// again if another admin's competing change won and they're back in.
    var wantRemoved: [String: Date] = [:]
    /// As an admin who isn't the owner: ordinary members who posted that they were leaving (by group key, in hex), and
    /// when this device read it. Still listed a few minutes on (the owner's phone is away), they are taken out from here
    /// (`AppModel.leaveStepIn`). Forgotten once they're gone, or after a week.
    var leaving: [String: Date]?
    /// As an admin: the epoch each invite went out in, by account fingerprint.
    var invitedEpoch: [String: Int] = [:]
    /// A new epoch's key never reached this device (it was away longer than the relay keeps mail): it needs adding
    /// again.
    var missedKey = false
    /// The epoch this device last posted its card (with its picture) in.
    var cardPostedEpoch: Int?
    /// Mailboxes this device has posted to (hex send ids), kept from builds where a first post over Tor carried a proof
    /// of work. Nothing reads it now.
    var postedTo: Set<String> = []
    /// Settings that name an epoch whose key hasn't arrived yet, taken once it does.
    var pendingSettings: GroupSettings?
    /// The group's join links and bans, as the newest admin-signed version says.
    var links: GroupLinks?
    /// As an admin: requests through links that need approval, as last read from their mailboxes.
    var held: [HeldJoin]?
    /// As the admin who made a link: when its preview was last written, by link id.
    var previews: [String: PreviewMark]?
    /// The epoch the links were last posted in by this device.
    var linksEpoch: Int?
    /// As an admin: each link's keys, by link id, opened from the copy sealed to this account. Only on admins' devices.
    var linkSecrets: [String: LinkSecrets]?
    /// As the owner: the admins the links' keys were last sealed to (so a new admin gets a copy), and everyone any version
    /// since the last reset was sealed to (so the links get new keys once one of them isn't an admin any more).
    var linksSealedTo: [Data]?
    var linksExposed: [Data]?
    /// As an admin: requests already dealt with (hash of the envelope), so the relay can't replay one to add someone again.
    /// From before build 27, which kept the last thousand however old; moved into `handledJoinsTimed` at the next one.
    var handledJoins: [Data]?
    /// The same, each with the hour it may be forgotten after (the 16 bytes of the hash, then hours since 1970 in four):
    /// kept for as long as the request could still be taken (`HeldJoin.maxAge`), however many others come meanwhile.
    /// One more byte, a 1, marks a request that was turned away: those go first when the list is full.
    var handledJoinsTimed: [Data]?
    /// When this device last asked for a key it missed (`Payload.groupKeyWanted`).
    var keyAskedAt: Date?
    /// When this device last asked the admin who invited it for the current key over their 1:1 chat.
    var inviterAskedAt: Date?
    /// Posts from someone the settings held here don't list yet (the settings that add them are still on the way), or
    /// from a sender device whose chain hasn't been handed over yet (asked for meanwhile): read again once what they need
    /// arrives, instead of being lost.
    var heldMail: [HeldGroupMail]?
    /// This device's own recent posts, kept until read back (see `KeptPost`).
    var kept: [KeptPost]?
    /// The last time this device read the group's mailbox to the end.
    var lastFetch: Date?
    /// Set when this device was away longer than the relay keeps mail: the time it last read, to ask members for what it missed.
    var catchUpSince: Date?
    var catchUpAsked: Date?
    /// For each sender (key, as hex) with posts held here that won't open (`AppModel.refusedDue`): how many times the members were
    /// asked to post again since, so a post that is never posted again (typing, a reaction) isn't asked for without end.
    var refusedAsks: [String: Int]?
    /// Moves to new keys this device took (`GroupSettings.renewal`): whose old key, the key it moved to, and in which
    /// version. A later version from the same old key that gives the place to another key shows that two devices hold
    /// those old keys (`disputed`). The newest `RenewalMark.kept`.
    var renewals: [RenewalMark]?
    /// Member keys two devices fought over (one member's old key and both new keys it was moved to): nothing they sign
    /// or post is taken until an admin adds them again (a version from someone else that brings the key in anew).
    var disputed: [Data]?
    /// The group secret this device's own move to new keys was made from, kept until the group has settled on it: if a
    /// competing change wins instead, this device goes back to the keys the group still lists, and moves again later.
    var renewing: Data?
    /// Settings that move this account's own place to keys this device can't make, and when they came (see
    /// `AppModel.settleForeignMoves`).
    var foreignMove: GroupSettings?
    var foreignMoveAt: Date?
    /// Who brought each member in, by their group key (in hex): the signer of the version this device took that added
    /// them, or, for a member who moved to new keys, whoever brought in the key they moved from. Kept for those still
    /// listed. A dispute over a member's keys holds back everyone those keys brought in too (`broughtIn`).
    var addedBy: [String: Data]?
    /// This device's copies of the group's settings on the blob store, newest last (`SettingsUpload`): ones still going
    /// up, and the last few done, so the same settings can be named again without uploading them again.
    var settingsUploads: [SettingsUpload]?
    /// Settings read from the mailbox as references, waiting to be fetched, in the order they were posted (`SettingsFetch`).
    var settingsFetches: [SettingsFetch]?

    /// Moves on from `held` to a later version: it becomes `previous`, and is kept among the earlier versions.
    mutating func movedOn(from held: GroupSettings) {
        previous = held
        var kept = (earlier ?? []).filter { $0.version < held.version } + [held]
        if kept.count > GroupSettings.keptVersions { kept.removeFirst(kept.count - GroupSettings.keptVersions) }
        while !kept.isEmpty, kept.reduce(0, { $0 + $1.roughSize }) > GroupSettings.keptBytes { kept.removeFirst() }
        earlier = kept.isEmpty ? nil : kept
    }

    /// The version numbered `version` this device took, if it still has it.
    func kept(_ version: Int) -> GroupSettings? {
        if settings.version == version { return settings }
        if previous?.version == version { return previous }
        return earlier?.last { $0.version == version }
    }

    /// Notes who `next`, taken in place of `base`, brought in.
    mutating func noteAdded(from base: GroupSettings, to next: GroupSettings) {
        var by = addedBy ?? [:]
        if let (old, new) = base.renewal(to: next) {
            by[new.hex] = by[old.hex]
        } else {
            for card in next.members where !base.isMember(card.signingKey) { by[card.signingKey.hex] = next.signer }
        }
        let listed = Set(next.members.map(\.signingKey.hex))
        by = by.filter { listed.contains($0.key) }
        addedBy = by.isEmpty ? nil : by
    }

    /// `keys`, every key they moved to since (`renewals`), and every member any of those brought in, and so on: all that
    /// came in under keys nobody can vouch for.
    func broughtIn(under keys: [Data]) -> Set<Data> {
        var found = Set(keys.filter { !$0.isEmpty })
        while true {
            let before = found.count
            for mark in renewals ?? [] where found.contains(mark.old) { found.insert(mark.new) }
            for card in settings.members where addedBy?[card.signingKey.hex].map(found.contains) == true { found.insert(card.signingKey) }
            if found.count == before { return found }
        }
    }

    /// The key holding `key`'s place now: `key` itself, or the newest key it moved to (`renewals`).
    func holder(of key: Data) -> Data {
        var key = key
        for _ in 0..<RenewalMark.kept {
            guard let mark = renewals?.last(where: { $0.old == key }), mark.new != key else { break }
            key = mark.new
        }
        return key
    }

    /// The epoch the settings name (the one everything is posted in).
    var current: GroupEpoch? { epochs.last { $0.number == settings.epoch && $0.check == settings.epochCheck } ?? epochs.last }

    func epoch(_ number: Int) -> GroupEpoch? { number == 0 ? staffEpoch : epochs.last { $0.number == number } }

    /// The staff-only mailbox as an epoch of its own (number 0, which no real epoch has): nothing in a channel's mailbox
    /// can be told from the key alone, so it is a mailbox no follower can find. Never in `epochs` or `readable`.
    var staffEpoch: GroupEpoch? {
        guard settings.kind == .channel, let key = staffKey, key.count == 32 else { return nil }
        return GroupEpoch(number: 0, key: key, days: 7, started: .distantPast)
    }

    /// Epochs still worth reading: the current one, and each earlier one until a week after the next began (the relay
    /// keeps nothing longer).
    var readable: [GroupEpoch] {
        let cutoff = Date().addingTimeInterval(-8 * 86_400)
        return epochs.indices.filter { i in i == epochs.count - 1 || epochs[i + 1].started > cutoff }.map { epochs[$0] }
    }
}

/// A member's move to new keys, as one device took it (`SharedGroup.renewals`).
struct RenewalMark: Codable, Equatable {
    var old: Data
    var new: Data
    var version: Int

    static let kept = 64
}

extension SharedGroup {
    /// The most requests remembered as dealt with. One link lets in thirty an hour on its own (`admitsPerHour`), about
    /// five thousand in the week a request lives, so this is several links at full rate; past it the oldest go.
    static let handledCeiling = 20_000

    /// Whether a request (by the hash of its envelope) was already dealt with.
    func hasHandled(_ digest: Data) -> Bool {
        handledJoins?.contains(digest) == true || handledJoinsTimed?.contains { $0.prefix(16) == digest } == true
    }

    /// Remembers a request as dealt with until it could no longer be taken anyway: a request is refused once it is
    /// `HeldJoin.maxAge` old, and may be dated `HeldJoin.clockSkew` ahead of this phone's clock or the relay's (`ahead`,
    /// whichever is later, as the check that takes a request goes by), so that long from then covers it. What is
    /// forgotten goes by the earlier of this phone's clock and the relay's (the same `ahead`): a relay that says it is
    /// later can't make a phone forget sooner, and a phone whose clock was set ahead for a while doesn't forget what a
    /// replay could still bring back once the clock is right again.
    /// `turnedAway` marks a request that was refused (a banned key, a closed or full link). Anyone can send those by the
    /// thousand, so when the list is full they go first: they can't push out the note of someone who was let in, whose
    /// request replayed would add them again.
    mutating func noteHandled(_ digest: Data, turnedAway: Bool = false, now: Date = Date(), ahead: Date? = nil,
                              ceiling: Int = SharedGroup.handledCeiling) {
        guard digest.count == 16, !hasHandled(digest) else { return }
        func hour(_ date: Date) -> UInt32 { UInt32(clamping: Int(date.timeIntervalSince1970 / 3600)) }
        func entry(_ digest: Data, until: UInt32, away: Bool = false) -> Data {
            digest + withUnsafeBytes(of: until.bigEndian) { Data($0) } + (away ? Data([1]) : Data())
        }
        let until = hour(max(now, ahead ?? now).addingTimeInterval(HeldJoin.maxAge + HeldJoin.clockSkew)) + 1
        var timed = handledJoinsTimed ?? []
        // The ones kept by count before: nothing says when they were dealt with, so they stay as long as one dealt with now.
        for old in handledJoins ?? [] where old.count == 16 { timed.append(entry(old, until: until)) }
        handledJoins = nil
        let current = hour(min(now, ahead ?? now))
        timed.removeAll { ($0.count != 20 && $0.count != 21) || $0.dropFirst(16).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } < current }
        timed.append(entry(digest, until: until, away: turnedAway))
        if timed.count > ceiling {
            // The oldest of the ones turned away first, then the oldest of the rest.
            var over = timed.count - ceiling
            timed.removeAll { one in
                guard over > 0, one.count == 21 else { return false }
                over -= 1
                return true
            }
            if over > 0 { timed.removeFirst(over) }
        }
        handledJoinsTimed = timed
    }
}
