import Testing
import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
@testable import Pulshade

/// Holding one of your messages shows when it was sent, delivered and read; the ticks turn blue once it's read.
@MainActor
@Suite struct MessageInfoTests {
    @Test func eachStepIsTimedOnceAndNeverGoesBack() {
        var m = Message(sender: "me", text: "hi")
        let t1 = Date(timeIntervalSince1970: 1_000), t2 = t1.addingTimeInterval(5), t3 = t1.addingTimeInterval(60)
        m.advance(to: .sent, at: t1)
        m.advance(to: .delivered, at: t2)
        m.advance(to: .delivered, at: t3)
        #expect(m.sentAt == t1 && m.deliveredAt == t2 && m.readAt == nil)
        m.advance(to: .read, at: t3)
        m.advance(to: .sent, at: t3.addingTimeInterval(9))
        #expect(m.status == .read && m.sentAt == t1 && m.deliveredAt == t2 && m.readAt == t3)
    }

    @Test func aReadReceiptArrivingFirstAlsoMeansDelivered() {
        var m = Message(sender: "me", text: "hi")
        let t = Date(timeIntervalSince1970: 2_000)
        m.advance(to: .read, at: t)
        #expect(m.sentAt == t && m.deliveredAt == t && m.readAt == t)
    }

    @Test func timesSurviveTheVaultAndOldMessagesHaveNone() throws {
        var m = Message(sender: "me", text: "hi")
        m.advance(to: .read, at: Date(timeIntervalSince1970: 3_000))
        let back = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(m))
        #expect(back.readAt == m.readAt && back.deliveredAt == m.deliveredAt && back.sentAt == m.sentAt)
        // A message saved by build 23 has no times: it decodes, and Info says the step was reached without a time.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as! [String: Any]
        for key in ["sentAt", "deliveredAt", "readAt"] { old[key] = nil }
        let legacy = try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.readAt == nil && legacy.status == .read)
        let rows = MessageInfoSheet.rows(for: legacy, in: .direct, readReceiptsOn: true)
        #expect(rows.map(\.title) == ["Read", "Delivered", "Sent"])
        #expect(rows[0].when == "Yes, time not noted" && rows[1].when == "Yes, time not noted")
    }

    @Test func theRelaysWordShowsTwoTicksWithoutCountingAsAReceipt() {
        var m = Message(sender: "me", text: "hi")
        let t = Date(timeIntervalSince1970: 4_000)
        m.advance(to: .sent, at: t)
        m.reachedAt = t.addingTimeInterval(3)
        #expect(m.status == .sent && m.shownStatus == .delivered && m.shownDeliveredAt == t.addingTimeInterval(3))
        m.advance(to: .delivered, at: t.addingTimeInterval(60))
        #expect(m.shownDeliveredAt == t.addingTimeInterval(3), "the earlier of the two")
        m.advance(to: .read, at: t.addingTimeInterval(90))
        #expect(m.shownStatus == .read)
    }

    @Test func infoListsWhatTheChatCanKnow() {
        let now = Date()
        var m = Message(sender: "me", text: "hi", date: now)
        m.advance(to: .delivered, at: now)
        let direct = MessageInfoSheet.rows(for: m, in: .direct, readReceiptsOn: true, now: now)
        #expect(direct.map(\.title) == ["Read", "Delivered", "Sent"])
        #expect(direct[0].when == "Not yet" && direct[1].when.hasPrefix("Today, "))
        // Your read receipts off: you don't see theirs, so no Read row.
        #expect(MessageInfoSheet.rows(for: m, in: .direct, readReceiptsOn: false, now: now).map(\.title) == ["Delivered", "Sent"])
        // A group's posts aren't confirmed one by one.
        #expect(MessageInfoSheet.rows(for: m, in: .group, readReceiptsOn: true, now: now).map(\.title) == ["Sent"])
        #expect(MessageInfoSheet.rows(for: m, in: .channel, readReceiptsOn: true, now: now).map(\.title) == ["Sent"])
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        #expect(MessageInfoSheet.stamp(yesterday, now: now).hasPrefix("Yesterday, "))
    }

    @Test func readTicksAreBlueAndStandApartFromEachBubble() {
        for theme in Theme.all {
            for backdrop in [StatusTicks.Backdrop.plain, .bubble, .dark] {
                let blue = StatusTicks.readBlue(theme, on: backdrop)
                #expect(blue.isBlue, "\(theme.name) \(backdrop)")
            }
            // On your own bubble the read blue must differ clearly from the bubble itself.
            #expect(contrast(StatusTicks.readBlue(theme, on: .bubble), theme.ink.bubble) >= 3, "\(theme.name)")
            #expect(contrast(StatusTicks.readBlue(theme, on: .plain), theme.ink.base) >= 3, "\(theme.name)")
        }
    }

    /// Pulshade's own banner goes up only when the message has waited, the app is behind, and Apple's never came.
    @Test func ownBannerOnlyWhenApplesNeverCame() {
        let long = AppModel.standInAfter
        #expect(AppModel.standInDue(waited: long, inFront: false, appleBannerCame: false))
        #expect(!AppModel.standInDue(waited: long - 1, inFront: false, appleBannerCame: false))
        #expect(!AppModel.standInDue(waited: long, inFront: true, appleBannerCame: false))
        #expect(!AppModel.standInDue(waited: long, inFront: false, appleBannerCame: true))
    }

    private func contrast(_ a: Color, _ b: Color) -> Double {
        let la = a.luminance, lb = b.luminance
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

/// Bob with read receipts on turns Alice's ticks blue and gives her a read time; Cara with them off never does.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PULSHADE_RELAY_TEST"] == "1"), .serialized)
struct MessageInfoRelayTests {
    private func makeUser(_ name: String) async throws -> AppModel {
        let model = testModel("pulshade-test")
        try await model.create(identity: .generate(), profile: Profile(name: name), passcode: "test-passcode")
        model.data.security.keepBackup = false
        return model
    }

    private func until(_ models: [AppModel], seconds: Double = 40, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end {
            for m in models { await m.syncOnceFully() }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func readTimeOnlyFromSomeoneWithReadReceiptsOn() async throws {
        let alice = try await makeUser("Alice"), bob = try await makeUser("Bob"), cara = try await makeUser("Cara")
        defer { for m in [alice, bob, cara] { m.lock() } }
        cara.data.security.readReceipts = false
        _ = try #require(bob.addContact(code: alice.makeInviteCode(), nickname: ""))
        _ = try #require(cara.addContact(code: alice.makeInviteCode(), nickname: ""))
        let all = [alice, bob, cara]
        await until(all) {
            alice.contact(bob.fingerprint)?.devices.first?.session != nil
                && alice.contact(cara.fingerprint)?.devices.first?.session != nil
        }
        let toBob = alice.startConversation(kind: .direct, title: "", members: [bob.fingerprint])
        let toCara = alice.startConversation(kind: .direct, title: "", members: [cara.fingerprint])
        alice.send("for bob", in: toBob.id)
        alice.send("for cara", in: toCara.id)
        func mine(_ c: Conversation) -> Message? { alice.conversation(c.id)?.messages.first { $0.isMine } }
        await until(all) { mine(toBob)?.status.rank ?? 0 >= 2 && mine(toCara)?.status.rank ?? 0 >= 2 }
        for m in [bob, cara] {
            for c in m.data.conversations where c.kind == .direct { m.markRead(c.id) }
        }
        await until(all) { mine(toBob)?.status == .read }
        // Cara's receipts take as long as Bob's would have: give them the same time, and more.
        await until(all, seconds: 22) { false }
        let bobs = try #require(mine(toBob)), caras = try #require(mine(toCara))
        #expect(bobs.status == .read)
        #expect(bobs.readAt != nil && bobs.deliveredAt != nil && bobs.readAt! >= bobs.deliveredAt!)
        #expect(caras.status == .delivered && caras.readAt == nil && caras.deliveredAt != nil)
    }

    /// A message on one tick says why that can be nothing wrong; one that arrived, or a group's post, doesn't.
    @Test func oneTickSaysWhatItMeans() {
        var m = Message(sender: "me", text: "hi")
        #expect(!MessageInfoSheet.waiting(m), "not sent yet")
        m.advance(to: .sent, at: Date())
        #expect(MessageInfoSheet.waiting(m))
        #expect(MessageInfoSheet.footer(for: .direct, readReceiptsOn: true, waiting: true)?.hasPrefix(MessageInfoSheet.oneTick) == true)
        #expect(MessageInfoSheet.footer(for: .group, readReceiptsOn: true, waiting: true) == MessageInfoSheet.footer(for: .group, readReceiptsOn: true))
        m.advance(to: .delivered, at: Date())
        #expect(!MessageInfoSheet.waiting(m))
    }
}


private extension Color {
    var rgb: (Double, Double, Double) {
        #if canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b)
        #else
        let c = NSColor(self).usingColorSpace(.sRGB)!
        return (c.redComponent, c.greenComponent, c.blueComponent)
        #endif
    }
    var luminance: Double {
        func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let (r, g, b) = rgb
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
    /// Blue is the strongest part, well ahead of red.
    var isBlue: Bool { let (r, g, b) = rgb; return b >= g && b > r + 0.2 }

}
