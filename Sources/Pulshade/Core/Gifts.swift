import Foundation
import CryptoKit
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// What the relay said to parking a gift: it holds the copy, it said no (with the status), or nothing was heard.
enum GiftParked: Equatable { case parked, refused(Int), unknown }
/// What the relay said to a gift's token: the copy, nothing waits under it, or nothing was heard.
enum GiftClaimed: Equatable { case taken(Collectible), gone, unknown }

/// How a gift went, for the screen that sent it.
enum GiftSent: Equatable {
    case sent
    case failed(String)
}

/// The relay's two gift calls, so tests can stand in for the relay.
struct GiftRelay {
    var park: (_ copy: Collectible, _ claim: Data, _ persona: UUID?) async -> GiftParked
    var claim: (_ token: Data, _ persona: UUID?) async -> GiftClaimed
}

/// Giving a collectible: the giver parks the copy on the relay under the hash of a random token, and the token travels
/// in the chat. Whoever shows the token first gets the copy, so the relay never learns who gave to whom.
enum Gift {
    static let tokenBytes = 32
    /// Unopened gifts kept from one sender, so nobody can fill the vault with them.
    static let maxUnopenedPerSender = 20
    /// A gift nobody opened is taken back after this long, before the relay's own 30 days run out.
    static let takeBackAfter: TimeInterval = 25 * 86_400
    static let relayKeeps: TimeInterval = 30 * 86_400
    /// How long a settled gift's id is remembered, and how many at most.
    static let rememberFor: TimeInterval = 45 * 86_400
    static let maxRemembered = 2_000
    /// The relay sees a gift parked by the giver's collector key and later opened by the receiver's. If the chat
    /// message went straight after the parking, and the opening came straight after the message arrived, a relay that
    /// logged requests could line them up with the two mailboxes. So the message waits a random 1 to 15 minutes after
    /// the parking, and a friend's gift opens by itself a random 10 minutes to 6 hours after it arrives, as files'
    /// spare uses are spent (`AppModel.blobSpendDelay`). A tap opens it at once.
    static let sendDelay: ClosedRange<Double> = 60...900
    static let autoOpenDelay: ClosedRange<Double> = 600...21_600

    /// What the relay files a parked copy under: SHA-256 of the label and the token.
    static func claimID(of token: Data) -> Data {
        Data(SHA256.hash(data: Data("pulshade.collect.claim.v1".utf8) + token))
    }

    /// What the giver's proof is about: the copy, as for letting go, then the claim id.
    static func parkAbout(item: String, serial: UInt32, claim: Data) -> Data {
        Data(item.utf8) + Data([0]) + withUnsafeBytes(of: serial.bigEndian) { Data($0) } + claim
    }

    /// The giver's words as kept and shown: trimmed, on one line, `GiftCard.maxNote` characters at most.
    static func note(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(GiftCard.maxNote))
    }

    /// What stands for a gift where only words fit (the chat list, a notification).
    static func words(_ name: String, _ serial: UInt32) -> String { "Gift: \(name) #\(serial)" }
}

extension AppModel {
    // MARK: Who and what

    /// Whether a copy can be given: the list says its item may be, and the current identity holds it.
    func canGift(_ copy: Collectible) -> Bool {
        collectibleList?.item(copy.item)?.giftable == true && collection(for: activePersona).contains { $0.id == copy.id }
    }

