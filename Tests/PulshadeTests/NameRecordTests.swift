import Testing
import Foundation
@testable import Pulshade

/// The relay's name record as the app checks it: proofs, the chain of heads, and comparing heads with friends.
@MainActor
@Suite(.serialized) struct NameRecordTests {
    private func makeModel() async throws -> AppModel {
        let model = testModel("pulshade-name-record")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        return model
    }

    private func makeContact(_ name: String = "Them") -> Contact {
        let them = Identity.generate()
        var contact = Contact(fingerprint: them.fingerprint, name: name, signingKey: them.card.signing,
                              agreementKey: them.card.agreement, sendID: Mailbox.make().sendID, device: Data([1, 2, 3]))
        contact.persona = nil
        return contact
    }

    // The record the relay's own test builds (`the_apps_and_the_relay_agree_on_one_worked_record`): six names listed,
    // then alice let go, then alice listed again under bob's key (32 bytes of 2); nine heads, signed with a test key.
    static let key = "/RckOFqgx1tk+3jNYC+h2ZH96/drE8WO1wLqyDXp9hg="
    static let heads = #"[{"head":{"seq":1,"time":86400,"root":"YVUokTCJOHI1XqyYBC0irvosLnCL6haUAnYOO1X5otw=","prev":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","sig":"FLXGKa7EWuW2G3wMLsJRBiU7/SykdNKcMi4xy0b3fNYc/c1/cz3igGSTv93tmAIvAOilViEys/TfMzV5NiJUCA=="},"change":null},{"head":{"seq":2,"time":86400,"root":"gcvjl1S/ifA73yR7QDrbZiIxulHGXkWTdRNhm5b/ZHE=","prev":"Wha2NFo/6Rc2hhx2W29rFKxFtbsSYb5SvAiVM6sQZR4=","sig":"KIUmX/YOD4ydijAP8XPIz/FShaNQER57IlB90a2ANh5WSepAAWVd9xSg1a/g54ZToYFzf1v5uAX9I/ctlUQTAA=="},"change":{"place":"TNX8hXIwRkdU4jB1DR4z8GZf2kZ/BaRYil3ZnxrrH7A=","before":null,"after":{"owner":"0VUSTJsC1HjBjupkvn1ouX3sNpLCQaXtTA2g5aeJp1o=","version":1,"since":86400},"mask":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":[]}},{"head":{"seq":3,"time":86400,"root":"dF5BHMbaczpA2vbIZrESAXmEdCuWWsXDdAUeXJ9dyUI=","prev":"M1+uuEoQPj2isbjuPXuwPHpxXjS8jcgqxqTEpgGMquY=","sig":"5U+BynjXxcZlN6F2L0nvaTnxKY2pWGeiqUj3gBLJaentl8kgKKtjrPRiIC4EBZ9hg9ARpNjGyE3fPMgwSwNfDQ=="},"change":{"place":"lvSSXa3tjEZpgjHSxgxs0rCtNvUgqwh/lWzUPkoywQU=","before":null,"after":{"owner":"RRZ9L4b6yt2E2n1VE+QNYKkVZWk0hq7opBasf0EXmcE=","version":1,"since":86400},"mask":"gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["joSTCiCHfKaWYQI9RUj4BCmyzuwRpJdoWgn19a43T9M="]}},{"head":{"seq":4,"time":86400,"root":"aUqOAgN59fMLBf5P7uexEo+ALMZtvIU9RAxAfH46mPg=","prev":"HB+NFk3wCpOCT7Lx6Oi/tqtG/4b+WMPHfq9beJu2Pwc=","sig":"pOm4shlnM77lejIkgu1L2m8ZIPNqBC7+XwyMHASWSk/pFa3ujLW/NfZ1cuImINjprs19CwhC2VvK9BHjPEebBA=="},"change":{"place":"pjvDLuXIEFM0uRxnlGRtE+Zao+8Z/3ABbMXnQaNkYQM=","before":null,"after":{"owner":"hEQk9rKteBUzpP3NZd6/d2NgKIsgAgn7NHhlHRkiKgA=","version":1,"since":86400},"mask":"oAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["joSTCiCHfKaWYQI9RUj4BCmyzuwRpJdoWgn19a43T9M=","eQMo8tuv5C87iIro2yf93Mzb+/YOM4JWpQAnQ7rXXgY="]}},{"head":{"seq":5,"time":86400,"root":"4KDAL4MTaYixO+EOi7ZLDokzrIvrfPR76BEenoS2DQ8=","prev":"n5HiYm33hliCY3TaMpZH1Zwq4OKsq1OBDakrekoOh2k=","sig":"E/VurL4y7Sxjkn2ER7PYspC4dj3ybTNv+D4obQI7VZhCjXoD4GfiYvysXNXfeyfzzuXibZTCiMo+jhu4a/A8Ag=="},"change":{"place":"u9koBG/exDsNzbYH4HOPYJn2V5je16y7U235UhB6lSk=","before":null,"after":{"owner":"LokWuQHqf4fSKkhvulc8KnaR7kMedEedOWb2QSNTClg=","version":1,"since":86400},"mask":"sAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["joSTCiCHfKaWYQI9RUj4BCmyzuwRpJdoWgn19a43T9M=","eQMo8tuv5C87iIro2yf93Mzb+/YOM4JWpQAnQ7rXXgY=","8/9wtAChb0+tXRE7IM2sjISfhsVmNyz/Wb4OJ5fXOzI="]}},{"head":{"seq":6,"time":86400,"root":"0PmRyfmlWZ/cOtIz0NB9qyJBdK8J9W/UG/nQPTFDo/Y=","prev":"zCFBHxQkPDQq7zTgQgGFIPYXPRZPEXl7/IkrLmUJ3kg=","sig":"ezTVgR5L8ir/nylXcRyqcrGs7xLA5xHdfLqN25Z5Cw7iy6hDR0LrsqIiWgnr+Rif8xB2mrseHZu5YefiM5gkAA=="},"change":{"place":"vZQFTGo/pyUIo1XtDX5OUvyB2uVJvTE6hEhsxcFl9F8=","before":null,"after":{"owner":"UZJpOBQOmyedxQswVXpd/y/M37DUsgor1+PKYn9eaGM=","version":1,"since":86400},"mask":"tAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["joSTCiCHfKaWYQI9RUj4BCmyzuwRpJdoWgn19a43T9M=","eQMo8tuv5C87iIro2yf93Mzb+/YOM4JWpQAnQ7rXXgY=","8/9wtAChb0+tXRE7IM2sjISfhsVmNyz/Wb4OJ5fXOzI=","k4dHvdL/jfYdE/2fDN7bEv42Bk47aLw2LfT0Nh/qtJU="]}},{"head":{"seq":7,"time":86400,"root":"ulHjgZwk29D5I9lVLb05MKjl2jdIAW8gMjbTG91Xi8o=","prev":"CER2FmCwiHsi0VfVNFin4eToYR2iivFBHCxgzD9vFq4=","sig":"6TOjjES9B9mAXh87ki6nKBTITlUGWdDk57IFBU5jJDFNTeQqQx5X/brPlgtoy891l4EdJOPPtPqbWxyN0ujcAw=="},"change":{"place":"wdLBL3aPKH5ZHCkttNqjQx7+LwzAoBECYN/177IlY/I=","before":null,"after":{"owner":"M2EqVgz9K4ZNXYlG+HDhk6mqtcvWxpmwwmOixaYohKY=","version":1,"since":86400},"mask":"wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["joSTCiCHfKaWYQI9RUj4BCmyzuwRpJdoWgn19a43T9M=","VwTttlROiuCddB+OUzxOZCmwI+kCK6AgAwy+Le8Y3cY="]}},{"head":{"seq":8,"time":86400,"root":"IWx19xjprYQ0hn4Wai4jr5HZPLtPANTeSgiX21gX15s=","prev":"JcjN/jtMG11FwhQbSrhhkoIKdCSFx8JNcvapWAKIr8U=","sig":"aQCyjIXN5xIsZl5CgiVvznG6Uf4lzTYnZFluVrHwQAqA5oCs5Zi5mQ7EzF10038GLPG6iT9RTvLMykC1w8DJCg=="},"change":{"place":"TNX8hXIwRkdU4jB1DR4z8GZf2kZ/BaRYil3ZnxrrH7A=","before":{"owner":"0VUSTJsC1HjBjupkvn1ouX3sNpLCQaXtTA2g5aeJp1o=","version":1,"since":86400},"after":{"owner":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","version":2,"since":86400},"mask":"gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["ac7GdgbkLO9d7NMked/jX94D7+f59mGHRH/H3tXwyQ8="]}},{"head":{"seq":9,"time":86400,"root":"z9MezfV0cQrhwlEvjHOvSjtZHfSy0eJ+nyIDABOgZ+0=","prev":"Jtl2THHJd+rIcE9qnJyEWAAoHT/Q5qQ5pgtbILIMH64=","sig":"Zdqk72wgFUZhyJPAPDQlozS/nvNa+xYq4N5InM2hKU372x5T3w8wh0/52PZ8S5XHczG8H4s+95mtI/qJ5A8ADQ=="},"change":{"place":"TNX8hXIwRkdU4jB1DR4z8GZf2kZ/BaRYil3ZnxrrH7A=","before":{"owner":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","version":2,"since":86400},"after":{"owner":"Mlxt56A+B5wzCX6eTrqYu96gkGEKPDipHQaMw9nKVz4=","version":3,"since":86400},"mask":"gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["ac7GdgbkLO9d7NMked/jX94D7+f59mGHRH/H3tXwyQ8="]}}]"#
    static let alice = #"{"head":{"seq":9,"time":86400,"root":"z9MezfV0cQrhwlEvjHOvSjtZHfSy0eJ+nyIDABOgZ+0=","prev":"Jtl2THHJd+rIcE9qnJyEWAAoHT/Q5qQ5pgtbILIMH64=","sig":"Zdqk72wgFUZhyJPAPDQlozS/nvNa+xYq4N5InM2hKU372x5T3w8wh0/52PZ8S5XHczG8H4s+95mtI/qJ5A8ADQ=="},"leaf":{"owner":"Mlxt56A+B5wzCX6eTrqYu96gkGEKPDipHQaMw9nKVz4=","version":3,"since":86400},"mask":"gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["ac7GdgbkLO9d7NMked/jX94D7+f59mGHRH/H3tXwyQ8="]}"#
    static let zed = #"{"head":{"seq":9,"time":86400,"root":"z9MezfV0cQrhwlEvjHOvSjtZHfSy0eJ+nyIDABOgZ+0=","prev":"Jtl2THHJd+rIcE9qnJyEWAAoHT/Q5qQ5pgtbILIMH64=","sig":"Zdqk72wgFUZhyJPAPDQlozS/nvNa+xYq4N5InM2hKU372x5T3w8wh0/52PZ8S5XHczG8H4s+95mtI/qJ5A8ADQ=="},"leaf":null,"mask":"wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","siblings":["ac7GdgbkLO9d7NMked/jX94D7+f59mGHRH/H3tXwyQ8=","+vDhOZzeAgZb0qXCrhQnMlpWppyQD4/jv8SPxvp7Uuc="]}"#
    // The list of those nine heads as witnesses sign it: its top hash, the paths of heads 1, 6 and 9 in it, and a
    // test witness's key and signature over it under the name "names.example/record".
    static let top = "VhMyt4lPytqZ2o8DRC52IrEyYSBitWbnET9D/ozQlDI="
    static let paths: [UInt64: String] = [1: #"["EXPs0ovCD3sM+aI4K7jtLYQ6kUvRAcf0eOsgG4OgEyw=","pVfjvfhzMP9JcsnnOaTE46VMDOwNYPveDe89ODpMuEo=","e7okDSj6Gnj4bcd/9xeGW8oFMWN5LWh+a/6EkYCv19Y=","bL0f92XoCNPTnMmvysMVrw0d1/CWR32kc4j0+XGiP98="]"#, 6: #"["aqDr/B54JH07ABw2aPgH2rluihejarL2l3BkJONoI34=","vhi79ezuoS8BtmNsGoCHu2fB8XRwE9AZxz62f/OXTD4=","bMgxFdb78l8vo4L6/fWZxx69xJ5Gn49mz4NMRI6FpmQ=","bL0f92XoCNPTnMmvysMVrw0d1/CWR32kc4j0+XGiP98="]"#, 9: #"["JnH0LpaU5he+cI9rWS64oQt/Ij5pjJ/T8Dh/milg/cw="]"#]
    static let witnessKey = "witness.example/one+e5ef5ac8+BNVCB9oZSXfc9Grb/sK8LnW1LVqKQhhP7f3AACTw4+ja"
    static let cosignature = "— witness.example/one 5e9ayAAAAABlU/EA3dmY639fn84uLys5iAjMVUZMQ+gtoIx/zHSPpuPnPirAia67XKKoG0b0wmj+lUxh0OPglfCT+/jQVW2ugwh2Aw=="
    static let bobsKey = Data(repeating: 2, count: 32)
    static let day = Date(timeIntervalSince1970: 86_400)

    private var worked: [NameEntry] { try! JSONDecoder().decode([NameEntry].self, from: Data(Self.heads.utf8)) }
    private var aliceProof: NameProof { try! JSONDecoder().decode(NameProof.self, from: Data(Self.alice.utf8)) }
    private var zedProof: NameProof { try! JSONDecoder().decode(NameProof.self, from: Data(Self.zed.utf8)) }

    private func leaf(_ owner: Data, _ version: UInt64) -> NameLeaf {
        NameLeaf(owner: owner.base64EncodedString(), version: version, since: 86_400)
    }

    /// A chain of `count` heads made up here: a record with one name in it that changes owner each time, so every
    /// head is made by a change that checks out. Starts with the empty record's head, or goes on after `start`.
    private func chain(_ count: Int, after start: NameEntry? = nil, name: String = "nova") -> [NameEntry] {
        let place = NameRecord.place(name)
        let none = Data(count: 32).base64EncodedString()
        var entries: [NameEntry] = []
        var last = start
        for _ in 0..<count {
            guard let before = last else {
                let first = NameEntry(head: NameHead(seq: 1, time: 86_400, root: NameRecord.empty[0].base64EncodedString(), prev: none), change: nil)
                entries.append(first)
                last = first
                continue
            }
            let held = before.change?.after
            let after = leaf(Data((0..<32).map { _ in UInt8.random(in: 1...255) }), (held?.version ?? 0) + 1)
            let root = NameRecord.root(place: place, leaf: after, mask: none, siblings: [])!
            let entry = NameEntry(head: NameHead(seq: before.head.seq + 1, time: 86_400, root: root.base64EncodedString(),
                                                 prev: before.head.hash!.base64EncodedString()),
                                  change: NameChange(place: place.base64EncodedString(), before: held, after: after, mask: none, siblings: []))
            entries.append(entry)
            last = entry
        }
        return entries
    }

    /// Hands out heads from a list a page at a time, as the relay does.
    private func source(_ entries: [NameEntry]) -> AppModel.HeadsSource {
        { page in entries.filter { NameRecord.page(of: $0.head.seq) == page } }
    }

    private func seen(_ entry: NameEntry) -> SeenHead { entry.head.seen! }

    /// The app reads the relay's worked record the way the relay does: who has a name, how many owners it has had and
    /// since when, that a name nobody listed is nobody's, that the heads follow one another, each by its one change,
    /// and that the relay's key signed them.
    @Test func theAppReadsTheRelaysRecordAsTheRelayDoes() throws {
        #expect(aliceProof.check("alice") == .owned(owner: NameRecord.owner(Self.bobsKey, of: "alice"), version: 3, since: 86_400))
        #expect(aliceProof.check("ALICE") == aliceProof.check("alice"))
        #expect(zedProof.check("zed") == .unknown)
        #expect(aliceProof.check("zed") == nil && zedProof.check("alice") == nil, "one name's path says nothing of another")
        let entries = worked
        #expect(entries.count == 9 && entries[0].change == nil)
        #expect(entries[0].head.root == NameRecord.empty[0].base64EncodedString(), "the first head is the empty record's")
        #expect(entries[8].head.hash?.base64EncodedString() == "EiGqBXrfor1yyG4dO3mFlu6IH5sndHdROvHgHcqiSME=")
        #expect(NameRecord.joins(entries, from: seen(entries[0]), to: seen(entries[8])))
        #expect(NameRecord.joins(Array(entries[3...6]), from: seen(entries[3]), to: seen(entries[6])))
        var skipped = entries
        skipped.remove(at: 4)
        #expect(!NameRecord.joins(skipped, from: seen(entries[0]), to: seen(entries[8])), "a head left out breaks the run")
        // Alice's name went to nobody and then to bob's key: both changes are in the open.
        let hers = entries.compactMap(\.change).filter { $0.place == NameRecord.place("alice").base64EncodedString() }
        #expect(hers.map { $0.after?.version } == [1, 2, 3])
        #expect(hers.last?.after?.owner == NameRecord.owner(Self.bobsKey, of: "alice").base64EncodedString())

        NameRecord.recordKey = Data(base64Encoded: Self.key)
        defer { NameRecord.recordKey = nil }
        #expect(seen(entries[8]).signed && aliceProof.head.seen?.signed == true)
        var forged = seen(entries[8])
        forged.hash = Data(repeating: 5, count: 32)
        #expect(!forged.signed)
        var bare = seen(entries[8])
        bare.sig = nil
        #expect(!bare.signed)
    }

    /// A proof altered anywhere no longer leads to its head, and a change altered anywhere no longer accounts for it.
    @Test func aChangedProofOrChangeDoesNotHold() throws {
        var other = aliceProof
        other.leaf?.owner = NameRecord.owner(Data(repeating: 9, count: 32), of: "alice").base64EncodedString()
        #expect(other.check("alice") == nil)
        var count = aliceProof
        count.leaf?.version = 1
        #expect(count.check("alice") == nil)
        var dated = aliceProof
        dated.leaf?.since = 0
        #expect(dated.check("alice") == nil)
        var hidden = aliceProof
        hidden.leaf = nil
        #expect(hidden.check("alice") == nil)
        var path = aliceProof
        path.siblings.append(Data(count: 32).base64EncodedString())
        #expect(path.check("alice") == nil)
        var short = aliceProof
        short.siblings.removeLast()
        #expect(short.check("alice") == nil)
        var head = aliceProof
        head.head.root = Data(repeating: 7, count: 32).base64EncodedString()
        #expect(head.check("alice") == nil)

        // A head whose change is missing, or says something else happened, breaks the run.
        let entries = worked
        var silent = entries
        silent[5].change = nil
        #expect(!NameRecord.joins(silent, from: seen(entries[0]), to: seen(entries[8])))
        var lying = entries
        lying[5].change?.after?.owner = NameRecord.owner(Data(repeating: 9, count: 32), of: "alice").base64EncodedString()
        #expect(!NameRecord.joins(lying, from: seen(entries[0]), to: seen(entries[8])))
        var elsewhere = entries
        elsewhere[5].change?.place = NameRecord.place("mallory").base64EncodedString()
        #expect(!NameRecord.joins(elsewhere, from: seen(entries[0]), to: seen(entries[8])))
    }

    /// The first head is taken as it comes; each later one has to follow from it, across pages too. One that doesn't
    /// is kept as a warning and not taken, until the person dismisses it.
    @Test func eachNewHeadHasToFollowFromTheLast() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let real = chain(600)
        #expect(await model.adoptHead(real[1].head, heads: source(real)) == .follows)
        #expect(model.data.nameHead?.seq == 2)
        #expect(await model.adoptHead(real[5].head, heads: source(real)) == .follows)
        #expect(await model.adoptHead(real[599].head, heads: source(real)) == .follows, "three pages on")
        #expect(await model.adoptHead(real[599].head, heads: source(real)) == .follows)
        #expect(model.data.nameHead?.seq == 600)
        #expect(model.data.nameChain?.count == 599)
        #expect(await model.adoptHead(real[599].head, heads: source(real)) == .follows, "the same head again is fine")
        #expect(await model.adoptHead(real[590].head, heads: { _ in nil }) == .unknown, "an older head it has is no alarm, and no pass")
        #expect(await model.adoptHead(real[2].head, heads: source(real)) == .unknown, "nor one from before anything it keeps")
        #expect(model.data.nameTrouble == nil)

        // The relay's record now forks from head 598: its head 604 doesn't follow from this device's head 600.
        let fork = Array(real[0..<598]) + chain(6, after: real[597])
        #expect(await model.adoptHead(fork[603].head, heads: source(fork)) == .broken)
        #expect(model.data.nameTrouble?.kind == .rewritten)
        #expect(model.data.nameHead?.hash == real[599].head.hash, "the head it trusted stays")
        let began = model.data.nameTrouble?.date
        #expect(await model.adoptHead(fork[598].head, heads: source(fork)) == .broken, "an older head that isn't the one it has")
        #expect(model.data.nameTrouble?.date == began, "the warning keeps the time it began")

        model.dismissNameTrouble()
        #expect(model.data.nameTrouble == nil && model.data.nameHead == nil)
        #expect(await model.adoptHead(fork[603].head, heads: source(fork)) == .follows, "after dismissing, the record as it is now is the start")
    }

