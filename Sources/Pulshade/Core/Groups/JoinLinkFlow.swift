import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import Network
#if canImport(PulshadeShared)
import PulshadeShared
#endif
#if os(iOS)
import UIKit
#endif

// Join links: making them, previews, reading requests, admitting, and asking to join.

// MARK: - Join links

/// Links into groups that share one mailbox (see `JoinLinks.swift` and docs/groups-design.md, section 5). Admins make
/// them; the phone of the admin who made a link lets in people who ask through it when it's open (other admins' phones
/// step in if that one is away), and holds the rest for any admin's yes. Anyone with a link sees a signed preview first and
/// asks with a key made for that group alone, and takes an answer only from the owner or an admin the preview named.
extension AppModel {
    /// The group's links and bans as this device holds them.
    func joinLinks(_ id: Conversation.ID) -> GroupLinks? { conversation(id)?.shared?.links }

    /// Requests waiting for an admin's yes.
    func heldJoins(_ id: Conversation.ID) -> [HeldJoin] { conversation(id)?.shared?.held ?? [] }

    /// A link as people share it (it names the group's owner, whose phone signs its preview).
    func linkCode(_ link: JoinLink, in id: Conversation.ID) -> GroupLinkCode? {
        conversation(id)?.shared.map { link.code(owner: $0.settings.owner) }
    }

    /// This account's keys in the group if the signed settings name it the owner, and it is neither gone nor still
    /// joining. Unlike `Conversation.amOwner` (the conversation's own view), it gives the keys to sign with.
    private func amGroupOwner(at i: Int) -> GroupMemberKeys? {
        guard let keys = amGroupAdmin(at: i), data.conversations[i].shared?.settings.owner == keys.publicKey else { return nil }
        return keys
    }

    /// The same for an admin (or the owner): see `amGroupOwner`.
    private func amGroupAdmin(at i: Int) -> GroupMemberKeys? {
        guard let shared = data.conversations[i].shared, !shared.gone, !shared.joining,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.isAdmin(keys.publicKey) else { return nil }
        return keys
    }

    /// The owner and admins, as (member key, group agreement key), from their cards in the settings.
    private func staffCards(at i: Int) -> [MemberCard] {
        guard let s = data.conversations[i].shared?.settings else { return [] }
        return s.members.filter { s.isAdmin($0.signingKey) }
    }

    /// How a link made or reset on this phone gets its second secret (`LinkSecrets.pq`): from the owner's keys on the
    /// owner's phone. An admin who isn't the owner leaves it out, and the owner's phone adds it (`tendJoinLinks`) before
    /// it writes the link's preview. So this build gives a link the second secret the owner's keys give for the link's
    /// keys, the same until those change. (Nothing checks one that comes sealed in another admin's version against
    /// that: an admin holds every link's keys anyway, and could as well give the link new ones.)
    private func linkSecond(at i: Int, keys: GroupMemberKeys) -> LinkSecrets.Second {
        guard data.conversations[i].shared?.settings.owner == keys.publicKey else { return { _, _ in nil } }
        return { keys.linkSecond(requestPublic: $0, mailboxSendID: $1) }
    }

    private func heldSecrets(at i: Int) -> [UUID: LinkSecrets] {
        var out: [UUID: LinkSecrets] = [:]
        for (id, secrets) in data.conversations[i].shared?.linkSecrets ?? [:] { if let uuid = UUID(uuidString: id) { out[uuid] = secrets } }
        return out
    }

    // MARK: Making and changing links

    /// A new link. Nil if this account isn't an admin or the group has as many as it may.
    @discardableResult
    func makeJoinLink(in id: Conversation.ID, label: String, approval: Bool, expires: Date? = nil, limit: Int? = nil) -> JoinLink? {
        guard let i = index(of: id), let keys = amGroupAdmin(at: i),
              (data.conversations[i].shared?.links?.links.count ?? 0) < GroupLinks.maxLinks,
              let (link, secrets) = JoinLink.make(label: label, approval: approval, expires: expires, limit: limit, creator: keys.publicKey,
                                                  second: linkSecond(at: i, keys: keys)),
              publishLinks(at: i, adding: [link.id: secrets], { $0.links.append(link) }) else { return nil }
        writePreviews(at: i)
        return link
    }

    /// New secrets for a link: every copy of the old one stops working, and its preview is erased. This account becomes
    /// the one whose phone lets people in through it first.
    func resetJoinLink(_ link: UUID, in id: Conversation.ID) {
        guard let i = index(of: id), let keys = amGroupAdmin(at: i), let old = data.conversations[i].shared?.links?.link(link),
              var (fresh, secrets) = old.reset(second: linkSecond(at: i, keys: keys)) else { return }
        fresh.creator = keys.publicKey
        guard publishLinks(at: i, adding: [link: secrets], { links in
            if let n = links.links.firstIndex(where: { $0.id == link }) { links.links[n] = fresh }
        }) else { return }
        erasePreview(old)
        data.conversations[i].shared?.previews?[link.uuidString] = nil
        writePreviews(at: i)
        // A public name opening this link is listed again with its new code.
        if publicName(id)?.link == link { Task { await refreshPublicName(for: id) } }
    }

    func deleteJoinLink(_ link: UUID, in id: Conversation.ID) {
        guard let i = index(of: id), amGroupAdmin(at: i) != nil, let old = data.conversations[i].shared?.links?.link(link) else { return }
        guard publishLinks(at: i, { $0.links.removeAll { $0.id == link } }) else { return }
        erasePreview(old)
        data.conversations[i].shared?.previews?[link.uuidString] = nil
        data.conversations[i].shared?.held?.removeAll { $0.request.link == link }
        save()
        // The public name that opened it has nothing to open any more.
        if publicName(id)?.link == link { Task { await removePublicName(for: id) } }
    }

    /// Takes someone out and turns down any request of theirs from now on. False if the ban list is full.
    @discardableResult
    func banMember(_ fingerprint: String, in id: Conversation.ID) -> Bool {
        guard let i = index(of: id), amGroupAdmin(at: i) != nil, let target = contact(fingerprint, in: data.conversations[i].persona),
              ban(target.signingKey, at: i) else { return false }
        if data.conversations[i].shared?.settings.isMember(target.signingKey) == true, data.conversations[i].canRemove(fingerprint, by: "me") {
            removeGroupMember(fingerprint, at: i)
        }
        return true
    }

    /// Turns down a waiting request and bans its key. False if the ban list is full (the request is still turned down).
    @discardableResult
    func declineAndBan(_ heldID: Data, in id: Conversation.ID) -> Bool {
        guard let i = index(of: id), let held = data.conversations[i].shared?.held?.first(where: { $0.id == heldID }) else { return false }
        declineJoin(heldID, in: id)
        return ban(held.key, at: i)
    }

    private func ban(_ key: Data, at i: Int) -> Bool {
        guard amGroupAdmin(at: i) != nil, (data.conversations[i].shared?.links?.bans.count ?? 0) < GroupLinks.maxBans || data.conversations[i].shared?.links?.bans.contains(key) == true
        else { return false }
        let done = publishLinks(at: i) { links in
            if !links.bans.contains(key) { links.bans.append(key) }
            links.unbans.removeAll { $0 == key }
        }
        data.conversations[i].shared?.held?.removeAll { $0.request.card.signingKey == key }
        save()
        return done
    }

