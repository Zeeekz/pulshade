import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// The Links and wallets part of Edit profile: each one a row (tap to change it, the bin to remove it), then a way to
/// add a link or a wallet. Nothing invalid is ever saved.
struct ProfileLinksEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var linkDraft: LinkDraft?
    @State private var pending: Pending?

    private static let maxCustom = 6
    private var links: [ProfileLink] { model.activeProfile.links ?? [] }
    private var used: Set<ProfileLinkKind> { Set(links.map(\.kind)) }

    private func free(wallets: Bool) -> [ProfileLinkKind] {
        (wallets ? ProfileLinkKind.wallets : ProfileLinkKind.links).filter {
            $0 == .custom ? links.filter { $0.kind == .custom }.count < Self.maxCustom : !used.contains($0)
        }
    }

    var body: some View {
        VStack(spacing: 22) {
            PageHero(title: "Links", text: "Your website, socials and wallets, shown as icons under your bio.") { BrandFan() }
            if !links.isEmpty {
                SettingsGroup("Your links") {
                    ForEach(Array(links.enumerated()), id: \.element.id) { i, link in
                        if i > 0 { RowDivider(inset: 62) }
                        linkRow(link)
                    }
                }
            }
            VStack(spacing: 10) {
                if !free(wallets: false).isEmpty {
                    ChoiceCard(title: "Add a link", subtitle: "Website, X, Instagram and more",
                               action: { linkDraft = LinkDraft(wallets: false) }) {
                        HeroIcon(symbol: "link", color: .hex(0x30B0C7), size: 44)
                    }
                }
                if !free(wallets: true).isEmpty {
                    ChoiceCard(title: "Add a wallet", subtitle: "Bitcoin, Monero and more",
                               action: { linkDraft = LinkDraft(wallets: true) }) {
                        HeroIcon(symbol: "wallet.bifold.fill", color: .hex(0xF7931A), size: 44)
                    }
                }
            }
        }
        .confirms($pending)
        .sheet(item: $linkDraft) { draft in
            AddLinkSheet(draft: draft, choices: free(wallets: draft.wallets)) { link in
                storeLinks { list in
                    if let old = draft.existing { list.removeAll { $0.id == old.id } }
                    if link.kind != .custom { list.removeAll { $0.kind == link.kind } }
                    list.removeAll { $0.id == link.id }
                    list.append(link)
                }
            }
        }
    }

    private func linkRow(_ link: ProfileLink) -> some View {
        pinRow(title: link.kind == .custom ? (link.label ?? "Link") : link.kind.title,
               subtitle: link.subtitle, mono: link.kind.isWallet,
               edit: { linkDraft = LinkDraft(wallets: link.kind.isWallet, kind: link.kind, existing: link) },
               remove: {
                   pending = Pending(title: "Remove this \(link.kind.isWallet ? "wallet" : "link") from your profile?", confirm: "Remove") {
                       storeLinks { list in list.removeAll { $0.id == link.id } }
                   }
               }) {
            BrandTile(kind: link.kind, size: 36)
        }
    }

    private func pinRow<Icon: View>(title: String, subtitle: String, mono: Bool, edit: @escaping () -> Void,
                                    remove: @escaping () -> Void, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 14) {
            Button(action: edit) {
                HStack(spacing: 14) {
                    icon()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 12.5, design: mono ? .monospaced : .default))
                            .foregroundStyle(Ink.faint).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Button(action: remove) {
                Image(systemName: "trash").font(.system(size: 14)).foregroundStyle(Ink.faint).frame(width: 40, height: 40).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 54)
    }

    private func storeLinks(_ change: (inout [ProfileLink]) -> Void) {
        model.updateProfile { profile in
            var list = ProfileLink.cleaned(profile.links)
            change(&list)
            let order = Dictionary(uniqueKeysWithValues: ProfileLinkKind.allCases.enumerated().map { ($1, $0) })
            list.sort { (order[$0.kind] ?? 0, $0.label ?? "") < (order[$1.kind] ?? 0, $1.label ?? "") }
            profile.links = list.isEmpty ? nil : list
        }
    }

}