    /// A head whose way from the last can't be fetched is never taken as checked, and neither is one so far ahead
    /// that no time away explains it.
    @Test func aHeadThatCannotBeFollowedIsNeverAPass() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let real = chain(3)
        await model.adoptHead(real[0].head, heads: source(real))
        #expect(await model.adoptHead(real[2].head, heads: { _ in nil }) == .unknown)
        #expect(model.data.nameHead?.seq == 1)
        #expect(model.data.nameTrouble == nil)
        // The relay hands over only part of the way.
        #expect(await model.adoptHead(real[2].head, heads: source([real[0], real[2]])) == .broken)
        model.data.nameTrouble = nil
        // The relay cuts a page short of its end, on the way to a head on a later page: nothing shown either way.
        let long = chain(300)
        model.data.nameChain = nil
        await model.adoptHead(long[0].head, heads: source(long))
        #expect(await model.adoptHead(long[299].head, heads: source(Array(long[0..<200]) + long[256...])) == .unknown)
        #expect(model.data.nameHead?.seq == 1 && model.data.nameTrouble == nil)
        // A gap no time away explains is not followed, and not taken as a new start either.
        var far = real[2].head
        far.seq = (NameRecord.farPages + 2) * NameRecord.page
        #expect(await model.adoptHead(far, heads: { _ in [] }) == .broken)
        #expect(model.data.nameTrouble?.kind == .unproved && model.data.nameHead?.seq == 1)
    }

    /// A device that was away for a long time follows the chain all the way from where it was, a page at a time, and
    /// keeps what it has checked so far when it is cut off part-way. Nothing on the way is skipped: a name of this
    /// account's that was taken and put back long ago is still found.
    @Test func aLongWayBehindIsFollowedAllTheWay() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let me = try #require(model.me(nil))
        model.data.profile.handle = "nova"
        // 256 heads to a page: this device is at the last head of the first page, the newest is on the seventh.
        var real = chain(300)
        // Head 301 gives @nova to this account, 302 takes it for someone else, 303 gives it back.
        let place = NameRecord.place("nova")
        let none = Data(count: 32).base64EncodedString()
        let mine = NameRecord.owner(me.card.signing, of: "nova")
        for owner in [mine, Data(repeating: 9, count: 32), mine] {
            let before = try #require(real.last)
            let after = leaf(owner, (before.change?.after?.version ?? 0) + 1)
            let root = try #require(NameRecord.root(place: place, leaf: after, mask: none, siblings: []))
            real.append(NameEntry(head: NameHead(seq: before.head.seq + 1, time: 86_400, root: root.base64EncodedString(),
                                                 prev: try #require(before.head.hash).base64EncodedString()),
                                  change: NameChange(place: place.base64EncodedString(), before: before.change?.after, after: after, mask: none, siblings: [])))
        }
        real += chain(1_400, after: real.last)
        await model.adoptHead(real[255].head, heads: source(real))
        #expect(model.data.nameHead?.seq == 256)
        // While a lookup waits, a long way is not gone: it is left to the background.
        #expect(await model.adoptHead(real[1_702].head, heads: source(real)) == .later)
        // Cut off after the third page: what was checked is kept.
        let cut: AppModel.HeadsSource = { [real] page in page > 2 ? nil : real.filter { NameRecord.page(of: $0.head.seq) == page } }
        #expect(await model.adoptHead(real[1_702].head, heads: cut, patient: true) == .unknown)
        #expect(model.data.nameHead?.seq == 768)
        #expect(model.data.nameSlips == ["nova"], "taken and put back, long before this device looked again")
        #expect(await model.adoptHead(real[1_702].head, heads: source(real), patient: true) == .follows)
        #expect(model.data.nameHead?.seq == 1_703 && model.data.nameChain?.count == NameRecord.kept)
        #expect(model.data.nameTrouble == nil)
    }

    /// Only the changes the record allows are taken, whatever the tree says: an owner swapped with the count left
    /// where it was, a count that jumps, a leaf with an owner taken out, a date that isn't the head's day.
    @Test func aChangeTheRecordDoesNotAllowBreaksTheRun() throws {
        let place = NameRecord.place("nova")
        let none = Data(count: 32).base64EncodedString()
        func allowed(_ before: NameLeaf?, _ after: NameLeaf?, time: UInt64 = 86_400) -> Bool {
            let from = NameRecord.root(place: place, leaf: before, mask: none, siblings: [])!.base64EncodedString()
            let to = NameRecord.root(place: place, leaf: after, mask: none, siblings: [])!.base64EncodedString()
            return NameChange(place: place.base64EncodedString(), before: before, after: after, mask: none, siblings: []).leads(from: from, to: to, time: time)
        }
        let (a, b, nobody) = (Data(repeating: 1, count: 32), Data(repeating: 2, count: 32), Data(count: 32))
        #expect(allowed(nil, leaf(a, 1)) && allowed(leaf(a, 4), leaf(b, 5)) && allowed(leaf(a, 2), leaf(nobody, 3)) && allowed(leaf(nobody, 3), nil))
        #expect(!allowed(leaf(a, 4), leaf(b, 4)) && !allowed(leaf(a, 4), leaf(b, 6)) && !allowed(leaf(a, 4), leaf(a, 5)))
        #expect(!allowed(leaf(a, 4), nil) && !allowed(nil, leaf(a, 2)) && !allowed(nil, leaf(nobody, 1)) && !allowed(nil, nil))
        #expect(!allowed(leaf(a, 4), leaf(b, 5), time: 2 * 86_400) && !allowed(leaf(a, .max), leaf(b, 0)))
        // Heads dated backwards break the run too.
        var back = chain(4)
        back[2].head.time = 0
        #expect(!NameRecord.joins(back, from: seen(back[0]), to: seen(back[3])))
    }

    /// Outside witnesses sign the list of heads. This device goes by enough of the ones built into it, checks that its
    /// own head is the one in the list they signed, and tells the person when it isn't or when they stay silent.
    @Test func witnessesHaveToHaveSignedTheRecordThisDeviceSees() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        defer { NameRecord.witnesses = nil }
        let other = "witness.example/two+00000000+" + (Data([4]) + Data(repeating: 3, count: 32)).base64EncodedString()
        #expect(NameRecord.witness(other) == nil, "the id has to be the key's")
        #expect(NameRecord.Witnesses("names.example/record 2 \(Self.witnessKey)") == nil, "more asked for than there are")
        #expect(NameRecord.Witnesses("names.example/record 1 \(Self.witnessKey) \(Self.witnessKey)") == nil)
        let witnesses = try #require(NameRecord.Witnesses("names.example/record 1 \(Self.witnessKey)"))
        NameRecord.witnesses = witnesses
        func path(_ seq: UInt64) -> [String] { try! JSONDecoder().decode([String].self, from: Data(Self.paths[seq]!.utf8)) }
        // The relay's worked list reads the same here: each head's path leads to the top the witness signed.
        for seq: UInt64 in [1, 6, 9] {
            #expect(NameRecord.listedTop(head: seen(worked[Int(seq) - 1]).hash, seq: seq, size: 9, path: path(seq))?.base64EncodedString() == Self.top)
        }
        #expect(NameRecord.listedTop(head: seen(worked[5]).hash, seq: 5, size: 9, path: path(6))?.base64EncodedString() != Self.top)
        // The test witness signed at this time.
        let then = Date(timeIntervalSince1970: 1_700_000_000 + 3600)
        let signed = NameWitnessed(size: 9, root: Self.top, cosignatures: [Self.cosignature], path: path(9))
        #expect(signed.signed(by: witnesses, now: then) && signed.holds(seen(worked[8])))
        #expect(!signed.signed(by: witnesses, now: then.addingTimeInterval(4 * 86_400)), "an old signature is an old record")
        #expect(!signed.signed(by: witnesses, now: then.addingTimeInterval(-3 * 86_400)), "and one from days ahead is no better")
        #expect(!NameWitnessed(size: 9, root: Self.top, cosignatures: [Self.cosignature + " "], path: path(9)).signed(by: witnesses, now: then))
        var more = signed
        more.size = 10
        #expect(!more.signed(by: witnesses, now: then), "a signature is for one length and one top hash")
        #expect(!NameWitnessed(size: 9, root: Self.top, cosignatures: [], path: path(9)).signed(by: witnesses, now: then))
        let elsewhere = try #require(NameRecord.Witnesses("names.example/other 1 \(Self.witnessKey)"))
        #expect(!signed.signed(by: elsewhere, now: then), "nor for another record")

        // This device has the worked record's nine heads: the witness signed that list.
        await model.adoptHead(worked[0].head, heads: source(worked))
        await model.adoptHead(worked[8].head, heads: source(worked))
        model.noteWitnessed(signed, now: then)
        #expect(model.data.nameWitnessed?.seq == 9 && model.data.nameTrouble == nil)
        // Nothing from the relay, or nothing signed: never an alarm, and after days of it the report page says so.
        model.noteWitnessed(nil, now: then)
        model.noteWitnessed(NameWitnessed(size: 9, root: Self.top, cosignatures: ["\u{2014} witness.example/one AAAA"], path: path(9)), now: then)
        #expect(model.data.nameTrouble == nil)
        // The same signature days later is as good as none.
        #expect(model.nameWitnessStanding(now: then.addingTimeInterval(86_400))?.overdue == false)
        model.noteWitnessed(signed, now: then.addingTimeInterval(5 * 86_400))
        #expect(model.data.nameTrouble == nil)
        #expect(model.nameWitnessStanding(now: then.addingTimeInterval(5 * 86_400))?.overdue == true)
        model.dismissNameTrouble()
        #expect(model.data.nameWitnessed == nil && model.data.nameWitnessAsked == nil && model.data.nameChain != nil)
        model.data.nameChain = nil

        // A record made for this device: its ninth head is not the one in the list the witness signed.
        let fork = Array(worked[0..<8]) + chain(1, after: worked[7])
        await model.adoptHead(fork[0].head, heads: source(fork))
        await model.adoptHead(fork[8].head, heads: source(fork))
        model.noteWitnessed(signed, now: then)
        #expect(model.data.nameTrouble?.kind == .rewritten)
        let kept = AppModel.backupContents(of: model.data)
        #expect(kept.nameWitnessed == nil && kept.nameWitnessAsked == nil)

        // A signature that covers less than this device had when it last asked doesn't count as caught up.
        model.dismissNameTrouble()
        await model.adoptHead(worked[0].head, heads: source(worked))
        await model.adoptHead(worked[8].head, heads: source(worked))
        model.data.nameWitnessAsked = SeenHead(seq: 12, hash: Data(repeating: 1, count: 32), at: then.addingTimeInterval(-5 * 86_400))
        model.noteWitnessed(signed, now: then)
        #expect(model.data.nameWitnessed == nil && model.data.nameTrouble == nil)
        #expect(model.nameWitnessStanding(now: then)?.overdue == true)
    }

    /// A lookup's answer passes only when its proof holds, its head follows, and the record says that key has the
    /// name. No proof, or heads the relay keeps holding back, end in a warning.
    @Test func aLookupIsCheckedAgainstTheRecord() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let heads = source(worked)
        #expect(await model.nameBacked("alice", key: Self.bobsKey, proof: nil, heads: heads).ok == false, "an answer with no proof")
        #expect(model.data.nameTrouble?.kind == .unproved)
        model.data.nameTrouble = nil

        // This device has head 1; the proof is against head 9.
        await model.adoptHead(worked[0].head, heads: heads)
        let backed = await model.nameBacked("alice", key: Self.bobsKey, proof: aliceProof, heads: heads)
        #expect(backed.ok == true && backed.version == 3)
        #expect(model.data.nameHead?.seq == 9)
        #expect(await model.nameBacked("zed", key: nil, proof: zedProof, heads: heads).ok == true)
        #expect(await model.nameBacked("zed", key: nil, proof: aliceProof, heads: heads).ok == false, "another name's proof")
        model.data.nameTrouble = nil
        #expect(model.data.nameTrouble == nil)

        // The listing came with a key the record doesn't have for that name.
        #expect(await model.nameBacked("alice", key: Data(repeating: 9, count: 32), proof: aliceProof, heads: heads).ok == false)
        #expect(model.data.nameTrouble?.kind == .unproved)
        model.data.nameTrouble = nil
        // Not found, though the record says someone has it: let go of, and the record not saying so yet. Not a pass,
        // and nothing to warn of.
        #expect(await model.nameBacked("alice", key: nil, proof: aliceProof, heads: heads).ok == nil)
        #expect(model.data.nameTrouble == nil)

        // The relay shows a newer head and the heads that lead to it can't be fetched (a relay that is down looks the
        // same): never a pass, counted, and no warning however often.
        model.data.nameChain = [seen(worked[0])]
        for round in 1...4 {
            #expect(await model.nameBacked("alice", key: Self.bobsKey, proof: aliceProof, heads: { _ in nil }).ok == nil)
            #expect(model.data.nameTrouble == nil && model.data.nameUnchecked == round)
        }
        // An old head with an old proof (a past owner) is not a pass either.
        model.data.nameUnchecked = nil
        model.data.nameChain = [seen(worked[8]), SeenHead(seq: 10, hash: Data(repeating: 4, count: 32), at: Date())]
        #expect(await model.nameBacked("alice", key: Self.bobsKey, proof: aliceProof, heads: heads).ok == nil)
        #expect(model.data.nameTrouble == nil && model.data.nameUnchecked == 1)
        // A worse finding takes its place; a lesser one after that doesn't.
        model.noteNameTrouble(.rewritten)
        model.noteNameTrouble(.differs, with: "Someone")
        #expect(model.data.nameTrouble?.kind == .rewritten)
    }

    /// One of your names whose count of owners went up without this iPhone letting go of it is pointed out until seen.
    @Test func anOwnNameThatLeftAndCameBackIsPointedOut() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        model.noteOwnVersion(1, of: "nova")
        model.noteOwnVersion(1, of: "nova")
        #expect(model.data.nameSlips == nil)
        model.noteOwnVersion(3, of: "nova")
        #expect(model.data.nameSlips == ["nova"])
        #expect(model.data.ownNameVersions?[AppModel.nameTag("nova")] == 3)
        model.dismissNameSlip("nova")
        #expect(model.data.nameSlips == nil)
        model.noteOwnVersion(3, of: "nova")
        #expect(model.data.nameSlips == nil)
    }

    /// A friend's head is compared with the heads this device keeps, without asking the relay anything. The same
    /// number with another hash means the two were shown different records; one ahead waits until this device's record
    /// gets there, and a relay that keeps this device short of it for days is found out too.
    @Test func aFriendOnAnotherRecordIsNoticed() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let (ahead, behind, forked, stuck) = (makeContact("Ahead"), makeContact("Behind"), makeContact("Forked"), makeContact("Stuck"))
        model.data.contacts = [ahead, behind, forked, stuck]
        let real = chain(8)
        await model.adoptHead(real[1].head, heads: source(real))
        await model.adoptHead(real[4].head, heads: source(real))
        #expect(model.data.nameChain?.map(\.seq) == [2, 3, 4, 5])

        model.crossCheckHead(seen(real[2]), from: behind.fingerprint, persona: nil)
        model.crossCheckHead(seen(real[0]), from: behind.fingerprint, persona: nil)
        #expect(model.data.nameTrouble == nil)
        // A stranger's word counts for nothing.
        var twin = seen(real[3])
        twin.hash = Data(repeating: 5, count: 32)
        model.crossCheckHead(twin, from: Identity.generate().fingerprint, persona: nil)
        #expect(model.data.nameTrouble == nil && model.data.nameWaiting == nil)

        // Ahead of this device, on the same record: it waits, and is fine once this device gets there.
        model.crossCheckHead(seen(real[7]), from: ahead.fingerprint, persona: nil)
        // Ahead too, but on a record that parted from this device's after head 5.
        let fork = Array(real[0..<5]) + chain(3, after: real[4])
        model.crossCheckHead(seen(fork[6]), from: forked.fingerprint, persona: nil)
        #expect(model.data.nameWaiting?.count == 2 && model.data.nameTrouble == nil)
        await model.adoptHead(real[7].head, heads: source(real))
        #expect(model.data.nameWaiting == nil)
        #expect(model.data.nameTrouble?.kind == .differs && model.data.nameTrouble?.with == "Forked")

        // The same number as one this device has, with another hash.
        model.data.nameTrouble = nil
        model.crossCheckHead(twin, from: behind.fingerprint, persona: nil)
        #expect(model.data.nameTrouble?.kind == .differs && model.data.nameTrouble?.with == "Behind")

        // A friend has been ahead for days while this device kept asking for the newest head and was given the same one:
        // kept to compare, with no warning, and let go of after a month.
        model.data.nameTrouble = nil
        var beyond = seen(real[7])
        beyond.seq = 12
        model.crossCheckHead(beyond, from: stuck.fingerprint, persona: nil)
        model.settleWaitingHeads()
        #expect(model.data.nameWaiting?.count == 1 && model.data.nameTrouble == nil, "just told: nothing yet")
        let who = try #require(model.data.nameWaiting?.keys.first)
        model.data.nameWaiting?[who]?.since = Date().addingTimeInterval(-4 * 86_400)
        let newest = try #require(model.data.nameChain?.indices.last)
        model.data.nameChain?[newest].at = Date().addingTimeInterval(-4 * 86_400)
        model.settleWaitingHeads()
        await model.adoptHead(real[7].head, heads: source(real))
        model.settleWaitingHeads()
        #expect(model.data.nameTrouble == nil && model.data.nameWaiting?.count == 1, "still waiting to compare, nothing shown")
        model.data.nameWaiting?[who]?.since = Date().addingTimeInterval(-31 * 86_400)
        model.settleWaitingHeads()
        #expect(model.data.nameTrouble == nil && model.data.nameWaiting == nil)
        #expect(AppModel.backupContents(of: model.data).nameChain == nil)
    }

    /// The head goes to a friend once, on a receipt, without when it was fetched; an app from before reads the receipt
    /// as it always did, and none of it is in a backup.
    @Test func theHeadRidesOnAReceiptOnce() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let them = makeContact()
        model.data.contacts = [them]
        #expect(model.headToTell(them) == nil, "nothing to tell before a head is fetched")
        let head = seen(chain(1)[0])
        model.data.nameReports = ["": SeenHead(seq: head.seq, hash: head.hash, at: Date().addingTimeInterval(-40 * 3600))]
        #expect(model.headToTell(them) == nil, "a stale one isn't passed on")
        model.data.nameReports = ["": SeenHead(seq: head.seq, hash: head.hash, at: Date())]
        let told = try #require(model.headToTell(them))
        #expect(told.at == nil && told.same(as: head))
        #expect(model.headToTell(them) == nil, "once per head")

        let id = UUID()
        let sent = try JSONEncoder().encode(Payload.receipt(ids: [id], read: true, head: told))
        #expect(try JSONDecoder().decode(Payload.self, from: sent) == .receipt(ids: [id], read: true, head: told))
        let old = try JSONEncoder().encode(Payload.receipt(ids: [id], read: true))
        #expect(!String(decoding: old, as: UTF8.self).contains("head"))
        #expect(try JSONDecoder().decode(Payload.self, from: old) == .receipt(ids: [id], read: true, head: nil))

        // A warning doesn't stop it: friends of a device that noticed something need its head most. And a warning about
        // a missing proof, once seen, leaves the checked heads where they are.
        model.data.nameChain = [head]
        model.data.nameTrouble = NameTrouble(kind: .unproved, with: nil, date: Date())
        #expect(model.headToTell(makeContact()) != nil)
        model.dismissNameTrouble()
        #expect(model.data.nameTrouble == nil && model.data.nameChain == [head], "only a record that parted is started afresh")
        model.data.nameTrouble = NameTrouble(kind: .unproved, with: nil, date: Date())
        let kept = AppModel.backupContents(of: model.data)
        #expect(kept.nameReports == nil && kept.nameTrouble == nil && kept.nameWaiting == nil)
    }

    /// Following the chain shows every change the record made. One that took a name of this account's away from it is
    /// told to the person even though the name was put back before this iPhone next looked: nothing in between is lost.
    @Test func aNameSwappedAwayAndBackIsStillSeen() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        let me = try #require(model.me(nil))
        model.data.profile.handle = "nova"
        try #require(model.profile(for: nil).activeHandles == ["nova"])
        let mine = NameRecord.owner(me.card.signing, of: "nova")
        // The record: empty, then @nova is this account's, then someone else's, then this account's again.
        let place = NameRecord.place("nova")
        let none = Data(count: 32).base64EncodedString()
        var entries = chain(1)
        for (version, owner) in [(1, mine), (2, Data(repeating: 9, count: 32)), (3, mine)] {
            let before = try #require(entries.last)
            let after = leaf(owner, UInt64(version))
            let root = try #require(NameRecord.root(place: place, leaf: after, mask: none, siblings: []))
            entries.append(NameEntry(head: NameHead(seq: before.head.seq + 1, time: 86_400, root: root.base64EncodedString(),
                                                    prev: try #require(before.head.hash).base64EncodedString()),
                                     change: NameChange(place: place.base64EncodedString(), before: before.change?.after, after: after, mask: none, siblings: [])))
        }
        await model.adoptHead(entries[1].head, heads: source(entries))
        #expect(model.data.nameSlips == nil, "listed under this account's own key")
        #expect(await model.adoptHead(entries[3].head, heads: source(entries)) == .follows)
        #expect(model.data.nameSlips == ["nova"])
        #expect(model.data.nameTrouble == nil, "the record itself is in order; it is what it says that is told")

        // The same bytes spelled another way (base64 has spare bits at the end) are not taken as the same text: a relay
        // can't have a change pass the hashes and slip past the comparison with this account's own names.
        func respelled(_ text: String) -> String {
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
            var out = Array(text)
            let at = out.count - 2
            out[at] = letters[letters.firstIndex(of: out[at])! + 1]
            return String(out)
        }
        let placed = place.base64EncodedString()
        #expect(Data(base64Encoded: respelled(placed)) == place && NameRecord.hash32(respelled(placed)) == nil && NameRecord.hash32(placed) == place)
        var sly = entries
        sly[2].change?.place = respelled(placed)
        #expect(!NameRecord.joins(sly, from: seen(entries[1]), to: seen(entries[3])))
        sly = entries
        sly[2].change?.before?.owner = respelled(mine.base64EncodedString())
        #expect(!NameRecord.joins(sly, from: seen(entries[1]), to: seen(entries[3])))
        sly = entries
        sly[2].head.root = respelled(entries[2].head.root)
        #expect(!NameRecord.joins(sly, from: seen(entries[1]), to: seen(entries[3])))

        // A change this iPhone asked for is not held against anyone, even read days later, after a restart and after
        // taking the name back: letting go is remembered with its day, and the record's change is dated near it.
        model.dismissNameSlip("nova")
        model.data.nameChain = nil
        model.data.nameLetGo = [AppModel.nameTag("nova"): Self.day.addingTimeInterval(-86_400)]
        await model.adoptHead(entries[1].head, heads: source(entries))
        await model.adoptHead(entries[3].head, heads: source(entries))
        #expect(model.data.nameSlips == nil)
        // Let go of long before the change: not this iPhone's doing.
        model.data.nameChain = nil
        model.data.nameLetGo = [AppModel.nameTag("nova"): Self.day.addingTimeInterval(-10 * 86_400)]
        await model.adoptHead(entries[1].head, heads: source(entries))
        await model.adoptHead(entries[3].head, heads: source(entries))
        #expect(model.data.nameSlips == ["nova"])
        #expect(AppModel.backupContents(of: model.data).nameLetGo == nil)
    }

    /// With the record's key built in, a head the relay didn't sign is refused, a friend can't make one up, and two
    /// signed heads with one number are kept as proof.
    @Test func onlySignedHeadsCount() async throws {
        let model = try await makeModel()
        defer { model.lock() }
        NameRecord.recordKey = Data(base64Encoded: Self.key)
        defer { NameRecord.recordKey = nil }
        let friend = makeContact("Friend")
        model.data.contacts = [friend]
        var unsigned = worked[8].head
        unsigned.sig = nil
        #expect(await model.adoptHead(unsigned, heads: source(worked)) == .broken)
        #expect(model.data.nameTrouble?.kind == .unproved && model.data.nameHead == nil)
        model.dismissNameTrouble()
        #expect(await model.adoptHead(worked[6].head, heads: source(worked)) == .follows)
        #expect(await model.adoptHead(worked[8].head, heads: source(worked)) == .follows)
        #expect(model.data.nameHead?.signed == true)

        var made = seen(worked[7])
        made.hash = Data(repeating: 5, count: 32)
        model.crossCheckHead(made, from: friend.fingerprint, persona: nil)
        #expect(model.data.nameTrouble == nil, "a head the relay never signed is ignored")
        model.crossCheckHead(seen(worked[7]), from: friend.fingerprint, persona: nil)
        #expect(model.data.nameTrouble == nil)

        // A lookup of a name that changed hands this week says so; alice's last change was long ago.
        _ = await model.nameBacked("alice", key: Self.bobsKey, proof: aliceProof, heads: source(worked))
        let alice = DirectoryProfile(handle: "alice", name: "A", bio: "", signingKey: Self.bobsKey, agreementKey: Self.bobsKey, sendID: Mailbox.make().sendID)
        #expect(model.nameChangedHands(alice) == nil)
    }
}
