import Foundation
import CryptoKit

/// Which connection each kind of traffic goes on. A lane's name never leaves the phone; the app keeps one set of
/// connections for each.
///
/// - Each persona's mailboxes are read on a lane of their own, its groups with them.
/// - Sending lanes are let go of after a burst of sending, or after a few minutes, and nothing is sent on them just to
///   keep them open (`SendLanes`).
/// - Delivery receipts, files, wake-up registrations and the parts of a Burn each go on a lane used once.
///
/// They all come from the phone's one address, so the relay can tell they are one phone's. Keeping them apart only means a
/// connection by itself doesn't say so.
enum Lanes {
    /// A lane used for one thing and then let go of: a delivery receipt, a file, a wake-up registration, part of a Burn.
    static func once(_ kind: String) -> String { oncePrefix + kind + "|" + Data.random(8).hex }
    static let oncePrefix = "once|"

    /// The moment before a delivery receipt goes out. The fetch and the receipt come from the one address whenever they
    /// are sent, so a longer wait would hide nothing.
    static let receiptDelay: ClosedRange<Double> = 0.3...1.2

    /// How long a receipt waits. In the background, after a wake-up push, iOS gives Pulshade about half a minute in all;
    /// the receipt must leave inside it, so it waits only as long as what's left of that allows, `room` seconds. Nil
    /// `room` is the app in front.
    static func receiptWait(room: TimeInterval?) -> TimeInterval {
        let wanted = Double.random(in: receiptDelay)
        guard let room else { return wanted }
        return max(0.5, min(wanted, room))
    }

    /// A duplicate of a message already here is answered with a receipt (the sender may have lost the first) at most once
    /// a day for each message, and at most this many times an hour for each contact, so a contact can't send the same
    /// message over and over to find out when each of your devices is running.
    static let duplicateReceiptGap: TimeInterval = 86_400
    static let duplicateReceiptsPerHour = 20
}

/// The connection a sending lane is on. A lane keeps one only for a burst of sending: once it has been quiet for
/// `idle`, or has been in use for `maxAge`, the next send gets a fresh one (a new lane name, so new connections). The relay can then only link what one burst sent, not everything a persona has sent since unlock.
/// Memory only.
struct SendLanes {
    static let idle: TimeInterval = 90
    static let maxAge: TimeInterval = 300

    private struct Turn { var name: String; var started: Date; var last: Date; var busy: Int }
    private var turns: [String: Turn] = [:]

    /// The lane name to send on now for `base`, moving to a fresh connection when the last one is due to go. Returns the
    /// lane that was let go of, if any, so its connections can be closed. Never moves while something is being sent on it.
    mutating func current(_ base: String, now: Date = Date()) -> (name: String, retired: String?) {
        guard var turn = turns[base] else {
            let fresh = Turn(name: Self.fresh(base), started: now, last: now, busy: 0)
            turns[base] = fresh
            return (fresh.name, nil)
        }
        var retired: String?
        if turn.busy == 0, now.timeIntervalSince(turn.last) > Self.idle || now.timeIntervalSince(turn.started) > Self.maxAge {
            retired = turn.name
            turn = Turn(name: Self.fresh(base), started: now, last: now, busy: 0)
        }
        turn.last = now
        turns[base] = turn
        return (turn.name, retired)
    }

    /// A send on lane `name` started (`delta` +1) or ended (-1).
    mutating func note(_ name: String, busy delta: Int, now: Date = Date()) {
        guard let base = turns.first(where: { $0.value.name == name })?.key, var turn = turns[base] else { return }
        turn.busy = max(0, turn.busy + delta)
        turn.last = now
        turns[base] = turn
    }

    /// Lanes quiet for longer than `idle`, forgotten now so their connections can go rather than wait for the next send.
    mutating func takeIdle(now: Date = Date()) -> [String] {
        let quiet = turns.filter { $0.value.busy == 0 && now.timeIntervalSince($0.value.last) > Self.idle }
        for base in quiet.keys { turns[base] = nil }
        return quiet.values.map(\.name)
    }

    mutating func reset() { turns = [:] }

    /// Every turn gets a name never used before, so it never gets a connection an earlier turn had.
    private static func fresh(_ base: String) -> String { base + "~" + Data.random(6).hex }
}