    func unban(_ key: Data, in id: Conversation.ID) {
        guard let i = index(of: id), amGroupAdmin(at: i) != nil else { return }
        _ = publishLinks(at: i) { links in
            links.bans.removeAll { $0 == key }
            links.unbans = Array((links.unbans.filter { $0 != key } + [key]).suffix(GroupLinks.maxUnbans))
        }
    }

    /// The name a banned key was last known by in this group, if any.
    func bannedName(_ key: Data, in id: Conversation.ID) -> String {
        guard let convo = conversation(id) else { return "Someone" }
        return contact(Identity.fingerprint(of: key), in: convo.persona)?.displayName ?? "Someone"
    }

    /// Signs and posts the next version of the links, changed by `change`, with every link's secrets sealed again to the
    /// owner and admins of the moment. An admin whose phone doesn't hold every link's secrets yet (the owner's phone hasn't
    /// sealed them to it) can't change the links; the owner's phone gives such a link new secrets, since nothing else would
    /// let its requests be read.
    private func publishLinks(at i: Int, adding added: [UUID: LinkSecrets] = [:], _ change: (inout GroupLinks) -> Void) -> Bool {
        guard let keys = amGroupAdmin(at: i), let shared = data.conversations[i].shared else { return false }
        let owner = shared.settings.owner == keys.publicKey
        var next = shared.links ?? GroupLinks(group: data.conversations[i].wireID, version: 0)
        change(&next)
        var secrets = heldSecrets(at: i).merging(added) { $1 }
        let missing = next.links.indices.filter { secrets[next.links[$0].id].map(next.links[$0].matches) != true }
        if !missing.isEmpty && !owner { return false }
        for n in missing {
            guard var (fresh, made) = next.links[n].reset(second: linkSecond(at: i, keys: keys)) else { continue }
            fresh.creator = keys.publicKey
            erasePreview(next.links[n])
            next.links[n] = fresh
            secrets[fresh.id] = made
        }
        secrets = secrets.filter { id, _ in next.link(id) != nil }
        let staff = staffCards(at: i)
        next.seal(secrets, to: staff)
        next.version += 1
        next.sign(with: keys)
        guard next.wellFormed else { return false }
        data.conversations[i].shared?.links = next
        data.conversations[i].shared?.linkSecrets = Dictionary(uniqueKeysWithValues: secrets.map { ($0.key.uuidString, $0.value) })
        data.conversations[i].shared?.linksEpoch = shared.current?.number
        if owner {
            let sealedTo = staff.map(\.signingKey).sorted { $0.hex < $1.hex }
            data.conversations[i].shared?.linksSealedTo = sealedTo
            // A version made now with new secrets for every link starts the record afresh.
            let renewedAll = !next.links.isEmpty && next.links.allSatisfy { link in shared.links?.link(link.id)?.secret != link.secret }
            let before = renewedAll ? [] : (shared.linksExposed ?? [])
            data.conversations[i].shared?.linksExposed = Array(Set(before + sealedTo))
        }
        post(.groupLinks(next), at: i)
        save()
        return true
    }

