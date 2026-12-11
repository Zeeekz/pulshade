import SwiftUI

/// A full-height screen for picking people: a top bar with Cancel or Back on the left, the title in the middle and the
/// action on the right, and the content scrolling under it. Used for New chat and for adding people to a group or
/// channel, so both look and work the same.
struct PickerScreen<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    var title: String
    /// What the left button says and does; nil closes the screen with "Cancel".
    var back: (label: String, action: () -> Void)?
    var action: String?
    var actionEnabled = true
    var onAction: () -> Void = {}
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
                HStack {
                    Button {
                        if let back { back.action() } else { dismiss() }
                    } label: {
                        HStack(spacing: 4) {
                            if back != nil { Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold)) }
                            Text(back?.label ?? "Cancel").font(.system(size: 16))
                        }
                        .foregroundStyle(theme.accent)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    if let action {
                        Button(action: onAction) {
                            Text(action).font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(actionEnabled ? theme.accent : Ink.faint)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(!actionEnabled)
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Ink.base)
        .preferredColorScheme(Ink.scheme)
    }
}

/// How one person shows in a `ContactPickList`.
struct PickState {
    /// A short line under their name.
    var note: String?
    /// Whether they can be picked. Those who can't are greyed, with `note` saying why.
    var pickable = true
}

/// Every contact given, in name order with a letter over each run once the list is long, a search field over it, and the
/// people picked so far as removable chips. With `single`, a tap picks that one person and calls `chose`.
struct ContactPickList: View {
    @Environment(\.theme) private var theme
    var people: [Contact]
    var single = false
    @Binding var picked: Set<String>
    var state: (Contact) -> PickState = { _ in PickState() }
    var chose: (Contact) -> Void = { _ in }
    var title = "Contacts"
    @State private var search = ""

    private var sorted: [Contact] {
        people.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var shown: [Contact] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return sorted }
        return sorted.filter { $0.displayName.localizedCaseInsensitiveContains(q) || ($0.handle ?? "").localizedCaseInsensitiveContains(q) }
    }

    /// Runs of people under the first letter of their name ("#" for anything that isn't a letter).
    private var sections: [(letter: String, people: [Contact])] {
        var out: [(String, [Contact])] = []
        for person in shown {
            let first = person.displayName.first.map { String($0).uppercased() } ?? "#"
            let letter = first.first?.isLetter == true ? first : "#"
            if out.last?.0 == letter { out[out.count - 1].1.append(person) } else { out.append((letter, [person])) }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if people.count > 6 { searchField }
            if !single, !picked.isEmpty { chips }
            if shown.isEmpty {
                Text(people.isEmpty ? "No contacts yet." : "No one matches “\(search)”.")
                    .font(.system(size: 14)).foregroundStyle(Ink.faint)
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
            } else if people.count > 12 && search.isEmpty {
                ForEach(sections, id: \.letter) { section in
                    group(section.letter, section.people)
                }
            } else {
                group(title, shown)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Ink.faint)
            TextField("", text: $search, prompt: Text("Search").foregroundStyle(Ink.faint))
                .font(.system(size: 15)).foregroundStyle(Ink.text)
                .autocorrectionDisabled()
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.faint) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Ink.surface, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line))
    }

    /// Who's picked, in name order: a tap takes them off.
    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(sorted.filter { picked.contains($0.fingerprint) }) { person in
                    Button { withAnimation(.snappy(duration: 0.25)) { _ = picked.remove(person.fingerprint) } } label: {
                        HStack(spacing: 6) {
                            Avatar(image: person.avatar, seed: person.fingerprint, size: 22, showsStory: false)
                            Text(person.displayName).font(.system(size: 13)).foregroundStyle(Ink.text).lineLimit(1)
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.faint)
                        }
                        .padding(.leading, 4).padding(.trailing, 10)
                        .frame(height: 30)
                        .background(Ink.surface, in: .capsule)
                        .overlay(Capsule().strokeBorder(Ink.line))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(person.displayName)")
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func group(_ title: String, _ people: [Contact]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium)).tracking(0.4)
                .foregroundStyle(Ink.faint)
                .padding(.leading, 14)
            VStack(spacing: 0) {
                ForEach(Array(people.enumerated()), id: \.element.id) { n, person in
                    if n > 0 { RowDivider(inset: 66) }
                    row(person)
                }
            }
            .background(Ink.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
        }
    }

    private func row(_ person: Contact) -> some View {
        let s = state(person)
        let on = picked.contains(person.fingerprint)
        let subtitle = s.note ?? person.handle.map { "@\($0)" }
        return Button {
            if single { chose(person); return }
            withAnimation(.snappy(duration: 0.2)) {
                if on { picked.remove(person.fingerprint) } else { picked.insert(person.fingerprint) }
            }
        } label: {
            HStack(spacing: 12) {
                Avatar(image: person.avatar, seed: person.fingerprint, size: 40, showsStory: false)
                    .opacity(s.pickable ? 1 : 0.45)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.displayName).font(.system(size: 15))
                        .foregroundStyle(s.pickable ? Ink.text : Ink.faint).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 12))
                            .foregroundStyle(s.note != nil && s.pickable ? theme.accent.opacity(0.9) : Ink.faint).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if !single && s.pickable {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(on ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.line))
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 58)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!s.pickable)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