/// The Notes part of Edit profile: each note a row (tap to change it, the bin to delete it), then New note.
/// A note can be public, locked with a password, or sent only to friends you choose.
struct ProfileNotesEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var noteDraft: NoteDraft?
    @State private var pending: Pending?

    struct NoteDraft: Identifiable {
        var existing: ProfileNote?
        var id: String { existing?.id ?? "new" }
    }

    private var notes: [ProfileNote] { model.activeProfile.notes ?? [] }

    var body: some View {
        VStack(spacing: 22) {
            PageHero(title: "Notes", text: "Longer posts pinned to your profile. You choose who can read each one.") {
                HeroIcon(symbol: "doc.text.fill", color: .hex(0xFF9F0A))
            }
            if notes.isEmpty {
                SettingsGroup {
                    FeatureRow(symbol: "globe", color: .hex(0x30D158), title: "Public", text: "Anyone who sees your profile")
                    RowDivider(inset: 64)
                    FeatureRow(symbol: "lock.fill", color: .hex(0xFF9F0A), title: "Locked", text: "Opens with a password you share")
                    RowDivider(inset: 64)
                    FeatureRow(symbol: "person.2.fill", color: .hex(0x3D8BFF), title: "Friends only", text: "Just the friends you pick")
                }
            } else {
                SettingsGroup("Your notes", footer: "\(notes.count) of \(ProfileNote.maxCount)") {
                    ForEach(Array(notes.enumerated()), id: \.element.id) { i, note in
                        if i > 0 { RowDivider(inset: 62) }
                        noteRow(note)
                    }
                }
            }
            if notes.count < ProfileNote.maxCount {
                Button { noteDraft = NoteDraft() } label: { Label("New note", systemImage: "square.and.pencil") }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .confirms($pending)
        .sheet(item: $noteDraft) { draft in
            NoteEditSheet(existing: draft.existing) { saved in
                storeNotes { list in
                    if let i = list.firstIndex(where: { $0.id == saved.id }) { list[i] = saved } else { list.append(saved) }
                }
            }
        }
    }

    private func noteRow(_ note: ProfileNote) -> some View {
        pinRow(title: note.title, subtitle: note.subtitle, mono: false,
               edit: { noteDraft = NoteDraft(existing: note) },
               remove: {
                   pending = Pending(title: "Delete the note “\(note.title)”?", message: "It's removed from your profile and can't be brought back.",
                                     confirm: "Delete") {
                       storeNotes { list in list.removeAll { $0.id == note.id } }
                   }
               }) {
            Image(systemName: note.isLocked ? "lock.fill" : note.isRestricted ? "person.2.fill" : "doc.text.fill")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
                .frame(width: 36, height: 36)
                .background(Ink.base, in: .rect(cornerRadius: 10, style: .continuous))
        }
    }

    private func pinRow<Icon: View>(title: String, subtitle: String, mono: Bool, edit: @escaping () -> Void,
                                    remove: @escaping () -> Void, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 14) {
            Button(action: edit) {
                HStack(spacing: 14) {
                    icon()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 12.5, design: mono ? .monospaced : .default))
                            .foregroundStyle(Ink.faint).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Button(action: remove) {
                Image(systemName: "trash").font(.system(size: 14)).foregroundStyle(Ink.faint).frame(width: 40, height: 40).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 54)
    }

    private func storeNotes(_ change: (inout [ProfileNote]) -> Void) {
        model.updateProfile { profile in
            var list = ProfileNote.cleaned(profile.notes, keepAudience: true)
            change(&list)
            profile.notes = list.isEmpty ? nil : list
        }
    }
}

/// An add button at the foot of an editor list, sharing the row with its neighbour.
private struct PinAddButton: View {
    @Environment(\.theme) private var theme
    var title: String
    var symbol: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.accent)
                .frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
