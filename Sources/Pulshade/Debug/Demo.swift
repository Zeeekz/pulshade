#if DEBUG
import Foundation
import CryptoKit
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// `PULSHADE_DEMO=1` opens a throwaway, unlocked identity full of sample chats so
/// the UI can be reviewed without a passcode. Debug builds only; never touches the real vault.
extension AppModel {
    static var demoRequested: Bool { ProcessInfo.processInfo.environment["PULSHADE_DEMO"] == "1" }

    static func demo() -> AppModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pulshade-demo-\(UUID().uuidString)")
        let model = AppModel(vault: Vault(directory: dir), watchSystem: false)
        model.loadDemo()
        return model
    }

    private func loadDemo() {
        var d = AppData()
        d.profile = Profile(name: "Nova")
        d.relay = "http://127.0.0.1:1" // nothing listens here: demo stays offline
        // Screenshots of the demo are the point, so it doesn't hide itself.
        d.security.blockCapture = false
        d.security.blurWhenInactive = false
        d.security.autoLockMinutes = 0
        // PULSHADE_DEMO_USEDTOR=1 shows what someone who had Tor on is asked after the update.
        d.security.usedTor = ProcessInfo.processInfo.environment["PULSHADE_DEMO_USEDTOR"] != nil
        // PULSHADE_DEMO_THEME=light|dark|pulse picks the theme.
        d.theme = ProcessInfo.processInfo.environment["PULSHADE_DEMO_THEME"] ?? d.theme
        let names = ["Kai", "Rune", "Sable", "Juno", "Wren", "Ash"]
        let identities = names.map { _ in Identity.generate() }
        let people = zip(names, identities).map { name, id -> Contact in
            Contact(fingerprint: id.fingerprint, name: name, signingKey: id.card.signing,
                    agreementKey: id.card.agreement, sendID: Mailbox.make().sendID, receiveKey: Mailbox.make().receiveKey)
        }
        d.contacts = people
        d.contacts[0].bio = "Night drives, film cameras. Portfolio at https://example.com"
        d.contacts[0].handle = "kai_nights"
        d.contacts[0].color = 2
        let now = Date()
        func msg(_ who: Int?, _ text: String, _ minutesAgo: Double, _ status: MessageStatus = .delivered) -> Message {
            let date = now.addingTimeInterval(-minutesAgo * 60)
            var m = Message(sender: who.map { people[$0].fingerprint } ?? "me", text: text, date: date, status: status)
            // Your own messages carry the times Info shows: sent at once, delivered seconds later, read a few minutes on.
            if who == nil {
                if status.rank >= MessageStatus.sent.rank { m.sentAt = date.addingTimeInterval(2) }
                if status.rank >= MessageStatus.delivered.rank { m.deliveredAt = date.addingTimeInterval(9) }
                if status == .read { m.readAt = date.addingTimeInterval(min(minutesAgo * 60 - 30, 240)) }
            }
            return m
        }
        d.conversations = [
            Conversation(kind: .direct, title: "Kai", members: [people[0].fingerprint], messages: [
                msg(0, "you up?", 190), msg(nil, "always 🌙", 188, .read), msg(0, "found a spot with no cameras for the shoot", 120),
                msg(0, "sending the pin later", 119), msg(nil, "perfect. bring the film camera", 30, .read),
                msg(nil, "and the long lens", 29, .sent), msg(0, "deal ✦", 2),
            ], unread: 1, disappearAfter: Disappear.day.rawValue),
            Conversation(kind: .group, title: "Night Owls", members: [people[1].fingerprint, people[2].fingerprint, people[3].fingerprint], messages: [
                msg(1, "who's coming saturday", 300), msg(2, "me + juno", 290), msg(3, "yes!!", 289),
                msg(nil, "I'll bring speakers", 200), msg(1, "legend", 199), msg(2, "dark mode only party", 12),
            ], pinned: true, unread: 3),
            Conversation(kind: .channel, title: "Drops", members: [people[4].fingerprint, people[5].fingerprint], messages: [
                msg(nil, "New tracks every Friday. Only here.", 2000), msg(nil, "Vol. 3 is live", 60),
            ]),
            Conversation(kind: .broadcast, title: "Crew", members: Array(people.prefix(4).map(\.fingerprint)), messages: [
                msg(nil, "Meet at 9. Bring nothing with your name on it.", 600, .sent),
            ]),
            Conversation(kind: .direct, title: "Wren", members: [people[4].fingerprint], messages: [
                msg(4, "thanks for the invite", 3000), msg(nil, "anytime", 2990),
            ]),
        ]
        // Reactions, a timer note, a voice note and a big emoji in Kai's chat.
        d.conversations[0].messages[1].reactions = [people[0].fingerprint: "🔥"]
        d.conversations[0].messages[4].reactions = [people[0].fingerprint: "❤️", "me": "❤️"]
        d.conversations[0].messages.insert(Message(sender: "system", text: "⏱ 1d", date: now.addingTimeInterval(-25 * 60),
                                                   status: .delivered), at: 5)
        let levels: [UInt8] = (0..<48).map { UInt8(40 + abs(sin(Double($0) / 3)) * 200) }
        d.conversations[0].messages.append(Message(sender: people[0].fingerprint, text: "",
                                                   voice: VoiceNote(audio: Data(), duration: 14, levels: levels),
                                                   date: now.addingTimeInterval(-60), status: .delivered,
                                                   expiresAt: now.addingTimeInterval(86_000)))
        d.conversations[0].messages.append(msg(nil, "🌙✨", 0.5))
        // A persona, a burner chat and a verified contact.
        d.personas.append(Persona(seed: Identity.generate().seed, profile: Profile(name: "Ghost", color: 3)))
        let burnerPersona = Persona(seed: Identity.generate().seed, profile: Profile(name: "Drift 4821", color: 5),
                                    burnsAt: now.addingTimeInterval(5 * 3600 + 1234))
        d.personas.append(burnerPersona)
        let stranger = Identity.generate()
        var strangerContact = Contact(fingerprint: stranger.fingerprint, name: "Haze 7710", signingKey: stranger.card.signing,
                                      agreementKey: stranger.card.agreement, sendID: Mailbox.make().sendID)
        strangerContact.persona = burnerPersona.id
        strangerContact.color = 6
        d.contacts.append(strangerContact)
        var burnerChat = Conversation(kind: .direct, title: "Haze 7710", members: [stranger.fingerprint], messages: [
            Message(sender: stranger.fingerprint, text: "still selling the synth?", date: now.addingTimeInterval(-900), status: .delivered),
            msg(nil, "yep, can meet tomorrow", 14),
        ])
        burnerChat.persona = burnerPersona.id
        d.conversations.insert(burnerChat, at: 1)
        d.contacts[0].verified = true
        d.contacts[0].color = 0
        d.contacts[2].color = 4
        d.profile.color = 2
        d.profile.handle = "nova"
        d.profile.bio = "night drives & film cameras"
        // Links, wallets and notes, so the profile screens have something in every part.
        d.profile.links = [ProfileLink.make(.website, from: "https://example.com"),
                           ProfileLink.make(.github, from: "https://github.com/example")].compactMap { $0 }
        d.profile.notes = [ProfileNote(id: "a1b2c3d4e5f60718", title: "Where to find me", text: "Rooftops after midnight.")]
        d.contacts[0].links = [ProfileLink.make(.website, from: "https://example.com"),
                               ProfileLink.make(.instagram, from: "https://instagram.com/example"),
                               ProfileLink.make(.x, from: "https://x.com/example"),
                               ProfileLink.make(.bitcoin, from: "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq")].compactMap { $0 }
        d.contacts[0].notes = [ProfileNote(id: "0f1e2d3c4b5a6978", title: "Film stocks I like", text: "Portra 400, Cinestill 800T."),
                               ProfileNote(id: "1122334455667788", title: "Gear list", text: "Two bodies, one lens.")]
        d.contacts[0].nickname = "Kai ✦"
        // Two people asking to chat.
        for (name, note, color) in [("Lumen", "saw your shots from the rooftop, insane", 1), ("Vex", "", 7)] {
            let them = Identity.generate()
            let (_, hello) = try! Handshake.start()
            d.requests.append(FriendRequest(fingerprint: them.fingerprint,
                                            card: PeerCard(name: name, avatar: nil, color: color, signingKey: them.card.signing,
                                                           agreementKey: them.card.agreement, sendID: Mailbox.make().sendID),
                                            handshake: hello, note: note, receivedAt: now.addingTimeInterval(-Double.random(in: 60...4000))))
        }
        d.stories = [
            Story(author: "me", style: .text("late drive", palette: 0), date: now.addingTimeInterval(-3600)),
            Story(author: people[0].fingerprint, style: .text("rooftop tonight?", palette: 1), date: now.addingTimeInterval(-1200)),
            Story(author: people[2].fingerprint, style: .text("new era", palette: 4), date: now.addingTimeInterval(-600)),
            Story(author: people[3].fingerprint, style: .text("✦✦✦", palette: 3), date: now.addingTimeInterval(-300)),
        ]
        let me = Identity.generate()
        let pictures = demoCollectibles(into: &d, me: me, kai: identities[0])
        loadPreview(identity: me, data: d)
        for (sha, plain) in pictures {
            if let ref = storeReceivedMedia(plain) { data.collectiblePictures = (data.collectiblePictures ?? [:]).merging([sha: ref]) { $1 } }
        }
    }

    /// Collectibles for screenshots, from `Documents/demo-art` (copied onto the device beforehand, deleted once read): `items.json` as
    /// Pulshade Admin publishes it, with `<id>.mov` and `<id>-still.png` beside it. A list signed by a throwaway admin key
    /// (which this run trusts instead of the real one), copies signed by a throwaway issuer, a showcase and name badge for
    /// you and for Kai. Nothing here reaches a relay. Returns the pictures to store once the vault is open.
    private func demoCollectibles(into d: inout AppData, me: Identity, kai: Identity) -> [(String, Data)] {
        struct Entry: Decodable { var id: String; var name: String; var blurb: String; var tier: CollectibleTier; var run: UInt32; var giftable: Bool; var season: String? }
        struct Manifest: Decodable { var items: [Entry] }
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        let dir = docs.appendingPathComponent("demo-art")
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appendingPathComponent("items.json"))) else { return [] }
        func file(_ data: Data) -> CollectibleList.File {
            CollectibleList.File(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), bytes: data.count)
        }
        var pictures: [(String, Data)] = []
        var items: [CollectibleList.Item] = []
        for e in manifest.items {
            guard let video = try? Data(contentsOf: dir.appendingPathComponent("\(e.id).mov")),
                  let still = try? Data(contentsOf: dir.appendingPathComponent("\(e.id)-still.png")) else { continue }
            let (v, s) = (file(video), file(still))
            pictures += [(v.sha256, video), (s.sha256, still)]
            items.append(CollectibleList.Item(id: e.id, name: e.name, blurb: e.blurb, tier: e.tier, run: e.run, giftable: e.giftable,
                                              season: e.season, video: v, still: s))
        }
        // Read once: the plain copies don't stay in the app's folder (copy them over again for another run).
        try? FileManager.default.removeItem(at: dir)
        guard !items.isEmpty else { return [] }
        let admin = Curve25519.Signing.PrivateKey(), issuer = Curve25519.Signing.PrivateKey()
        let list = CollectibleList(version: 1, issuer: issuer.publicKey.rawRepresentation.base64EncodedString(), items: items)
        guard let signed = try? CollectibleList.Signed.make(list, signedBy: admin) else { return [] }
        AppModel.adminKey = admin.publicKey.rawRepresentation
        d.collectibleList = signed
        func copies(_ picks: [(String, UInt32)], for who: Identity) -> [Collectible] {
            let owner = who.collectorKey.publicKey.rawRepresentation
            return picks.compactMap { item, serial in
                guard items.contains(where: { $0.id == item }),
                      let sig = try? issuer.signature(for: Collectible.signedPart(item: item, serial: serial, owner: owner)) else { return nil }
                return Collectible(item: item, serial: serial, owner: owner, sig: sig)
            }
        }
        let mine = copies([("eclipse", 2), ("goldenonion", 7), ("aurora", 41), ("glassprism", 19), ("padlock", 128), ("vinyl", 77),
                           ("ghost", 13), ("rocket", 312), ("cassette", 245), ("snowglobe", 101), ("rubberduck", 388), ("dice", 6)], for: me)
        d.collectibles = mine
        d.profile.showcase = Array(mine.prefix(6).map(\.id))
        d.profile.nameBadge = mine.first(where: { $0.item == "aurora" })?.id
        let his = copies([("foundingmember", 1), ("fireworks2027", 27), ("burnflame", 66), ("lavalamp", 150), ("coffeecup", 420),
                          ("cactus", 9)], for: kai)
        let badge = his.first(where: { $0.item == "burnflame" })
        d.contacts[0].showcase = try? Showcase.make(signing: kai.signingKey, collector: kai.collectorKey, copies: his, nameBadge: badge)
        return pictures
    }
}
#endif
