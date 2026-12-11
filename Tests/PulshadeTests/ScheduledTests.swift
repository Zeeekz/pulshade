import Testing
import Foundation
@testable import Pulshade

/// A message set to go later waits on the device, goes when its time comes and the app is unlocked, and never rides in
/// the backup.
@MainActor
@Suite struct ScheduledTests {
    private func chat(_ model: AppModel) throws -> Conversation {
        try #require(model.data.conversations.first { $0.kind == .direct && model.canPost(in: $0) })
    }

    @Test func itWaitsThenGoesAtItsTime() throws {
        let model = AppModel.demo()
        let c = try chat(model)
        let now = Date()
        let before = try #require(model.conversation(c.id)).messages.count
        #expect(model.schedule("  see you at nine  ", at: now.addingTimeInterval(600), in: c.id, now: now))
        #expect(model.scheduled(in: c.id).map(\.text) == ["see you at nine"])
        // Not yet.
        model.scheduledTick(now: now.addingTimeInterval(300))
        #expect(model.conversation(c.id)?.messages.count == before && model.scheduled(in: c.id).count == 1)
        // Its time: it is sent like any message, and no longer waits.
        model.scheduledTick(now: now.addingTimeInterval(601))
        let after = try #require(model.conversation(c.id))
        #expect(after.messages.count == before + 1 && after.messages.last?.text == "see you at nine" && after.messages.last?.isMine == true)
        #expect(model.data.scheduled == nil)
    }

    @Test func whatCantBeScheduledIsRefused() throws {
        let model = AppModel.demo()
        let c = try chat(model)
        let now = Date()
        #expect(!model.schedule("   ", at: now.addingTimeInterval(600), in: c.id, now: now), "nothing to send")
        #expect(!model.schedule("late", at: now.addingTimeInterval(-5), in: c.id, now: now), "a time that has passed")
        #expect(!model.schedule("far", at: now.addingTimeInterval(AppModel.scheduleFurthest + 60), in: c.id, now: now))
        #expect(!model.schedule("nowhere", at: now.addingTimeInterval(600), in: UUID(), now: now), "no such chat")
        for n in 0..<AppModel.scheduledLimit { #expect(model.schedule("m\(n)", at: now.addingTimeInterval(600), in: c.id, now: now)) }
        #expect(!model.schedule("one too many", at: now.addingTimeInterval(600), in: c.id, now: now))
    }

    @Test func takenBackOrSentNowOrItsChatGone() throws {
        let model = AppModel.demo()
        let c = try chat(model)
        let now = Date()
        model.schedule("first", at: now.addingTimeInterval(600), in: c.id, now: now)
        model.schedule("second", at: now.addingTimeInterval(900), in: c.id, now: now)
        let (first, second) = (try #require(model.scheduled(in: c.id).first), try #require(model.scheduled(in: c.id).last))
        let before = try #require(model.conversation(c.id)).messages.count
        model.cancelScheduled(first.id)
        model.sendScheduledNow(second.id)
        #expect(model.data.scheduled == nil)
        #expect(model.conversation(c.id)?.messages.count == before + 1 && model.conversation(c.id)?.messages.last?.text == "second")
        // One whose chat is gone by its time is dropped, not sent anywhere else.
        model.schedule("orphan", at: now.addingTimeInterval(600), in: c.id, now: now)
        model.data.conversations.removeAll { $0.id == c.id }
        model.scheduledTick(now: now.addingTimeInterval(700))
        #expect(model.data.scheduled == nil)
    }

    @Test func itIsSavedWithTheVaultAndOldDataHasNone() throws {
        var data = AppData()
        data.scheduled = [ScheduledMessage(conversation: UUID(), text: "later", sendAt: Date(timeIntervalSince1970: 1_800_000_000))]
        let back = try JSONDecoder.pulshade.decode(AppData.self, from: JSONEncoder.pulshade.encode(data))
        #expect(back.scheduled == data.scheduled)
        // Chat that hasn't gone yet is still chat: it never rides in the relay backup.
        #expect(AppModel.backupContents(of: data).scheduled == nil)
        #expect(try JSONDecoder.pulshade.decode(AppData.self, from: JSONEncoder.pulshade.encode(AppData())).scheduled == nil)
        #expect(ScheduleSheet.tomorrowMorning(from: Date(timeIntervalSince1970: 1_800_000_000)) > Date(timeIntervalSince1970: 1_800_000_000))
    }
}
