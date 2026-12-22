import Testing
import Foundation
import CoreGraphics
import ImageIO
@testable import Pulshade

/// Pulshade left open with nothing happening leaves the disk alone. The whole account is one sealed file, so every save
/// encrypts and writes all of it: one at every beat of the upkeep wore on the battery for as long as the app was open.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct IdleWriteTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-idle-writes")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        return model
    }

    /// Two friends with a chat and a group, everything delivered and answered.
    private func quietPair() async throws -> (AppModel, AppModel, Conversation.ID) {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob")
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        for _ in 0..<8 { await alice.syncOnceFully(); await bob.syncOnceFully() }
        let fp = try #require(bob.identity?.fingerprint)
        let chat = alice.startConversation(kind: .direct, title: "", members: [fp])
        alice.send("hi", in: chat.id)
        for _ in 0..<6 { await alice.syncOnceFully(); await bob.syncOnceFully() }
        if let theirs = bob.data.conversations.first(where: { $0.kind == .direct }) { bob.send("hey", in: theirs.id) }
        for _ in 0..<6 { await alice.syncOnceFully(); await bob.syncOnceFully() }
        _ = alice.startConversation(kind: .group, title: "Two", members: [fp])
        for _ in 0..<12 { await alice.syncOnceFully(); await bob.syncOnceFully() }
        try #require(alice.data.conversations.contains { $0.shared != nil })
        return (alice, bob, chat.id)
    }

    /// Runs the app's own beat (upkeep every 1.5 to 3 seconds, every lane fetching on its own clock) for a while.
    private func writes(_ model: AppModel, over seconds: Double) async throws -> Int {
        model.lock()
        model.trafficShaping = true
        try #require(await model.unlock(passcode: "test-passcode"))
        // What an unlock itself changes is written first.
        try await Task.sleep(for: .seconds(5))
        model.settleSaves()
        let begun = model.saveWritesBegun
        try await Task.sleep(for: .seconds(seconds))
        model.settleSaves()
        return model.saveWritesBegun - begun
    }

    /// It wrote 13 times in 30 seconds, all of the account each time. The odd write is allowed for: a pairwise session or a
    /// group may have something due in that very window.
    @Test func anOpenAppNothingHappensInDoesNotWrite() async throws {
        let (alice, bob, _) = try await quietPair()
        defer { alice.lock(); bob.lock() }
        let n = try await writes(alice, over: 15)
        print("IDLE \(n) writes in 15 s")
        #expect(n <= 1, "\(n) writes in 15 seconds with nothing happening")
        // And it still writes as soon as something does change.
        let begun = alice.saveWritesBegun
        alice.data.profile.name = "Changed"
        for _ in 0..<50 where alice.saveWritesBegun == begun { try await Task.sleep(for: .milliseconds(100)) }
        alice.settleSaves()
        let identity = try #require(alice.identity)
        #expect(try alice.vault.load(with: identity)?.profile.name == "Changed")
    }

    /// A photo, voice note and video sent to someone and asked for again come whole both times, from the pool.
    @Test func whatYouSentCanBeAskedForAgain() async throws {
        let (alice, bob, chat) = try await quietPair()
        defer { alice.lock(); bob.lock() }
        alice.clipQuiet = 0; bob.clipQuiet = 0
        let photo = try SentMediaTests.photo(), sound = Data.random(90_000), clip = Data.random(300_000)
        alice.send("", image: photo, in: chat)
        alice.send("", voice: VoiceNote(audio: sound, duration: 2, levels: [1]), in: chat)
        alice.sendVideo(clip, poster: photo, seconds: 1, in: chat)
        alice.postStory(.image(photo, caption: "story"))
        let theirs = try #require(bob.data.conversations.first { $0.kind == .direct && $0.shared == nil }).id
        func got() -> [Message] { bob.conversation(theirs)?.messages.filter { !$0.isMine && ($0.isVideo || $0.imageFile != nil || $0.voice?.audioFile != nil) } ?? [] }
        func settled() -> Bool { got().count == 3 && got().allSatisfy { !AppModel.isPending($0) } && bob.data.stories.contains(where: \.isReady) }
        for _ in 0..<60 where !settled() { await alice.syncOnceFully(); await bob.syncOnceFully(); try await Task.sleep(for: .milliseconds(50)) }
        try #require(settled())
        #expect(bob.storyData(for: bob.data.stories[0]) == photo)
        // Bob's copies are lost, and he asks for each again.
        for m in got() {
            let c = try #require(bob.data.conversations.firstIndex { $0.id == theirs })
            let k = try #require(bob.data.conversations[c].messages.firstIndex { $0.id == m.id })
            if m.isVideo { bob.data.conversations[c].messages[k].videoFile = nil } else if m.voice != nil {
                bob.data.conversations[c].messages[k].voice?.audioFile = nil
            } else { bob.data.conversations[c].messages[k].imageFile = nil }
            bob.data.conversations[c].messages[k].mediaDropped = true
            bob.getMediaAnyway(messageID: m.id, in: theirs)
        }
        for _ in 0..<60 where !settled() { await alice.syncOnceFully(); await bob.syncOnceFully(); try await Task.sleep(for: .milliseconds(50)) }
        let back = got()
        #expect(back.first { !$0.isVideo && $0.voice == nil }.flatMap(bob.imageData) == photo)
        #expect(back.first { $0.voice != nil }.flatMap(bob.voiceAudio) == sound)
        #expect(back.first { $0.isVideo }.flatMap(bob.videoData) == clip)
    }
}