    /// A friend whose app opens gifts. Anyone else would drop one unread, and the copy would wait for nobody.
    func takesGifts(_ contact: Contact) -> Bool {
        !contact.hidden && !contact.awaitingAcceptance && !contact.isSelf && !data.blocked.contains(contact.fingerprint)
            && !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsGifts == true }
    }

    /// The friends of the current identity a collectible can be given to.
    var giftableContacts: [Contact] {
        data.contacts.filter { $0.persona == activePersona && takesGifts($0) }
    }

    func gift(_ id: UUID) -> GiftRecord? { data.gifts?.first { $0.id == id } }

    /// The copies `persona` has parked as gifts that are still waiting: no longer its own to show.
    func givenAway(by persona: UUID?) -> Set<String> {
        Set((data.gifts ?? []).filter { $0.mine && $0.isOpen && $0.parked == true && $0.persona == persona }
            .map { "\($0.item)#\($0.serial)" })
    }

    // MARK: The relay

    private func park(_ copy: Collectible, claim: Data, persona: UUID?) async -> GiftParked {
        if let stub = giftRelayForTests { return await stub.park(copy, claim, persona) }
        guard let me = me(persona), let client = client(nil, lane: Self.collectorLane(persona)),
              let (k, sig, ts) = collectorProof("pulshade.collect.gift.v1",
                                                about: Gift.parkAbout(item: copy.item, serial: copy.serial, claim: claim), by: me)
        else { return .refused(0) }
        return await client.giftCollectible(key: k, sig: sig, ts: ts, item: copy.item, serial: copy.serial, claim: claim.hex)
    }

    private func claim(_ token: Data, persona: UUID?) async -> GiftClaimed {
        if let stub = giftRelayForTests { return await stub.claim(token, persona) }
        guard let me = me(persona), let client = client(nil, lane: Self.collectorLane(persona)),
              let (k, sig, ts) = collectorProof("pulshade.collect.claim.v1", about: token, by: me) else { return .unknown }
        return await client.claimCollectible(key: k, sig: sig, ts: ts, token: token)
    }

    // MARK: Giving

    /// Gives one of your copies to a friend. The copy leaves this device, and the gift goes into the chat, only once
    /// the relay has said it holds it. The token is written down before asking, so a gift the relay took while the
    /// answer was lost is found again and taken back (`settleGifts`).
    func give(_ copy: Collectible, to fingerprint: String, note: String = "") async -> GiftSent {
        let unable = GiftSent.failed("This one can't be given right now.")
        guard phase == .unlocked, let list = collectibleList, let item = list.item(copy.item), item.giftable,
              let persona = identities.first(where: { me($0)?.collectorKey.publicKey.rawRepresentation == copy.owner }),
              collection(for: persona).contains(where: { $0.id == copy.id }),
              !givenAway(by: persona).contains(copy.id),
              let friend = contact(fingerprint, in: persona), takesGifts(friend) else { return unable }
        let id = UUID(), token = Data.random(Gift.tokenBytes)
        guard token.count == Gift.tokenBytes else { return unable }
        data.gifts = (data.gifts ?? []) + [GiftRecord(id: id, peer: fingerprint, persona: persona, mine: true, item: copy.item,
                                                      serial: copy.serial, token: token, at: Date())]
        save()
        giftsOpening.insert(id)
        defer { giftsOpening.remove(id) }
        let answer = await park(copy, claim: Gift.claimID(of: token), persona: persona)
        guard phase == .unlocked, let r = data.gifts?.firstIndex(where: { $0.id == id && $0.token == token }) else {
            return .failed("Couldn't send the gift.")
        }
        switch answer {
        case let .refused(status):
            data.gifts?.remove(at: r)
            if data.gifts?.isEmpty == true { data.gifts = nil }
            save()
            switch status {
            case 429: return .failed("That's enough gifts for now. Try again later.")
            case 507: return .failed("Pulshade is busy. Try again later.")
            default: return unable
            }
        case .unknown:
            // Kept: whether the relay took it is found out later with the token.
            return .failed("Couldn't reach Pulshade. Try again in a moment.")
        case .parked:
            break
        }
        data.gifts?[r].parked = true
        data.gifts?[r].sendAt = Date().addingTimeInterval(trafficShaping ? .random(in: Gift.sendDelay) : 0)
        dropHeld(copy, of: persona)
        // Their app may have changed, or they may be gone, while the relay answered: then the gift is simply taken back.
        guard let friend = contact(fingerprint, in: persona), takesGifts(friend),
              let c = directChatIndex(with: fingerprint, persona: persona, create: true) else {
            data.gifts?[r].at = .distantPast
            save()
            return .failed("Couldn't send the gift. It will come back to your collection.")
        }
        let words = Gift.note(note)
        let now = Date()
        // A disappearing chat's clock starts when the message really goes (`sendParkedGift`), so it can't run out first.
        var message = Message(id: id, sender: "me", text: Gift.words(item.name, copy.serial), date: now)
        message.gift = GiftCard(item: copy.item, serial: copy.serial, note: words)
        message.noForward = true
        data.conversations[c].messages.append(message)
        // Shown as waiting to send; it goes from `settleGifts` once `sendAt` comes, so it survives the app closing.
        save()
        if !trafficShaping { sendParkedGift(id) }
        return .sent
    }

    /// Sends the chat message of a parked gift of yours whose time has come. If they can no longer take gifts, or the
    /// card is gone, the gift is taken back instead.
    private func sendParkedGift(_ id: UUID) {
        guard let r = data.gifts?.firstIndex(where: { $0.id == id }), let record = data.gifts?[r], record.mine,
              record.parked == true, record.sendAt != nil, let token = record.token else { return }
        data.gifts?[r].sendAt = nil
        guard let friend = contact(record.peer, in: record.persona), takesGifts(friend), let card = card(of: record),
              let c = directChatIndex(with: record.peer, persona: record.persona, create: false),
              let m = data.conversations[c].messages.firstIndex(where: { $0.id == id }) else {
            data.gifts?[r].at = .distantPast
            save()
            return
        }
        data.conversations[c].messages[m].expiresAt = data.conversations[c].disappearAfter.map { Date().addingTimeInterval($0) }
        sendDirect(.gift(id: id, item: record.item, serial: record.serial, token: token, note: card.note), to: friend, message: id)
        save()
    }

    /// Takes a gift of yours back while nobody has opened it, by showing its token yourself.
    @discardableResult
    func takeBackGift(_ id: UUID) async -> Bool {
        guard phase == .unlocked, let record = gift(id), record.mine, let token = record.token,
              giftsOpening.insert(id).inserted else { return false }
        defer { giftsOpening.remove(id) }
        // Its message hasn't gone yet: now it never will, and the take-back is tried again soon if this one fails.
        if record.sendAt != nil, let r = data.gifts?.firstIndex(where: { $0.id == id }) {
            data.gifts?[r].sendAt = nil
            data.gifts?[r].at = .distantPast
            save()
        }
        let answer = await claim(token, persona: record.persona)
        guard phase == .unlocked, gift(id)?.token == token else { return false }
        switch answer {
        case .unknown:
            return false
        case .gone:
            // Opened by them (their word may still be on its way), run out, or never parked at all.
            if record.parked == true { settle(id, as: .gone) } else { forgetGift(id) }
        case let .taken(copy):
            keep(copy, for: record.persona)
            if record.parked == true { settle(id, as: .takenBack) } else { forgetGift(id) }
        }
        save()
        return answer != .gone
    }

    /// The receiver's app said it opened your gift.
    func giftWasOpened(_ id: UUID, by sender: Contact) {
        guard let record = gift(id), record.mine, record.peer == sender.fingerprint, record.persona == sender.persona,
              record.parked == true, card(of: record)?.state != .takenBack else { return }
        settle(id, as: .opened)
    }

    // MARK: Receiving

    /// A gift arrived in a chat. Dropped unless its token is the right size, its item is in the signed list, its id is
    /// new and its sender isn't blocked or over the limit of unopened gifts. A friend's is opened by itself some time
    /// later (`Gift.autoOpenDelay`); anyone else's waits for a tap.
    func receiveGift(id: UUID, item: String, serial: UInt32, token: Data, note: String?, from sender: Contact, sentAt: Date) {
        let fp = sender.fingerprint
        guard !sender.isSelf, !data.blocked.contains(fp), token.count == Gift.tokenBytes, CollectibleList.validID(item),
              let listed = collectibleList?.item(item), (1...listed.run).contains(serial), gift(id) == nil,
              (data.gifts ?? []).filter({ !$0.mine && $0.isOpen && $0.peer == fp && $0.persona == sender.persona }).count
                < Gift.maxUnopenedPerSender else { return }
        // Never onto a message already here: the id has to be new in this chat too.
        let before = directChatIndex(with: fp, persona: sender.persona, create: false)
        if let before, data.conversations[before].messages.contains(where: { $0.id == id }) { return }
        let wire = WireMessage(id: id, conversation: nil, kind: .direct, text: Gift.words(listed.name, serial), date: sentAt,
                               expiresIn: before.flatMap { data.conversations[$0].disappearAfter })
        deliver(wire, from: sender)
        // Someone not in your contacts only writes into a chat that's already there: otherwise nothing was kept.
        guard let c = directChatIndex(with: fp, persona: sender.persona, create: false),
              let m = data.conversations[c].messages.firstIndex(where: { $0.id == id && $0.sender == fp }) else { return }
        data.conversations[c].messages[m].gift = GiftCard(item: item, serial: serial, note: Gift.note(note))
        data.conversations[c].messages[m].noForward = true
        // A few a day open by themselves; past that a friend's wait for a tap too, so nobody can make this phone work and
        // ask the relay over and over.
        let lately = (data.gifts ?? []).filter { !$0.mine && $0.peer == fp && $0.persona == sender.persona && Date().timeIntervalSince($0.at) < 86_400 }.count
        let friend = !sender.hidden && !sender.awaitingAcceptance && data.conversations[c].isRequest != true && lately < 5
        let wait: TimeInterval = trafficShaping ? .random(in: Gift.autoOpenDelay) : 0
        data.gifts = (data.gifts ?? []) + [GiftRecord(id: id, peer: fp, persona: sender.persona, mine: false, item: item,
                                                      serial: serial, token: token, at: Date(), auto: friend ? true : nil,
                                                      claimAt: friend ? Date().addingTimeInterval(wait) : nil)]
    }

    /// Opens a gift you were sent: shows its token to the relay on this identity's collector connection, and keeps the
    /// copy that comes back. Never for a blocked sender.
    @discardableResult
    func openGift(_ id: UUID) async -> Bool {
        guard phase == .unlocked, let record = gift(id), !record.mine, let token = record.token,
              !data.blocked.contains(record.peer), giftsOpening.insert(id).inserted else { return false }
        defer { giftsOpening.remove(id) }
        let answer = await claim(token, persona: record.persona)
        guard phase == .unlocked, gift(id)?.token == token else { return false }
        switch answer {
        case .unknown:
            // Tried again in a while, if it opens by itself.
            if let r = data.gifts?.firstIndex(where: { $0.id == id }), data.gifts?[r].auto == true {
                // Hours, not minutes: a sender's junk tokens can't keep this phone asking, or use up what the relay allows.
                data.gifts?[r].claimAt = Date().addingTimeInterval(trafficShaping ? .random(in: 3600...10_800) : 0)
            }
            return false
        case .gone:
            settle(id, as: .gone)
            save()
            return false
        case let .taken(copy):
            // Shown as yours only if the relay signed it for this identity and dated it now.
            guard keep(copy, for: record.persona, dated: true) else {
                settle(id, as: .gone)
                save()
                return false
            }
            newCollectibles += 1
            settle(id, as: .opened, showing: copy)
            // Not straight after the opening, which the relay saw: that would pair this identity's collector key with
            // the sender's mailbox.
            if let r = data.gifts?.firstIndex(where: { $0.id == id }) {
                data.gifts?[r].notifyAt = Date().addingTimeInterval(trafficShaping ? .random(in: Gift.autoOpenDelay) : 0)
                if !trafficShaping { tellOpened(id) }
            }
            save()
            return true
        }
    }

    // MARK: Looking after open gifts

    /// Called every tick: now and then, sees to gifts that are due. After the app was closed or asleep, the first look
    /// waits a random one to ten minutes, so whatever fell due meanwhile doesn't go out right after the mail fetched on
    /// opening.
    func giftsTick() {
        guard phase == .unlocked else { return }
        let now = Date()
        if trafficShaping, lastGiftTick.map({ now.timeIntervalSince($0) > 120 }) ?? true {
            nextGiftCheck = now.addingTimeInterval(.random(in: 60...600))
        }
        lastGiftTick = now
        guard data.gifts?.isEmpty == false, !settlingGifts, now >= nextGiftCheck else { return }
        nextGiftCheck = now.addingTimeInterval(trafficShaping ? .random(in: 20...60) : 2)
        Task { await settleGifts() }
    }

    /// Tells the sender's app that a gift they sent was opened, once its time has come.
    private func tellOpened(_ id: UUID) {
        guard let r = data.gifts?.firstIndex(where: { $0.id == id }), let record = data.gifts?[r], !record.mine,
              record.notifyAt != nil else { return }
        data.gifts?[r].notifyAt = nil
        if !data.blocked.contains(record.peer), let sender = contact(record.peer, in: record.persona) {
            sendDirect(.giftOpened(id: id), to: sender)
        }
    }

    /// Opens friends' gifts whose time has come, takes back your own that nobody opened in `Gift.takeBackAfter` (or
    /// whose parking was never confirmed), and forgets what's long settled. One relay call at a time.
    func settleGifts() async {
        guard phase == .unlocked, !settlingGifts else { return }
        settlingGifts = true
        defer { settlingGifts = false }
        let now = Date()
        var changed = false
        for record in data.gifts ?? [] where record.isOpen && !giftsOpening.contains(record.id) {
            guard phase == .unlocked else { return }
            if record.mine, record.parked == true, let due = record.sendAt {
                if now >= due { sendParkedGift(record.id) }
            } else if record.mine {
                // Not confirmed: asked about once the call that made it has surely ended.
                let unsure = record.parked != true && now.timeIntervalSince(record.at) > 120
                if unsure || now.timeIntervalSince(record.at) > Gift.takeBackAfter { await takeBackGift(record.id) }
            } else if now.timeIntervalSince(record.at) > Gift.relayKeeps + 86_400 {
                settle(record.id, as: .gone)
                changed = true
            } else if record.auto == true, let due = record.claimAt, now >= due, !data.blocked.contains(record.peer) {
                await openGift(record.id)
            }
        }
        for record in data.gifts ?? [] where !record.mine {
            if let due = record.notifyAt, now >= due {
                tellOpened(record.id)
                changed = true
            }
        }
        guard phase == .unlocked, var gifts = data.gifts else { return }
        let count = gifts.count
        gifts.removeAll { !$0.isOpen && now.timeIntervalSince($0.at) > Gift.rememberFor }
        let settled = gifts.filter { !$0.isOpen }.count
        if settled > Gift.maxRemembered {
            var extra = settled - Gift.maxRemembered
            gifts.removeAll { record in
                guard extra > 0, !record.isOpen, record.notifyAt == nil else { return false }
                extra -= 1
                return true
            }
        }
        if gifts.count != count {
            data.gifts = gifts.isEmpty ? nil : gifts
            changed = true
        }
        if changed { save() }
    }

    /// A gift message of yours was deleted for everyone before anyone opened it: the copy comes back.
    func giftMessageRemoved(_ id: UUID) {
        guard let record = gift(id), record.mine, record.isOpen else { return }
        Task { await takeBackGift(id) }
    }

    // MARK: Keeping state

    /// The direct chat with someone, as an index into the chats; made if asked and there is none.
    private func directChatIndex(with fingerprint: String, persona: UUID?, create: Bool) -> Int? {
        let find = { self.data.conversations.firstIndex { $0.kind == .direct && $0.members == [fingerprint] && $0.persona == persona } }
        if let found = find() { return found }
        guard create, let friend = contact(fingerprint, in: persona) else { return nil }
        _ = startConversation(kind: .direct, title: friend.displayName, members: [fingerprint], persona: .some(persona))
        return find()
    }

    private func card(of record: GiftRecord) -> GiftCard? {
        guard let c = directChatIndex(with: record.peer, persona: record.persona, create: false) else { return nil }
        return data.conversations[c].messages.first { $0.id == record.id }?.gift
    }

    /// A gift is over: its token is erased, its id stays for a while, and its card (if the message is still there) says
    /// how it ended, with the copy the relay really handed over if there was one.
    private func settle(_ id: UUID, as state: GiftCard.State, showing copy: Collectible? = nil) {
        guard let r = data.gifts?.firstIndex(where: { $0.id == id }), let record = data.gifts?[r] else { return }
        data.gifts?[r].token = nil
        data.gifts?[r].claimAt = nil
        data.gifts?[r].sendAt = nil
        guard let c = directChatIndex(with: record.peer, persona: record.persona, create: false),
              let m = data.conversations[c].messages.firstIndex(where: { $0.id == id }),
              var card = data.conversations[c].messages[m].gift else { return }
        card.state = state
        if let copy { (card.item, card.serial) = (copy.item, copy.serial) }
        data.conversations[c].messages[m].gift = card
        if let copy, let name = collectibleList?.item(copy.item)?.name {
            data.conversations[c].messages[m].text = Gift.words(name, copy.serial)
        }
    }

    private func forgetGift(_ id: UUID) {
        data.gifts?.removeAll { $0.id == id }
        if data.gifts?.isEmpty == true { data.gifts = nil }
    }

    /// Adds a copy the relay just handed to `persona`, if it really is that identity's: signed for its collector key by
    /// the list's issuer and, with `dated`, dated as current.
    @discardableResult
    private func keep(_ copy: Collectible, for persona: UUID?, dated: Bool = false) -> Bool {
        guard let me = me(persona), let list = collectibleList, list.item(copy.item) != nil else { return false }
        let key = me.collectorKey.publicKey.rawRepresentation
        guard copy.isGenuine(for: key, issuer: list.issuerKey),
              !dated || (copy.isDated && copy.isFresh(issuer: list.issuerKey, now: RelayClock.now)) else { return false }
        var held = (data.collectibles ?? []).filter { !($0.id == copy.id && $0.owner == key) }
        guard held.filter({ $0.owner == key }).count < Self.maxHeld else { return false }
        held.append(copy)
        data.collectibles = held
        return true
    }
}
