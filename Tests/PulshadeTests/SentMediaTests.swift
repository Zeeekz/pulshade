import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import Pulshade

/// Your own photos, clips, voice notes and stories live in the sealed media pool, like received ones: the account's file
/// holds only where they are, so a save doesn't encrypt and write them all again. And a change is saved once, not at every
/// beat of the upkeep.
@MainActor
@Suite(.serialized) struct SentMediaTests {
    static func photo(_ side: Int = 300) throws -> Data {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Noise, so it doesn't shrink to nothing: big enough to travel apart from its message.
        let noise = Data.random(side * side * 4)
        noise.withUnsafeBytes { context.data!.copyMemory(from: $0.baseAddress!, byteCount: noise.count) }
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func makeModel(_ directory: URL? = nil) async throws -> (AppModel, Conversation.ID) {
        let model = testModel("pulshade-sent-media")
        try await model.create(identity: .generate(), profile: Profile(name: "Me"), passcode: "test-passcode")
        model.data.relay = "http://127.0.0.1:9"  // nothing listens here
        let them = Identity.generate()
        var contact = Contact(fingerprint: them.fingerprint, name: "Them", signingKey: them.card.signing, agreementKey: them.card.agreement,
                              sendID: Mailbox.make().sendID, receiveKey: Mailbox.make().receiveKey, device: Data([1, 2, 3]))
        contact.pq = them.pq.pin
        model.data.contacts = [contact]
        return (model, model.startConversation(kind: .direct, title: "Them", members: [them.fingerprint]).id)
    }

    private func reopened(_ model: AppModel) async throws -> AppModel {
        model.lock()
        let fresh = AppModel(vault: Vault(directory: model.vault.directory), watchSystem: false)
        fresh.trafficShaping = false; fresh.cutOffOnLock = false; fresh.callAudio = false; fresh.unlockSettle = .zero
        try #require(await fresh.unlock(passcode: "test-passcode"))
        return fresh
    }

    private func poolFile(_ model: AppModel, _ ref: MediaFileRef) -> URL {
        MediaPool(directory: model.vault.directory).mediaDirectory.appendingPathComponent(ref.name)
    }

    /// What `data` takes when it is written, without what still waits to be sent.
    private func savedSize(_ model: AppModel) throws -> Int {
        var data = model.data
        data.outbox = []
        for i in data.contacts.indices { for d in data.contacts[i].devices.indices { data.contacts[i].devices[d].pending = [] } }
        return try JSONEncoder.pulshade.encode(data).count
    }

    // MARK: Saved when something changed

    @Test func aPassWithNothingNewWritesNothing() async throws {
        let (model, _) = try await makeModel()
        defer { model.lock() }
        for _ in 0..<3 { await model.syncOnceFully() }
        model.settleSaves()
        let begun = model.saveWritesBegun
        for _ in 0..<10 { await model.syncOnceFully() }
        model.settleSaves()
        #expect(model.saveWritesBegun == begun, "\(model.saveWritesBegun - begun) writes in 10 passes")
        #expect(!model.hasUnsavedChanges)
    }

    @Test func aChangeNobodySavedIsWrittenAtTheNextPass() async throws {
        let (model, _) = try await makeModel()
        defer { model.lock() }
        for _ in 0..<3 { await model.syncOnceFully() }
        model.settleSaves()
        model.data.contacts[0].name = "Changed"
        #expect(model.hasUnsavedChanges)
        await model.syncOnceFully()
        model.settleSaves()
        let identity = try #require(model.identity)
        #expect(try model.vault.load(with: identity)?.contacts.first?.name == "Changed")
    }

    @Test func aFailedWriteIsTriedAgainWithNothingElseChanged() async throws {
        let (model, _) = try await makeModel()
        defer { model.failSavesForTesting = false; model.lock() }
        for _ in 0..<3 { await model.syncOnceFully() }
        model.settleSaves()
        model.failSavesForTesting = true
        model.data.contacts[0].name = "Changed"
        model.save()
        model.settleSaves()
        #expect(model.lastSaveFailed && model.hasUnsavedChanges)
        model.failSavesForTesting = false
        await model.syncOnceFully()
        model.settleSaves()
        let identity = try #require(model.identity)
        #expect(!model.lastSaveFailed && !model.hasUnsavedChanges)
        #expect(try model.vault.load(with: identity)?.contacts.first?.name == "Changed")
    }

    /// A save that couldn't drop the key of the file it replaced is followed by one that can: an old copy of the account, with
    /// what was deleted since, doesn't stay openable until something else happens to change.
    @Test func anOldKeyLeftBehindIsDroppedAtTheNextPass() async throws {
        let (model, _) = try await makeModel()
        defer { model.keepOldKeyForTesting = false; model.lock() }
        for _ in 0..<3 { await model.syncOnceFully() }
        model.settleSaves()
        model.keepOldKeyForTesting = true
        model.save()
        model.settleSaves()
        #expect(model.hasUnsavedChanges)
        model.keepOldKeyForTesting = false
        await model.syncOnceFully()
        model.settleSaves()
        #expect(!model.hasUnsavedChanges)
    }

    // MARK: Kept in the pool

    @Test func whatYouSendIsKeptInThePoolAndComesBack() async throws {
        let (first, chat) = try await makeModel()
        let before = try savedSize(first)
        let photo = try Self.photo(), sound = Data.random(200_000), clip = Data.random(900_000)
        first.send("look", image: photo, in: chat)
        first.send("", voice: VoiceNote(audio: sound, duration: 3, levels: [1, 2]), in: chat)
        first.sendVideo(clip, poster: photo, seconds: 2, in: chat)
        first.postStory(.image(photo, caption: "a day"))
        first.postStory(.video(clip, caption: "a clip"))
        #expect(try savedSize(first) - before < 20_000, "only where they are is saved with the account")

        let model = try await reopened(first)
        defer { model.lock() }
        let sent = try #require(model.conversation(chat)).messages.filter(\.isMine)
        #expect(sent.count == 3 && sent.allSatisfy { $0.image == nil && $0.video == nil && $0.voice?.audio.isEmpty != false })
        #expect(model.imageData(for: sent[0]) == photo && model.voiceAudio(for: sent[1]) == sound)
        #expect(model.videoData(for: sent[2]) == clip && model.imageData(for: sent[2]) == photo)
        #expect(model.myStories.count == 2)
        #expect(Set(model.myStories.compactMap(model.storyData)) == [photo, clip])
        #expect(model.receivedMediaBytes == 0, "your own media doesn't count against what others send")
        // Nothing of it on the disk as it is.
        for name in FileManager.default.enumerator(atPath: model.vault.directory.path)?.allObjects as? [String] ?? [] {
            guard let bytes = try? Data(contentsOf: model.vault.directory.appendingPathComponent(name)) else { continue }
            #expect(bytes.range(of: photo.prefix(64)) == nil && bytes.range(of: sound.prefix(64)) == nil && bytes.range(of: clip.prefix(64)) == nil)
        }
    }

    /// Sent again, a message carries the bytes and never where they are kept here.
    @Test func sentAgainItCarriesTheBytesAndNotTheirPlace() async throws {
        let (model, chat) = try await makeModel()
        defer { model.lock() }
        let photo = try Self.photo(), sound = Data.random(80_000)
        model.send("look", image: photo, in: chat)
        model.send("", voice: VoiceNote(audio: sound, duration: 3, levels: []), in: chat)
        let convo = try #require(model.conversation(chat))
        let mine = convo.messages.filter(\.isMine)
        let first = try #require(model.wireForResend(mine[0], in: convo)), second = try #require(model.wireForResend(mine[1], in: convo))
        #expect(first.image == photo && first.text == "look")
        #expect(second.voice?.audio == sound && second.voice?.audioFile == nil)
    }

    /// A file that can't be read (an iPhone that has locked) isn't sent as an empty message, and isn't given up either.
    @Test func whatCantBeReadIsNotSentEmpty() async throws {
        let (first, chat) = try await makeModel()
        first.send("look", image: try Self.photo(), in: chat)
        let model = try await reopened(first)
        defer { model.lock() }
        let convo = try #require(model.conversation(chat))
        let mine = try #require(convo.messages.first { $0.isMine })
        let file = poolFile(model, try #require(mine.imageFile)), aside = file.appendingPathExtension("away")
        try FileManager.default.moveItem(at: file, to: aside)
        #expect(!model.mediaIsReadable(mine) && model.wireForResend(mine, in: convo) == nil)
        let waiting = model.data.outbox.count + model.data.contacts[0].devices[0].pending.count
        model.retrySend(mine.id, in: chat)
        #expect(model.data.outbox.count + model.data.contacts[0].devices[0].pending.count == waiting, "what waits is left as it is")
        try FileManager.default.moveItem(at: aside, to: file)
        // A miss is remembered for a few seconds.
        try await Task.sleep(for: .seconds(5.1))
        #expect(model.wireForResend(mine, in: convo)?.image != nil)
    }

    /// A forwarded voice note has a file of its own: deleting one copy leaves the other.
    @Test func aForwardedVoiceNoteIsACopyOfItsOwn() async throws {
        let (model, chat) = try await makeModel()
        defer { model.lock() }
        let other = Identity.generate()
        model.data.contacts.append(Contact(fingerprint: other.fingerprint, name: "Other", signingKey: other.card.signing,
                                           agreementKey: other.card.agreement, sendID: Mailbox.make().sendID, device: Data([9])))
        let second = model.startConversation(kind: .direct, title: "Other", members: [other.fingerprint]).id
        let sound = Data.random(80_000)
        model.send("", voice: VoiceNote(audio: sound, duration: 3, levels: []), in: chat)
        let original = try #require(model.conversation(chat)?.messages.last)
        model.forward(original, from: chat, to: second)
        let copy = try #require(model.conversation(second)?.messages.last)
        #expect(copy.voice?.audioFile != nil && copy.voice?.audioFile?.name != original.voice?.audioFile?.name)
        model.removeLocally(chat)
        model.save()
        #expect(model.voiceAudio(for: copy) == sound)
    }

    /// Deleted, its file is overwritten and becomes filler.
    @Test func deletingWhatYouSentWipesItsFile() async throws {
        let (model, chat) = try await makeModel()
        defer { model.lock() }
        model.send("look", image: try Self.photo(), in: chat)
        let ref = try #require(model.conversation(chat)?.messages.last?.imageFile)
        let before = try Data(contentsOf: poolFile(model, ref))
        let i = try #require(model.data.conversations.firstIndex { $0.id == chat })
        model.data.conversations[i].messages.removeAll()
        model.save()
        #expect(try Data(contentsOf: poolFile(model, ref)) != before)
        #expect(model.data.mediaFillers?.contains(ref.name) == true)
    }

    /// Editing a story's words keeps its picture.
    @Test func anEditedStoryKeepsItsPicture() async throws {
        let (model, _) = try await makeModel()
        defer { model.lock() }
        let photo = try Self.photo()
        model.postStory(.image(photo, caption: "before"))
        let id = try #require(model.myStories.first?.id)
        model.editStory(id, style: .image(Data(), caption: "after"), audience: .everyone, lifetime: StoryLifetime.day.rawValue)
        let story = try #require(model.myStories.first)
        #expect(model.storyData(for: story) == photo)
        if case let .image(_, caption) = story.style { #expect(caption == "after") } else { Issue.record("not a photo story") }
    }

    // MARK: From before

    /// Media sent with an older build moves over a little at a time, and all of it is still there after.
    @Test func oldSentMediaMovesALittleAtATime() async throws {
        let (model, chat) = try await makeModel()
        let i = try #require(model.data.conversations.firstIndex { $0.id == chat })
        let photos = (0..<14).map { _ in Data.random(900_000) }
        model.data.conversations[i].messages = photos.map { Message(sender: "me", text: "", image: $0, status: .delivered) }
        model.data.stories = [Story(author: "me", style: .image(photos[0], caption: "old"))]
        let before = try savedSize(model)
        // As at an unlock: nothing has been looked for yet.
        let fresh = try await reopened(model)
        defer { fresh.lock() }
        func inside() -> Int { fresh.conversation(chat)!.messages.count { $0.image != nil } }
        // The unlock's own upkeep may have moved some by now.
        let left = inside()
        fresh.tendSentMedia()
        let moved = left - inside()
        #expect(inside() > 0 && (1...3).contains(moved), "\(moved) of \(left) at one beat")
        #expect(fresh.conversation(chat)!.messages.compactMap(fresh.imageData) == photos, "none missing part-way")
        for _ in 0..<6 { fresh.tendSentMedia() }
        #expect(inside() == 0)
        #expect(fresh.conversation(chat)!.messages.compactMap(fresh.imageData) == photos)
        #expect(fresh.data.stories.first?.mediaFile != nil && fresh.data.stories.first.flatMap(fresh.storyData) == photos[0])
        #expect(try savedSize(fresh) < before / 20)
        let again = try await reopened(fresh)
        defer { again.lock() }
        #expect(again.conversation(chat)?.messages.compactMap(again.imageData) == photos)
    }

    /// A voice note forwarded by an older build holds its sound and also names the file of the one it was copied from. It gets
    /// a file of its own, and the first copy keeps its.
    @Test func anOldForwardedVoiceNoteGetsAFileOfItsOwn() async throws {
        let (model, chat) = try await makeModel()
        let i = try #require(model.data.conversations.firstIndex { $0.id == chat })
        let sound = Data.random(80_000), ref = try #require(model.storeReceivedMedia(sound))
        let theirs = model.data.contacts[0].fingerprint
        model.data.conversations[i].messages = [
            Message(sender: theirs, text: "", voice: VoiceNote(audio: Data(), audioFile: ref, duration: 1, levels: []), status: .delivered),
            Message(sender: "me", text: "", voice: VoiceNote(audio: sound, audioFile: ref, duration: 1, levels: []), status: .delivered)]
        let fresh = try await reopened(model)
        defer { fresh.lock() }
        fresh.tendSentMedia()
        let copy = try #require(fresh.conversation(chat)?.messages.last)
        #expect(copy.voice?.audio.isEmpty == true && copy.voice?.audioFile?.name != ref.name)
        #expect(fresh.conversation(chat)?.messages.map(fresh.voiceAudio) == [sound, sound])
    }

    /// With no pool to write to, everything stays inside the encrypted account, and is sent all the same.
    @Test func withoutAPoolItStaysInTheVault() async throws {
        let (model, chat) = try await makeModel()
        defer { model.lock() }
        #expect(FileManager.default.createFile(atPath: model.vault.directory.appendingPathComponent("media").path, contents: Data([1])))
        let photo = try Self.photo()
        model.send("look", image: photo, in: chat)
        let convo = try #require(model.conversation(chat)), mine = try #require(convo.messages.last)
        #expect(mine.image == photo && mine.imageFile == nil)
        #expect(model.wireForResend(mine, in: convo)?.image == photo)
        try FileManager.default.removeItem(at: model.vault.directory.appendingPathComponent("media"))
        model.tendSentMedia()
        #expect(model.conversation(chat)?.messages.last?.imageFile == nil, "not tried again straight away")
        model.tendSentMedia(now: Date().addingTimeInterval(61))
        #expect(model.conversation(chat)?.messages.last?.imageFile != nil)
    }
}
