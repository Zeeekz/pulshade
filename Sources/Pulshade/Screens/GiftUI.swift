import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// A gift of a collectible in a chat: its picture, name and number, the giver's words, and how far it got.
struct GiftBubble: View {
    @Environment(AppModel.self) private var model
    var message: Message
    var mine: Bool
    @State private var confirmTakeBack = false

    private var card: GiftCard { message.gift! }
    private var record: GiftRecord? { model.gift(message.id) }
    private var busy: Bool { model.giftsOpening.contains(message.id) }
    /// Still there to open. A friend's also opens by itself, hours later at most (`Gift.autoOpenDelay`), so it can be
    /// tapped meanwhile.
    private var opensOnTap: Bool { !mine && card.state == .waiting && record?.isOpen == true && !busy }
    private var canTakeBack: Bool { mine && card.state == .waiting && record?.isOpen == true && !busy }

    private var status: String {
        switch card.state {
        case .opened: return mine ? "Opened" : "In your collection"
        case .gone: return "No longer available"
        case .takenBack: return "Taken back"
        case .waiting:
            if mine { return busy ? "Taking back…" : record?.sendAt != nil ? "Sending soon" : "Not opened yet" }
            if busy { return "Opening…" }
            return record?.isOpen == true ? "Tap to open" : "No longer available"
        }
    }

    var body: some View {
        let item = model.collectibleList?.item(card.item)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let item {
                    CollectibleArt(item: item, size: 64, animated: false)
                } else {
                    Image(systemName: "gift").font(.system(size: 28)).frame(width: 64, height: 64)
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.8) : Ink.dim)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item?.name ?? "Collectible")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.92) : Ink.text)
                        .lineLimit(1)
                    Text(item.map { "#\(card.serial) of \($0.run)" } ?? "#\(card.serial)")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.65) : Ink.dim)
                    Text(status)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.8) : Ink.dim)
                }
                Spacer(minLength: 0)
            }
            if let note = card.note {
                Text(note)
                    .font(.system(size: 14))
                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.92) : Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if canTakeBack {
                Button("Take back") { confirmTakeBack = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.92) : Ink.text)
            }
        }
        .frame(minWidth: 220, maxWidth: 280, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onTapGesture {
            guard opensOnTap else { return }
            Haptics.tick()
            Task { await model.openGift(message.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Gift, \(item?.name ?? "collectible") number \(card.serial), \(status)")
        .accessibilityAddTraits(opensOnTap ? .isButton : [])
        .confirmationDialog("Take this gift back?", isPresented: $confirmTakeBack, titleVisibility: .visible) {
            Button("Take back") { Task { await model.takeBackGift(message.id) } }
        }
    }
}

/// Choosing who gets a collectible, with a few words if you like.
struct GiftSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    var copy: Collectible
    /// Called once the gift is on its way.
    var sent: () -> Void
    @State private var picked: String?
    @State private var note = ""
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        let friends = model.giftableContacts
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if friends.isEmpty {
                    Text("None of your friends can receive gifts yet. They need the latest Pulshade.")
                        .font(.system(size: 14)).foregroundStyle(Ink.dim)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    Text("It reaches them within a few minutes and is theirs once they open it. Until then you can take it back.")
                        .font(.system(size: 13)).foregroundStyle(Ink.faint)
                    VStack(spacing: 0) {
                        ForEach(friends) { friend in
                            Button { picked = friend.fingerprint } label: {
                                HStack(spacing: 12) {
                                    Avatar(image: friend.avatar, seed: friend.fingerprint, size: 36, showsStory: false)
                                    Text(friend.displayName).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
                                    Spacer()
                                    if picked == friend.fingerprint {
                                        Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(picked == friend.fingerprint ? .isSelected : [])
                        }
                    }
                    .background(Ink.surface, in: .rect(cornerRadius: 14, style: .continuous))
                    TextField("Add a note", text: $note)
                        .autocorrectionDisabled()
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .padding(12)
                        .background(Ink.surface, in: .rect(cornerRadius: 14, style: .continuous))
                        .onChange(of: note) { _, new in
                            if new.count > GiftCard.maxNote { note = String(new.prefix(GiftCard.maxNote)) }
                        }
                    if let failure { Text(failure).font(.system(size: 12)).foregroundStyle(.red) }
                }
            }
            .padding(16)
        }
        .background(Ink.base)
        .navigationTitle("Gift")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Send") { send() }.disabled(picked == nil || working)
            }
        }
    }

    private func send() {
        guard let picked, !working else { return }
        working = true
        failure = nil
        Task {
            let result = await model.give(copy, to: picked, note: note)
            working = false
            switch result {
            case .sent:
                dismiss()
                sent()
            case let .failed(why):
                failure = why
            }
        }
    }
}