    /// A version of the links from the group's mailbox: taken if an admin signed it and it's newer (or, at the same
    /// number, wins the same tie-break everyone uses). An admin's phone opens its copy of the links' keys. A ban or a use
    /// count this device holds that the new version lost (two admins changed it at once) is put back.
    func adoptLinks(_ next: GroupLinks, from sender: Data, at i: Int) {
        guard let shared = data.conversations[i].shared, next.group == data.conversations[i].wireID,
              shared.settings.isAdmin(next.signer), shared.settings.isMember(sender) || next.signer == sender,
              next.signatureIsValid, next.wellFormed else { return }
        let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID)
        let owner = shared.settings.owner
        if let held = shared.links {
            // The next version from an admin, any later one from the owner, or a competing one that wins (the owner's first).
            let next1 = next.version == held.version + 1
            let ownerJump = next.signer == owner && next.version > held.version
            let competing = next.version == held.version && next != held && next.winsOver(held, settings: shared.settings)
            guard next1 || ownerJump || competing else { return }
            // As the owner: a link that's gone or was reset elsewhere has its old preview erased.
            if let keys, owner == keys.publicKey {
                for old in held.links where next.link(old.id)?.secret != old.secret {
                    erasePreview(old)
                    data.conversations[i].shared?.previews?[old.id.uuidString] = nil
                }
            }
        }
        let held = shared.links
        var keptSecond = false
        data.conversations[i].shared?.links = next
        if let keys, shared.settings.isAdmin(keys.publicKey) {
            // This copy, or (if the owner's phone hasn't sealed one to this account yet) whatever held still fits.
            let before = heldSecrets(at: i)
            var opened = next.open(with: keys) ?? before.filter { id, secrets in next.link(id)?.matches(secrets) == true }
            // An admin whose app is from before build 28 seals the links' keys without the second secret (`LinkSecrets.pq`:
            // its app drops what it doesn't know). The one held here for the very same keys is kept, since requests sealed
            // to its ML-KEM key may be waiting; the owner's phone then seals it to everyone again (below).
            for (id, secrets) in opened where secrets.pq == nil {
                guard let mine = before[id], mine.pq != nil, mine.requestKey == secrets.requestKey, mine.mailbox == secrets.mailbox else { continue }
                opened[id]?.pq = mine.pq
                keptSecond = true
            }
            data.conversations[i].shared?.linkSecrets = Dictionary(uniqueKeysWithValues: opened.map { ($0.key.uuidString, $0.value) })
        } else {
            data.conversations[i].shared?.linkSecrets = nil
        }
        // As the owner: everyone the secrets have been sealed to since the last reset, whoever sealed them.
        if let keys, owner == keys.publicKey {
            data.conversations[i].shared?.linksExposed = Array(Set((shared.linksExposed ?? []) + Array(next.sealedTo)))
        }
        data.conversations[i].shared?.held?.removeAll { item in
            next.link(item.request.link) == nil || next.bans.contains(item.request.card.signingKey)
        }
        // Lost in a competing change: put back.
        if let held, amGroupAdmin(at: i) != nil {
            let lostBans = held.bans.filter { !next.bans.contains($0) && !next.unbans.contains($0) }
            let lostUses = next.links.contains { link in held.link(link.id).map { $0.secret == link.secret && $0.used > link.used } ?? false }
            // Never past the cap (that would push out someone else's ban, and two phones could go back and forth).
            let room = GroupLinks.maxBans - next.bans.count
            if (!lostBans.isEmpty && room >= lostBans.count) || lostUses {
                let posted = publishLinks(at: i) { links in
                    if room >= lostBans.count { links.bans += lostBans.filter { !links.bans.contains($0) } }
                    for n in links.links.indices {
                        if let old = held.link(links.links[n].id), old.secret == links.links[n].secret { links.links[n].used = max(links.links[n].used, old.used) }
                    }
                }
                // That version carries the second secrets kept above too.
                if posted { keptSecond = false }
            }
        }
        // As the owner: the version taken left a link's second secret out, and this phone still holds it. It goes out
        // again, sealed to every admin, so one who became an admin since has it too. (Once per version that drops it, so
        // an admin on an app from before can't make two phones go back and forth.)
        if keptSecond, let keys, owner == keys.publicKey { _ = publishLinks(at: i) { _ in } }
        writePreviews(at: i)
        save()
    }

    // MARK: Previews

    /// The preview of one link as the owner's phone signs it now.
    private func preview(of link: JoinLink, at i: Int, keys: GroupMemberKeys) -> GroupPreview? {
        guard let shared = data.conversations[i].shared else { return nil }
        let s = shared.settings
        var preview = GroupPreview(group: s.group, link: link.id, title: String(s.title.prefix(100)), about: s.about.map { String($0.prefix(500)) },
                                   avatar: Self.thumbnail(s.avatar, side: 160), members: s.members.count, approval: link.approval,
                                   expires: link.expires.map(wholeSecond), requestKey: link.requestPublic, mailbox: link.mailboxSendID,
                                   owner: s.owner, admins: Array(s.admins.prefix(200)), made: wholeSecond(Date()))
        if (preview.avatar?.count ?? 0) > 32 * 1024 { preview.avatar = nil }
        preview.slot = JoinSlot.tag(link.secret)
        // The link's ML-KEM key and the mailbox for requests sealed to it as well. This build never signs a preview that
        // would have requests sealed to the X25519 key alone: a link whose keys this phone holds without the second
        // secret (`LinkSecrets.pq`: one from before build 28, or one another admin just made or reset), or whose keys it
        // doesn't hold at all (no copy this account can open came with the version that made it), gets no preview from
        // this phone until `tendJoinLinks` has put that right, a moment later.
        guard let secrets = heldSecrets(at: i)[link.id], link.matches(secrets),
              let kem = secrets.kemPublicKey, let box = secrets.pqMailboxSendID else { return nil }
        preview.requestKem = kem
        preview.pqMailbox = box
        preview.sign(with: keys)
        return preview
    }

    /// The owner's phone writes every link's preview whose content changed (a new name, size, or set of admins), or that
    /// hasn't been written for a day (so one a link holder deleted or overwrote doesn't stay broken, and openers, who take
    /// a preview only for two weeks after it was made, always find a fresh one). Only the owner signs
    /// previews, and the link names the owner, so nobody who stops being an admin can put out one of their own.
    func writePreviews(at i: Int) {
        guard let keys = amGroupOwner(at: i),
              let links = data.conversations[i].shared?.links else { return }
        let now = Date()
        for link in links.links where link.isOpen(at: now) {
            guard let preview = preview(of: link, at: i, keys: keys), let slot = JoinSlot.keys(link.secret),
                  let sealed = JoinSlot.seal(preview, with: slot) else { continue }
            let mark = data.conversations[i].shared?.previews?[link.id.uuidString]
            if let mark, mark.hash == preview.contentHash, now.timeIntervalSince(mark.at) < 86_400 { continue }
            guard let client = client(nil, lane: "join-\(link.id.uuidString.prefix(8))") else { continue }
            let group = data.conversations[i].id, hash = preview.contentHash, id = link.id.uuidString
            // Marked before it goes, so a slow write isn't started again; put back if it fails.
            var marks = data.conversations[i].shared?.previews ?? [:]
            marks[id] = PreviewMark(hash: hash, at: now)
            data.conversations[i].shared?.previews = marks
            Task { [weak self] in
                let (key, sig, ts) = SpareSlot.proof("pulshade.backup.put.v1", slot, body: sealed)
                let done = (try? await client.putBackup(sealed, key: key, sig: sig, ts: ts)) != nil
                guard !done, let self, let i = self.index(of: group) else { return }
                self.data.conversations[i].shared?.previews?[id] = nil
            }
        }
    }

    private func erasePreview(_ link: JoinLink) {
        guard let slot = JoinSlot.keys(link.secret), let client = client(nil, lane: "join-\(link.id.uuidString.prefix(8))") else { return }
        Task {
            let (key, sig, ts) = SpareSlot.proof("pulshade.backup.del.v1", slot)
            try? await client.deleteBackup(key: key, sig: sig, ts: ts)
        }
    }

    // MARK: Reading requests and answers

    /// How often join and answer mailboxes are looked at while the app is open.
    static let joinPoll: TimeInterval = 15
    /// How long a request through an open link waits for the phone of the admin who made the link before another admin's
    /// phone lets them in instead (so two phones don't both do it).
    static let joinStandIn: TimeInterval = 120

    /// Housekeeping: the owner's phone seals the links' keys again when the admins change (and gives every link new keys
    /// when someone stops being an admin); the links are posted, signed afresh, into a new epoch's mailbox; asks still to
    /// go are sent and old ones dropped; and every join and answer mailbox this device looks after is read, each group's
    /// and each ask's on a connection of its own.
    func tendJoinLinks(force: Bool = false) {
        dropStaleOffers()
        let now = Date()
        for i in data.conversations.indices {
            guard let keys = amGroupAdmin(at: i), let shared = data.conversations[i].shared, let links = shared.links else { continue }
            let staff = Set(staffCards(at: i).map(\.signingKey))
            if shared.settings.owner == keys.publicKey, !links.links.isEmpty {
                let exposed = Set(shared.linksExposed ?? Array(links.sealedTo)).union(links.sealedTo)
                if !exposed.subtracting(staff).isEmpty {
                    // Someone who held the keys isn't an admin now: every link gets new keys.
                    var fresh: [UUID: LinkSecrets] = [:]
                    var renewed: [JoinLink] = []
                    for link in links.links {
                        guard var (next, secrets) = link.reset(second: linkSecond(at: i, keys: keys)) else { continue }
                        next.creator = keys.publicKey
                        erasePreview(link)
                        renewed.append(next)
                        fresh[next.id] = secrets
                    }
                    // (The new keys replace the old ones in what this phone holds only once the version is made.)
                    _ = publishLinks(at: i, adding: fresh) { $0.links = renewed }
                    writePreviews(at: i)
                    continue
                }
                // A new admin gets a copy (judged by who this phone sealed to, so an admin it can't seal to doesn't make it
                // post again and again).
                if !staff.subtracting(shared.linksSealedTo ?? Array(links.sealedTo)).isEmpty {
                    _ = publishLinks(at: i) { _ in }
                    continue
                }
                // A link whose keys were last sealed by an app from before build 28 has no second secret (`LinkSecrets.pq`),
                // so a request through it could only be sealed to its X25519 key; nor has one another admin just made or
                // reset. It gets one here, sealed to the admins with the rest, and its preview is written with the ML-KEM
                // key and the mailbox that come from it. The secret is the one this account's keys give for the link's
                // keys (`linkSecond`), the same every time: if this phone lost what it held and the newest version came
                // from an app that left the secret out, the same mailbox is read again. Only a version that couldn't be
                // posted is remembered (by the links and keys it was for), so it isn't made again at every sync.
                //
                // A link whose keys this phone doesn't hold at all (an admin's version came with no copy this account
                // could open) can't get a preview from it either. The same version gives it new keys, as any version
                // from the owner's phone does for such a link (`publishLinks`): nothing else would let this phone,
                // which signs its preview, name the keys requests are sealed to.
                let held = heldSecrets(at: i)
                var second: [UUID: LinkSecrets] = [:]
                var unheld = Data()
                for link in links.links {
                    guard var secrets = held[link.id], link.matches(secrets) else {
                        unheld += Data(link.id.uuidString.utf8) + link.requestPublic
                        continue
                    }
                    guard secrets.pq == nil else { continue }
                    secrets.pq = keys.linkSecond(requestPublic: link.requestPublic, mailboxSendID: link.mailboxSendID)
                    second[link.id] = secrets
                }
                if !second.isEmpty || !unheld.isEmpty {
                    let which = Data(SHA256.hash(data: second.sorted { $0.key.uuidString < $1.key.uuidString }
                        .reduce(into: unheld) { $0 += Data($1.key.uuidString.utf8) + $1.value.requestKey }))
                    if !secondSecretsFailed.contains(which) {
                        if publishLinks(at: i, adding: second, { _ in }) { writePreviews(at: i) } else { secondSecretsFailed.insert(which) }
                        continue
                    }
                }
            }
            // A new epoch: the links go into its mailbox too, signed afresh (by the owner's phone, or whoever signed last).
            if let current = shared.current?.number, shared.linksEpoch != current,
               shared.settings.owner == keys.publicKey || links.signer == keys.publicKey {
                _ = publishLinks(at: i) { _ in }
            }
        }
        // Only written when something goes: any write to `data`, even one that changes nothing, redraws every screen
        // that shows it, and this runs on every sync.
        if data.joinAsks.contains(where: { now.timeIntervalSince($0.asked) > JoinAsk.life }) {
            data.joinAsks.removeAll { now.timeIntervalSince($0.asked) > JoinAsk.life }
            save()
        }
        for ask in data.joinAsks where !ask.sent { sendAsk(ask.id) }
        guard force || now.timeIntervalSince(lastJoinPoll) >= Self.joinPoll else { return }
        lastJoinPoll = now
        for convo in data.conversations {
            guard let i = index(of: convo.id), amGroupAdmin(at: i) != nil, let links = convo.shared?.links else { continue }
            let secrets = heldSecrets(at: i)
            let served = links.links.compactMap { link in secrets[link.id].map { (link, $0) } }
            guard !served.isEmpty else { continue }
            readJoinMailboxes(convo.id, served)
        }
        for ask in data.joinAsks where ask.sent && !ask.declined { readAnswers(ask) }
    }

    /// Reads a group's link mailboxes, and each link's held box (`JoinHeldBox`) where requests waiting for a yes go once a
    /// link's mailbox holds more than one fetch shows (the relay hands over at most 64 from a mailbox at a time, and
    /// requests waiting for a yes are not taken off it, so the 65th and later were never seen).
    private func readJoinMailboxes(_ group: UUID, _ served: [(JoinLink, LinkSecrets)]) {
        let lane = "joins|\(group.uuidString)"
        guard !joinPolling.contains(lane), let client = client(nil, lane: lane) else { return }
        joinPolling.insert(lane)
        // Each link's own mailbox, and the one requests sealed to both its keys go to (`LinkSecrets.pqMailbox`).
        let byMailbox = Dictionary(served.flatMap { item in [item.1.mailbox, item.1.pqMailbox].compactMap { $0 }.map { ($0, item) } },
                                   uniquingKeysWith: { a, _ in a })
        // Each link's two held boxes (`JoinHeldBox`): the first, and the one for requests sealed to both keys.
        let byBox = Dictionary(served.flatMap { item in
            [false, true].compactMap { second in JoinHeldBox.receiveKey(item.1, second: second).map { ($0, (item.0, item.1, second)) } }
        }, uniquingKeysWith: { a, _ in a })
        Task { [weak self] in
            // Every held box is read from the start each time (what is in it is kept a week), a few answers' worth at most.
            var envelopes: [RelayEnvelope] = []
            var boxMail: [RelayClient.GroupMail] = []
            var boxesRead = true
            do {
                var cursors = Dictionary(byBox.keys.map { ($0, UInt64(0)) }, uniquingKeysWith: { a, _ in a })
                var first = true
                for _ in 0..<8 {
                    let answer = try await client.fetch(first ? Array(byMailbox.keys) : [], groups: cursors.map { ($0.key, $0.value) })
                    if first { envelopes = answer.envelopes }
                    first = false
                    boxMail += answer.groups
                    for mail in answer.groups { cursors[mail.receiveKey] = max(cursors[mail.receiveKey] ?? 0, mail.seq) }
                    boxesRead = !answer.more
                    if !answer.more { break }
                }
            } catch {
                // A fetch that failed says nothing about what's waiting: the held list stays as it is.
                self?.joinPolling.remove(lane)
                return
            }
            guard let self else { return }
            self.joinPolling.remove(lane)
            var done: [RelayEnvelope] = []
            var seen: [UUID: Set<Data>] = [:]
            var admitting: [(JoinRequest, UUID, RelayEnvelope)] = []
            var perMailbox: [Data: Int] = [:]
            var toBox: [(RelayEnvelope, LinkSecrets, Bool)] = []
            // What each held box holds (by the box's receive key): notes of requests another admin decided first, then
            // the requests. Each box is taken on its own. A note counts only for requests that are in the box it is in,
            // and a box only holds the kind of request that goes with it. The first box's keys come from a value the
            // relay sees (`JoinHeldBox`), so the relay could put notes and copies of its own there: kept apart like
            // this, those can do nothing to a request sealed to both keys, nor fill the list of requests dealt with.
            var boxed: [Data: Set<Data>] = [:]
            var decided: [Data: Set<Data>] = [:]
            for mail in boxMail {
                guard let (_, secrets, second) = byBox[mail.receiveKey],
                      let named = JoinHeldBox.openDecided(mail.blob, secrets, second: second) else { continue }
                decided[mail.receiveKey, default: []].formUnion(named)
            }
            for mail in boxMail {
                // Each request is sealed again for the held box (`JoinHeldBox.sealRequest`); it is judged, and known, by
                // the request inside, the same bytes as came to the link's mailbox. One sealed to both keys counts only
                // in the second box, one sealed the old way only in the first.
                guard let (link, secrets, second) = byBox[mail.receiveKey],
                      let request = JoinHeldBox.openRequest(mail.blob, secrets, second: second),
                      (request.first == EnvelopeCore.versionPQ) == second else { continue }
                let digest = Data(SHA256.hash(data: request).prefix(16))
                boxed[mail.receiveKey, default: []].insert(digest)
                if decided[mail.receiveKey]?.contains(digest) == true {
                    // Decided by another admin. Remembered as dealt with: in full if this phone had read it (and so
                    // checked it), otherwise as one of those that go first when the list is full, since nothing here
                    // has checked that it is a request at all.
                    if let i = self.index(of: group) {
                        let known = self.data.conversations[i].shared?.held?.contains { $0.request.link == link.id && $0.digest == digest } == true
                        self.markHandled(digest, at: i, turnedAway: !known)
                        self.data.conversations[i].shared?.held?.removeAll { $0.request.link == link.id && $0.digest == digest }
                    }
                    continue
                }
                let envelope = RelayEnvelope(receiveKey: mail.receiveKey, id: mail.seq, blob: request, deposited: mail.deposited)
                switch self.readRequest(envelope, link: link, secrets: secrets, group: group, boxed: true, second: second) {
                case .done, .wait: break
                case let .held(id): seen[link.id, default: []].insert(id)
                case let .admit(request): admitting.append((request, link.id, envelope))
                }
            }
            for envelope in envelopes {
                guard let (link, secrets) = byMailbox[envelope.receiveKey] else { continue }
                perMailbox[envelope.receiveKey, default: 0] += 1
                // Already moved to the held box that goes with this mailbox (and not yet let go of here): only taken off.
                let itsBox = JoinHeldBox.receiveKey(secrets, second: secrets.pqMailbox == envelope.receiveKey)
                if itsBox.flatMap({ boxed[$0] })?.contains(Data(SHA256.hash(data: envelope.blob).prefix(16))) == true {
                    done.append(envelope)
                    continue
                }
                // Which of the link's two mailboxes it came through. Each takes one kind of request: one sealed the old
                // way in the mailbox for requests sealed to both keys (or the other way round) is only taken off.
                let second = secrets.pqMailbox == envelope.receiveKey
                guard (envelope.blob.first == EnvelopeCore.versionPQ) == second else {
                    done.append(envelope)
                    continue
                }
                switch self.readRequest(envelope, link: link, secrets: secrets, group: group, second: second) {
                case .done: done.append(envelope)
                case let .held(id):
                    seen[link.id, default: []].insert(id)
                    toBox.append((envelope, secrets, second))
                case .wait: break
                case let .admit(request): admitting.append((request, link.id, envelope))
                }
            }
            // Everyone let in this time goes in one change to the settings.
            if !admitting.isEmpty, let i = self.index(of: group),
               self.admitAll(admitting.map { ($0.0, $0.1) }, at: i) {
                done += admitting.map(\.2)
            }
            // A link's mailbox that gave a full answer may hold more than it showed: the requests waiting for a yes move to
            // the held box that goes with it (sealed again; see `JoinHeldBox` for what that keeps from the relay), and come
            // off the mailbox once they're there, so the next look shows the ones after them. (Apps from before build 25
            // read only the link's mailbox, so an admin on one sees only the requests that never had to move.)
            let full = Set(perMailbox.filter { $0.value >= RelayClient.itemsPerMailbox }.map(\.key))
            for (envelope, secrets, second) in toBox where full.contains(envelope.receiveKey) {
                guard let copy = JoinHeldBox.sealRequest(envelope.blob, secrets, second: second),
                      let box = JoinHeldBox.sendID(secrets, second: second) else { continue }
                do {
                    try await client.depositGroup(copy, to: box, days: JoinHeldBox.days, wake: false,
                                                  prove: !self.joinBoxesStarted.contains(box))
                    self.joinBoxesStarted.insert(box)
                    done.append(envelope)
                    if let i = self.index(of: group), let n = self.data.conversations[i].shared?.held?.firstIndex(where: {
                        $0.digest == Data(SHA256.hash(data: envelope.blob).prefix(16)) }) {
                        self.data.conversations[i].shared?.held?[n].boxed = true
                    }
                } catch {
                    break
                }
            }
            // Held requests no longer on the relay were decided by another admin (or ran out, or this phone let them in
            // after they waited): they go here too. Open links as well as ones that need approval, since an open link's
            // phone holds requests too once it has let in its hourly share. Only for a mailbox the relay returned in full,
            // and only once the held boxes were read to the end.
            if let i = self.index(of: group), boxesRead {
                for (link, secrets) in served where (perMailbox[secrets.mailbox] ?? 0) < RelayClient.itemsPerMailbox
                    && (secrets.pqMailbox.flatMap { perMailbox[$0] } ?? 0) < RelayClient.itemsPerMailbox {
                    self.data.conversations[i].shared?.held?.removeAll { $0.request.link == link.id && !(seen[link.id] ?? []).contains($0.id) }
                }
            }
            // Only envelopes of the links' own mailboxes are taken off: a held box is a group mailbox, read by every admin.
            done = done.filter { byMailbox[$0.receiveKey] != nil }
            if !done.isEmpty { try? await client.ack(done) }
            if !done.isEmpty || !seen.isEmpty || !admitting.isEmpty || !boxMail.isEmpty { self.save() }
        }
    }

    private func readAnswers(_ ask: JoinAsk) {
        let lane = "ask|\(ask.id.uuidString)"
        guard !joinPolling.contains(lane), let client = client(nil, lane: lane) else { return }
        joinPolling.insert(lane)
        let id = ask.id, reply = ask.reply
        Task { [weak self] in
            let envelopes = (try? await client.fetch([reply])) ?? []
            guard let self else { return }
            self.joinPolling.remove(lane)
            guard !envelopes.isEmpty else { return }
            let settled = envelopes.filter { self.readAnswer($0, ask: id) }
            if !settled.isEmpty { try? await client.ack(settled) }
        }
    }

    private enum RequestOutcome { case done, held(Data), wait, admit(JoinRequest) }

    /// How many people one link lets in on its own in an hour. Past it, requests wait for an admin's yes, as on a link
    /// that needs approval, so someone with the link can't fill the group (and its mailbox's daily allowance) with
    /// made-up members.
    static let admitsPerHour = 30

    /// A request through one of the group's links. Through an open link the phone of the admin who made it lets them in at
    /// once (another admin's after a couple of minutes); through one that needs approval it's kept for a yes; a banned key,
    /// or a link that's used up or past its date, gets "no"; anything not genuine is dropped.
    private func readRequest(_ envelope: RelayEnvelope, link: JoinLink, secrets: LinkSecrets, group: UUID, boxed: Bool = false,
                             second: Bool = false) -> RequestOutcome {
        guard let i = index(of: group), let keys = amGroupAdmin(at: i), let shared = data.conversations[i].shared,
              let current = shared.links?.link(link.id), current.mailboxSendID == link.mailboxSendID else { return .done }
        let gid = data.conversations[i].wireID
        // One already dealt with, sent again (by the relay, say): nothing more to do.
        let digest = Data(SHA256.hash(data: envelope.blob).prefix(16))
        if shared.hasHandled(digest) { return .done }
        let cacheKey = digest.hex
        let request: JoinRequest
        let sealedAt: Date
        if let known = joinOpened[cacheKey] {
            (request, sealedAt) = known
        } else if let kept = shared.held?.first(where: { $0.digest == digest && $0.request.link == link.id }) {
            // Held already (before a relaunch, say): it was judged when it was first read, and isn't judged again by its age
            // until it is past a request's life.
            (request, sealedAt) = (kept.request, kept.sent ?? kept.seen)
        } else {
            // A request is taken until it is a week old (`HeldJoin.maxAge`): one that waited on the relay, or went late
            // from an asker's phone that was offline, still reaches the admins. One a day old or more is never let in on
            // its own (`HeldJoin.freshFor`). One dated more than a few minutes ahead (clocks differ a little) is dropped: dated
            // later, it would stay "fresh" for longer than the requests dealt with are remembered.
            guard let opened = JoinSeal.open(envelope.blob, with: secrets), case let .request(found) = opened.mail,
                  found.group == gid, found.link == link.id, found.wellFormed,
                  opened.signer == found.card.signingKey, opened.agreement == found.card.agreementKey,
                  found.card.verified(group: gid), opened.at.timeIntervalSince(max(Date(), RelayClock.now)) < HeldJoin.clockSkew,
                  -opened.at.timeIntervalSinceNow < HeldJoin.maxAge else { return .done }
            (request, sealedAt) = (found, opened.at)
            if joinOpened.count >= 500, let oldest = joinOpened.keys.first { joinOpened[oldest] = nil }
            joinOpened[cacheKey] = (found, opened.at)
        }
        if Date().timeIntervalSince(sealedAt) >= HeldJoin.maxAge {
            data.conversations[i].shared?.held?.removeAll { $0.digest == digest }
            return .done
        }
        let key = request.card.signingKey
        if shared.links?.bans.contains(key) == true { answer(.declined(group: gid), to: request, at: i); markHandled(digest, at: i, turnedAway: true); return .done }
        if shared.settings.isMember(key) {
            // In already: the answer may have gone astray, so it goes again, but only from the phone that lets people in
            // through this link and not more than once a day per person.
            if current.creator == keys.publicKey, let epoch = shared.current {
                answer(.admitted(GroupInvite(settings: shared.settings, epoch: epoch)), to: request, at: i, every: 86_400)
            }
            return .done
        }
        guard current.isOpen(), shared.settings.members.count < GroupSettings.maxMembers else {
            answer(.declined(group: gid), to: request, at: i)
            markHandled(digest, at: i, turnedAway: true)
            return .done
        }
        let recent = (joinAdmits[link.id] ?? []).filter { Date().timeIntervalSince($0) < 3600 }
        joinAdmits[link.id] = recent
        let late = Date().timeIntervalSince(sealedAt) >= HeldJoin.freshFor
        if current.approval || recent.count >= Self.admitsPerHour || late {
            var held = shared.held ?? []
            let id = HeldJoin(request: request, envelope: envelope.id, seen: Date()).id
            // `second`: which of the link's two mailboxes it came through (to take it off the right one, or name it in the
            // right held box, once someone decides).
            if let n = held.firstIndex(where: { $0.id == id }) {
                if held[n].digest == digest {
                    // The same request, moved to the held box since.
                    if boxed, held[n].boxed != true { held[n].boxed = true; held[n].envelope = envelope.id; held[n].second = second ? true : nil }
                } else if held[n].digest == nil || !boxed || held[n].boxed == true {
                    // Another request from the same person through this link (or one held before build 25): this one is
                    // the one decided on, unless it is in the held box and the other in the link's own mailbox.
                    held[n].envelope = envelope.id
                    held[n].digest = digest
                    held[n].sent = sealedAt
                    held[n].boxed = boxed ? true : nil
                    held[n].second = second ? true : nil
                }
            } else {
                held.append(HeldJoin(request: request, envelope: envelope.id, seen: Date(), digest: digest, sent: sealedAt,
                                     boxed: boxed ? true : nil, second: second ? true : nil))
                noteJoinRequest(at: i)
            }
            // At most so many per link: the oldest go first.
            let forLink = held.filter { $0.request.link == link.id }
            if forLink.count > HeldJoin.maxPerLink, let oldest = forLink.min(by: { $0.seen < $1.seen }) {
                held.removeAll { $0.id == oldest.id }
            }
            data.conversations[i].shared?.held = held
            return .held(id)
        }
        // Only one phone lets them in straight away: the leading device of the admin who made the link. Another of that
        // account's devices, or another admin's, steps in later if it hasn't.
        let first = current.creator == keys.publicKey
        if !first {
            if joinFirstSeen.count > 2_000 { joinFirstSeen = joinFirstSeen.filter { Date().timeIntervalSince($0.value) < 3600 } }
            let seenAt = joinFirstSeen[cacheKey] ?? Date()
            joinFirstSeen[cacheKey] = seenAt
            let wait = current.creator == keys.publicKey ? Self.joinStandIn / 2 : Self.joinStandIn
            guard Date().timeIntervalSince(seenAt) > wait else { return .wait }
        }
        // Not on settings that may be days behind: the newcomer would be put in a version the others don't follow. The
        // request stays where it is, and is looked at again as soon as the group has been read (`noteGroupsFetched`).
        guard hasReadThrough(at: i) else { return .wait }
        markHandled(digest, at: i)
        return .admit(request)
    }

    /// Remembers a request as dealt with for as long as it could still be taken, so the relay can't replay it.
    private func markHandled(_ digest: Data, at i: Int, turnedAway: Bool = false) {
        data.conversations[i].shared?.noteHandled(digest, turnedAway: turnedAway, ahead: RelayClock.now)
    }

    /// Tells the admins a request is waiting, at most once every ten minutes per group, without the name the requester
    /// chose (it could say anything).
    private func noteJoinRequest(at i: Int) {
        let id = data.conversations[i].id
        guard !data.conversations[i].muted, data.security.notifications,
              Date().timeIntervalSince(joinNotified[id] ?? .distantPast) > 600 else { return }
        joinNotified[id] = Date()
        // The group's name only when notifications may show names: the system keeps this text outside the vault.
        let title = data.security.notificationContent == .hidden ? "PULSHADE" : data.conversations[i].title
        Notifier.shared.post((title, "Someone asked to join"), conversation: id, sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
    }

    /// Puts everyone who asked (and may come in) into the group in one change to the settings, and tells each of them. A
    /// new epoch comes first, so they read from when they joined. False if they
    /// couldn't be added (the change wasn't one this account may make, or the settings would be too big).
    private func admitAll(_ requests: [(JoinRequest, UUID)], at i: Int) -> Bool {
        guard amGroupAdmin(at: i) != nil, var shared = data.conversations[i].shared else { return false }
        var seenKeys = Set<Data>()
        let fresh = requests.filter { request, _ in
            !shared.settings.isMember(request.card.signingKey) && seenKeys.insert(request.card.signingKey).inserted
        }
        guard !fresh.isEmpty else { return true }
        // A group's newcomers always start in a new epoch (see `invite`); none is let in if it couldn't be made.
        if shared.settings.kind == .group || shared.chatInEpoch {
            let before = shared.settings.epoch
            startEpoch(at: i, without: [])
            guard let updated = data.conversations[i].shared else { return false }
            shared = updated
            if shared.settings.kind == .group, shared.settings.epoch == before { return false }
        }
        var next = shared.settings
        let room = GroupSettings.maxMembers - next.members.count
        let taken = Array(fresh.prefix(max(0, room)))
        next.members += taken.map { $0.0.card.withoutAvatar }
        guard !taken.isEmpty, publishSettings(next, at: i), let settings = data.conversations[i].shared?.settings,
              let epoch = data.conversations[i].shared?.current else { return false }
        for (request, link) in taken {
            if let avatar = request.card.avatar { noteAvatar(avatar, of: request.card, at: i) }
            answer(.admitted(GroupInvite(settings: settings, epoch: epoch)), to: request, at: i)
            joinAdmits[link, default: []].append(Date())
        }
        // Anyone left over because the group filled while they waited is told no, so their app isn't left waiting for
        // an answer that can't come (the caller lets go of their requests once they're answered).
        for (request, _) in fresh.dropFirst(taken.count) {
            answer(.declined(group: data.conversations[i].wireID), to: request, at: i)
        }
        let counts = Dictionary(grouping: taken, by: \.1).mapValues(\.count)
        _ = publishLinks(at: i) { links in
            for (link, count) in counts { if let n = links.links.firstIndex(where: { $0.id == link }) { links.links[n].used += count } }
        }
        return true
    }

    /// An admin says yes to a request waiting for approval (`HeldJoin.id`).
    func approveJoin(_ heldID: Data, in id: Conversation.ID) {
        decide(heldID, in: id, yes: true)
    }

    func declineJoin(_ heldID: Data, in id: Conversation.ID) {
        decide(heldID, in: id, yes: false)
    }

    private func decide(_ heldID: Data, in id: Conversation.ID, yes: Bool) {
        guard let i = index(of: id), amGroupAdmin(at: i) != nil,
              let held = data.conversations[i].shared?.held?.first(where: { $0.id == heldID }),
              let link = data.conversations[i].shared?.links?.link(held.request.link) else { return }
        if yes, link.isOpen() {
            // Kept, and left on the relay, if they couldn't be added: nothing is lost.
            guard admitAll([(held.request, link.id)], at: i) else { return }
        } else {
            answer(.declined(group: data.conversations[i].wireID), to: held.request, at: i)
        }
        letGo([held], at: i)
    }

    /// Says no to every request waiting through a link (or through every link, with nil), at once.
    func declineAllJoins(link: UUID?, in id: Conversation.ID) {
        guard let i = index(of: id), amGroupAdmin(at: i) != nil else { return }
        let waiting = (data.conversations[i].shared?.held ?? []).filter { link == nil || $0.request.link == link }
        guard !waiting.isEmpty else { return }
        for held in waiting { answer(.declined(group: data.conversations[i].wireID), to: held.request, at: i) }
        letGo(waiting, at: i)
    }

    /// Requests decided here go from the held list and are remembered as dealt with; on the relay they come off the link's
    /// mailbox, and for those in a held box a note names them there, so the other admins' phones drop them too.
    private func letGo(_ decided: [HeldJoin], at i: Int) {
        let id = data.conversations[i].id
        let ids = Set(decided.map(\.id))
        data.conversations[i].shared?.held?.removeAll { ids.contains($0.id) }
        for digest in decided.compactMap(\.digest) { markHandled(digest, at: i) }
        save()
        let secrets = heldSecrets(at: i)
        guard let client = client(nil, lane: "joins|\(id.uuidString)") else { return }
        var acks: [RelayEnvelope] = []
        var notes: [(Data, Data)] = []
        for (link, group) in Dictionary(grouping: decided, by: \.request.link) {
            guard let secrets = secrets[link] else { continue }
            acks += group.filter { $0.boxed != true }.map {
                RelayEnvelope(receiveKey: $0.second == true ? secrets.pqMailbox ?? secrets.mailbox : secrets.mailbox, id: $0.envelope,
                              blob: Data(), deposited: nil)
            }
            // Each note goes to the held box its requests wait in.
            for second in [false, true] {
                let boxed = group.filter { $0.boxed == true && ($0.second == true) == second }.compactMap(\.digest)
                guard let box = JoinHeldBox.sendID(secrets, second: second) else { continue }
                for chunk in stride(from: 0, to: boxed.count, by: JoinHeldBox.maxPerNote).map({ Array(boxed[$0..<min($0 + JoinHeldBox.maxPerNote, boxed.count)]) }) {
                    if let note = JoinHeldBox.decided(chunk, secrets, second: second) { notes.append((note, box)) }
                }
            }
        }
        Task {
            if !acks.isEmpty { try? await client.ack(acks) }
            for (note, box) in notes {
                _ = try? await client.depositGroup(note, to: box, days: JoinHeldBox.days, wake: false)
            }
        }
    }

    /// Sends an answer to whoever asked, from this account's key in the group to theirs. It doesn't wake their phone (the
    /// mailbox is one they chose, and their app is looking for the answer), and the same person isn't answered again
    /// within ten minutes.
    private func answer(_ mail: JoinMail, to request: JoinRequest, at i: Int, every gap: TimeInterval = 600) {
        // By who asked (whatever mailbox they named, so asking with many mailboxes doesn't get many answers) and by the kind
        // of answer, so a yes doesn't hold back a later no.
        let kind: String
        var mail = mail
        var waits: String?
        switch mail {
        case let .admitted(invite):
            kind = "yes"
            // Settings too big to go inline go up to the blob store; the answer waits until they're there.
            if SettingsRef.needsBlob(invite.settings, limit: settingsInlineLimit), var shared = data.conversations[i].shared {
                guard let (ref, done) = settingsBlob(invite.settings, in: &shared) else { return }
                data.conversations[i].shared = shared
                mail = .admittedRef(GroupInviteRef(invite, settings: ref))
                waits = done ? nil : ref.id
                if !done { tendSettingsUploads() }
            }
        case .admittedRef: kind = "yes"
        case .declined: kind = "no"
        case .request: kind = "?"
        }
        let convo = data.conversations[i].id
        let mark = request.card.signingKey.hex + "|" + kind
        guard Date().timeIntervalSince(joinAnswered[mark] ?? .distantPast) > gap,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              let blob = JoinSeal.seal(mail, from: keys, to: request.card),
              let client = client(nil, lane: "joins|\(data.conversations[i].id.uuidString)") else { return }
        if joinAnswered.count > 2_000 { joinAnswered = joinAnswered.filter { Date().timeIntervalSince($0.value) < 86_400 } }
        let answered = Date()
        joinAnswered[mark] = answered
        let to = request.reply
        Task { [weak self] in
            if let waits {
                // At most a quarter of an hour; the asker asks again if it takes longer.
                for _ in 0..<300 {
                    guard let upload = self?.settingsUpload(waits, convo: convo) else {
                        self?.forgetAnswer(mark, at: answered)
                        return
                    }
                    if upload.done { break }
                    try? await Task.sleep(for: .seconds(3))
                }
                guard self?.settingsUpload(waits, convo: convo)?.done == true else {
                    self?.forgetAnswer(mark, at: answered)
                    return
                }
            }
            for delay in [0.0, 5, 30] {
                try? await Task.sleep(for: .seconds(delay))
                if (try? await client.deposit(blob, to: to, wake: false)) != nil { return }
            }
            self?.forgetAnswer(mark, at: answered)
        }
    }

    /// An answer that never got through isn't counted as given: whoever asks again is answered at once, not a day later.
    private func forgetAnswer(_ mark: String, at time: Date) {
        if joinAnswered[mark] == time { joinAnswered[mark] = nil }
    }

    // MARK: Asking to join

    /// Reads a link's preview from the relay and checks it's from the admin the link names.
    func previewGroup(_ code: GroupLinkCode) async -> GroupPreview? {
        guard let slot = JoinSlot.keys(code.secret), let client = client(nil, lane: "join-preview|\(UUID().uuidString)") else { return nil }
        let (key, sig, ts) = SpareSlot.proof("pulshade.backup.get.v1", slot)
        guard let blob = try? await client.backup(key: key, sig: sig, ts: ts, limit: JoinSlot.maxBlob), let preview = JoinSlot.open(blob, with: slot),
              preview.verified(by: code) else { return nil }
        // A link this device has seen with its ML-KEM key keeps it here: a preview without it (the owner's last one from
        // before build 28, put back by the relay or by someone holding the link, which is still taken from a link seen
        // for the first time until `GroupPreview.classicalUntil`) isn't taken for this link again.
        let tag = JoinSlot.tag(code.secret)
        if preview.hybrid == nil {
            guard !data.hybridLinks.contains(tag) else { return nil }
        } else if data.hybridLinks.last != tag {
            // Seen again counts as seen lately, so a link still in use isn't the one that goes when the list is full.
            data.hybridLinks = Array((data.hybridLinks.filter { $0 != tag } + [tag]).suffix(AppData.maxHybridLinks))
            save()
        }
        return preview
    }

    /// Whether you're already in the group a preview is for, as this persona.
    func isInGroup(_ preview: GroupPreview, persona: UUID?) -> Bool {
        guard let i = groupIndex(preview.group, persona: persona) else { return false }
        return data.conversations[i].shared.map { !$0.gone } == true
    }

    /// The conversation for a group you're in as this persona, if any.
    func conversationID(forGroup group: UUID, persona: UUID?) -> Conversation.ID? {
        groupIndex(group, persona: persona).map { data.conversations[$0].id }
    }

    /// Asks to join, as `persona`, with a key made for this group alone. The answer comes to a mailbox made for it.
    func askToJoin(_ preview: GroupPreview, note: String = "", persona: UUID?) {
        guard !isInGroup(preview, persona: persona),
              !data.joinAsks.contains(where: { $0.group == preview.group && $0.persona == persona && !$0.declined }),
              let keys = memberKeys(persona, group: preview.group), var card = myCard(persona, group: preview.group) else { return }
        if (card.avatar?.count ?? 0) > 16 * 1024 { card.avatar = nil }
        let reply = Data.random(32)
        let words = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = JoinRequest(group: preview.group, link: preview.link, card: card, reply: Mailbox.sendID(for: reply),
                                  note: words.isEmpty ? nil : String(words.prefix(200)), at: RelayClock.now)
        // Sealed to both of the link's request keys, and sent to the mailbox for such requests. Only a preview from an
        // owner whose app is from before build 28 has no ML-KEM key (and is taken at all only until
        // `GroupPreview.classicalUntil`): a request through it is sealed the way that app's admins can read.
        let sealed: Data?, mailbox: Data
        if let hybrid = preview.hybrid {
            (sealed, mailbox) = (JoinSeal.seal(.request(request), from: keys, to: preview.requestKey, kem: hybrid.kem), hybrid.mailbox)
        } else {
            (sealed, mailbox) = (JoinSeal.sealClassical(.request(request), from: keys, to: preview.requestKey), preview.mailbox)
        }
        guard let blob = sealed else { return }
        data.joinAsks.removeAll { $0.group == preview.group && $0.persona == persona }
        let ask = JoinAsk(group: preview.group, persona: persona, title: preview.title, avatar: preview.avatar, approval: preview.approval,
                          reply: reply, request: blob, mailbox: mailbox, owner: preview.owner, staff: Array(preview.staff))
        data.joinAsks.append(ask)
        save()
        sendAsk(ask.id)
    }

    func cancelJoinAsk(_ id: UUID) {
        data.joinAsks.removeAll { $0.id == id }
        save()
    }

    private func sendAsk(_ id: UUID) {
        guard !joinSending.contains(id), let ask = data.joinAsks.first(where: { $0.id == id }), !ask.sent,
              let client = client(nil, lane: "ask|\(id.uuidString)") else { return }
        joinSending.insert(id)
        Task { [weak self] in
            let sent = (try? await client.deposit(ask.request, to: ask.mailbox, wake: true)) != nil
            guard let self else { return }
            self.joinSending.remove(id)
            guard sent, let n = self.data.joinAsks.firstIndex(where: { $0.id == id }) else { return }
            self.data.joinAsks[n].sent = true
            self.save()
            self.tendJoinLinks(force: true)
        }
    }

    /// An answer to one of your asks: in, with what's needed to read the group, or turned down. Taken only from the owner
    /// or an admin the preview named, with settings one of them signed that keep the same owner, so whoever else got hold
    /// of the link can't hand you a group of their own. False while it must stay in its mailbox (its settings are still being
    /// fetched).
    private func readAnswer(_ envelope: RelayEnvelope, ask id: UUID) -> Bool {
        guard let n = data.joinAsks.firstIndex(where: { $0.id == id }) else { return true }
        let ask = data.joinAsks[n]
        let staff = Set(ask.staff + [ask.owner])
        guard let keys = memberKeys(ask.persona, group: ask.group), let opened = JoinSeal.openAnswer(envelope.blob, with: keys),
              staff.contains(opened.signer) else { return true }
        switch opened.mail {
        case let .declined(group) where group == ask.group:
            data.joinAsks[n].declined = true
        case let .admitted(invite):
            guard takeAdmission(invite, signer: opened.signer, ask: id) else { return true }
        case let .admittedRef(ref):
            // The settings are on the blob store: fetched, then checked the same way. The answer stays in its mailbox until
            // that is done, so a fetch that fails is tried again on the next look.
            return !fetchAdmission(ref, signer: opened.signer, ask: id, answer: envelope)
        default:
            break
        }
        save()
        return true
    }

    /// An answer letting this device in, taken only from the owner or an admin the preview named, with settings one of them
    /// signed that keep the same owner and name this device. False if it couldn't be taken.
    private func takeAdmission(_ invite: GroupInvite, signer: Data, ask id: UUID) -> Bool {
        guard let ask = data.joinAsks.first(where: { $0.id == id }), let keys = memberKeys(ask.persona, group: ask.group) else { return false }
        let staff = Set(ask.staff + [ask.owner])
        let s = invite.settings
        guard staff.contains(signer), s.group == ask.group, s.kind == .group, s.owner == ask.owner, staff.contains(s.signer), s.signatureIsValid,
              s.wellFormed(), s.isAdmin(s.signer), s.isAdmin(signer), s.isMember(keys.publicKey),
              invite.epoch.isValid, s.epoch == invite.epoch.number, s.epochCheck == invite.epoch.check,
              joinedThroughLink(invite, persona: ask.persona) else { return false }
        data.joinAsks.removeAll { $0.id == id }
        return true
    }

    /// An admission whose settings are on the blob store: fetched once at a time, then taken like any other. `answer`, the
    /// envelope it came in, is let go of once the settings were read, or can't be had any more. False if it isn't one to fetch.
    private func fetchAdmission(_ ref: GroupInviteRef, signer: Data, ask id: UUID, answer: RelayEnvelope) -> Bool {
        guard let ask = data.joinAsks.first(where: { $0.id == id }), ref.settings.isValid, ref.settings.group == ask.group else { return false }
        guard !admissionFetching.contains(ref.settings.id), let relay = blobClient() else { return true }
        admissionFetching.insert(ref.settings.id)
        Task { [weak self] in
            defer { RelayClient.retire(lane: relay.lane) }
            let (plain, gone) = await Self.fetchSettings(ref.settings, from: relay)
            guard let self else { return }
            self.admissionFetching.remove(ref.settings.id)
            guard plain != nil || gone else { return }
            if let plain, let s = ref.settings.settings(from: plain), self.takeAdmission(ref.invite(s), signer: signer, ask: id) { self.save() }
            try? await self.client(nil, lane: "ask|\(id.uuidString)")?.ack([answer])
        }
        return true
    }

    /// In through a link: the group is added (or, if you'd been in it before, picked up again), already a member. A group
    /// you're in now only moves on to settings that follow from the ones held; one you'd left only comes back under the
    /// same owner. False if the answer couldn't be taken.
    private func joinedThroughLink(_ invite: GroupInvite, persona: UUID?) -> Bool {
        let s = invite.settings
        if let i = groupIndex(s.group, persona: persona) {
            // An older-style group under the same id is never taken over this way.
            guard data.conversations[i].kind == .group, data.conversations[i].shared != nil else { return false }
            if var shared = data.conversations[i].shared, !shared.gone {
                guard s == shared.settings || shared.settings.accepts(s) || shared.settings.acceptsJump(s) else { return false }
                install(invite.epoch, in: &shared)
                if s != shared.settings { shared.movedOn(from: shared.settings) }
                shared.settings = s
                shared.joining = false
                shared.missedKey = false
                data.conversations[i].shared = shared
            } else {
                guard let old = data.conversations[i].shared, old.settings.owner == s.owner else { return false }
                // Left (or was taken out) before: back in, with only what the group says now.
                data.conversations[i].shared = SharedGroup(settings: s, epochs: [invite.epoch])
                withAnimation(.snappy) { data.conversations[i].messages.append(Message(sender: "system", text: "You joined again", date: Date())) }
            }
            applyGroupSettings(at: i)
        } else {
            let place = newGroupPlace(s.group, persona: persona)
            var convo = Conversation(id: place.id, kind: .group, title: String(s.title.prefix(80)), avatar: s.avatar, members: [])
            convo.groupID = place.groupID
            convo.persona = persona
            convo.shared = SharedGroup(settings: s, epochs: [invite.epoch])
            withAnimation(.snappy) { data.conversations.insert(convo, at: 0) }
            if let i = groupIndex(s.group, persona: persona) {
                applyGroupSettings(at: i)
            }
        }
        return true
    }
}
