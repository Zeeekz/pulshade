import SwiftUI

/// The slim bar under a chat's header while it has pinned messages: one of them at a time, newest first. A tap goes
/// to that message and moves the bar on to the pin before it.
struct PinnedBar: View {
    @Environment(\.theme) private var theme
    /// A line describing the pinned message shown.
    var snippet: String
    /// Which pin this is, counting from 1 for the newest, and how many there are.
    var position: Int
    var count: Int
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(width: 18)
                Text(snippet.isEmpty ? "Message" : snippet)
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if count > 1 {
                    Text("\(position) of \(count)")
                        .font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle(Ink.faint)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(Ink.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 1 ? "Pinned message \(position) of \(count): \(snippet)" : "Pinned message: \(snippet)")
        .accessibilityHint("Shows the message")
        .accessibilityAddTraits(.isButton)
    }
}

/// A poll inside a message bubble. Until you answer, each option is a row to tap (or to tick, with a Vote button,
/// when several answers are allowed). Once you have, each row shows its share of the people who answered and a tick
/// on yours. Only counts are shown, never who chose what.
struct PollBody: View {
    @Environment(\.theme) private var theme
    var card: PollCard
    /// How many people chose each option, and how many answered at all.
    var tally: [Int]
    var voters: Int
    /// What you chose; empty until you answer.
    var chosen: [Int]
    /// Drawn on one of your own bubbles, which is the accent colour.
    var mine: Bool
    /// Whether an answer can be given here at all (not in a group you have left, say).
    var canVote = true
    /// A quiet line under the poll, such as whose app has to update before they can answer.
    var note: String?
    /// Sends your answer; nothing chosen takes it back.
    var vote: ([Int]) -> Void = { _ in }
    /// What is ticked so far, when several answers are allowed and Vote hasn't been pressed.
    @State private var ticked: Set<Int> = []

    static let width: CGFloat = 256

    private var strong: Color { mine ? Ink.onAccent.opacity(0.92) : Ink.text }
    private var soft: Color { mine ? Ink.onAccent.opacity(0.66) : Ink.dim }
    private var track: Color { mine ? Ink.onAccent.opacity(0.16) : Ink.text.opacity(0.09) }
    private var fill: Color { mine ? Ink.onAccent.opacity(0.82) : theme.accent }
    private var showsResults: Bool { !chosen.isEmpty || !canVote }

    /// The share of the people who answered that chose an option, as a whole percentage.
    static func percent(_ count: Int, of voters: Int) -> Int {
        voters > 0 ? Int((Double(count) / Double(voters) * 100).rounded()) : 0
    }

    static func votesLine(_ voters: Int) -> String {
        switch voters {
        case 0: "No votes yet"
        case 1: "1 vote"
        default: "\(voters) votes"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(card.question)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(strong)
                    .fixedSize(horizontal: false, vertical: true)
                Text(card.multiple ? "Poll · Several answers" : "Poll")
                    .font(.system(size: 12))
                    .foregroundStyle(soft)
            }
            VStack(alignment: .leading, spacing: showsResults ? 9 : 2) {
                ForEach(card.options.indices, id: \.self) { n in
                    if showsResults { result(n) } else { choice(n) }
                }
            }
            if !showsResults, card.multiple {
                // Until something is ticked the button is a pale outline of itself, with words that can still be read.
                let ready = !ticked.isEmpty
                let fill = mine ? Ink.onAccent.opacity(0.92) : theme.accent
                Button { vote(ticked.sorted()) } label: {
                    Text("Vote")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ready ? (mine ? theme.accent : Ink.onAccent) : soft)
                        .frame(maxWidth: .infinity).frame(height: 34)
                        .background(fill.opacity(ready ? 1 : 0.16), in: .rect(cornerRadius: 9, style: .continuous))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .allowsHitTesting(ready)
                .accessibilityHint(ready ? "" : "Choose an answer first")
            }
            HStack(spacing: 8) {
                Text(Self.votesLine(voters))
                    .font(.system(size: 12))
                    .foregroundStyle(soft)
                Spacer(minLength: 8)
                if !chosen.isEmpty, canVote {
                    Button("Take back vote") {
                        ticked = []
                        vote([])
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.92) : theme.accent)
                }
            }
            if let note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(soft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: Self.width, alignment: .leading)
    }

    /// One option before you answer: a tap votes for it, or ticks it when several are allowed.
    private func choice(_ n: Int) -> some View {
        let on = ticked.contains(n)
        return Button {
            if card.multiple {
                if on { ticked.remove(n) } else { ticked.insert(n) }
            } else {
                vote([n])
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: card.multiple ? (on ? "checkmark.square.fill" : "square") : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(on ? fill : soft)
                    .frame(width: 22)
                Text(card.options[n])
                    .font(.system(size: 15))
                    .foregroundStyle(strong)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 7)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(card.options[n])
        .accessibilityValue(card.multiple ? (on ? "Ticked" : "Not ticked") : "")
        .accessibilityHint(card.multiple ? "Ticks this answer" : "Votes for this answer")
    }

    /// One option once the results show: its share, a tick if it is yours, and a bar as long as its share.
    private func result(_ n: Int) -> some View {
        let count = tally.indices.contains(n) ? tally[n] : 0
        let percent = Self.percent(count, of: voters)
        let isMine = chosen.contains(n)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(percent)%")
                .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .foregroundStyle(strong)
                .frame(width: 40, alignment: .trailing)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(card.options[n])
                        .font(.system(size: 15))
                        .foregroundStyle(strong)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if isMine {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(fill)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(track)
                        Capsule().fill(fill).frame(width: max(percent > 0 ? 4 : 0, geo.size.width * CGFloat(percent) / 100))
                    }
                }
                .frame(height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(card.options[n]), \(percent) percent\(isMine ? ", your answer" : "")")
    }
}

/// Making a poll: a question, the answers, and whether several may be chosen.
struct PollComposer: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    /// Sends it. False if it couldn't go, and the sheet stays.
    var send: (_ question: String, _ options: [String], _ multiple: Bool) -> Bool
    @State private var question = ""
    @State private var rows = [Row(), Row()]
    @State private var multiple = false
    /// The question (`Self.questionField`) or an answer's row.
    @FocusState private var focus: UUID?

    /// One answer being typed. Rows go by who they are, not where they stand, so taking one away leaves the rest be.
    struct Row: Identifiable {
        let id = UUID()
        var text = ""
    }

    private static let questionField = UUID()
    private var options: [String] { rows.map(\.text) }
    private var card: PollCard? { PollCard.make(question: question, options: options, multiple: multiple) }

    /// Why it can't be sent yet, said only once there is something to say it about.
    private var problem: String? {
        let filled = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if question.count > PollCard.maxQuestion { return "The question can be up to \(PollCard.maxQuestion) characters." }
        if filled.contains(where: { $0.count > PollCard.maxOption }) { return "An answer can be up to \(PollCard.maxOption) characters." }
        if filled.count >= 2, card == nil, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Two answers are the same."
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("New poll").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.buttonStyle(.plain).foregroundStyle(Ink.dim)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 16).frame(height: 52)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        title("Question")
                        TextField("", text: $question, prompt: Text("Ask something").foregroundStyle(Ink.faint), axis: .vertical)
                            .textFieldStyle(.plain)
                            .font(.system(size: 15)).foregroundStyle(Ink.text)
                            .lineLimit(1...4)
                            .focused($focus, equals: Self.questionField)
                            .padding(.horizontal, 12).padding(.vertical, 12)
                            .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        title("Answers")
                        VStack(spacing: 0) {
                            ForEach($rows) { $row in
                                let n = rows.firstIndex { $0.id == row.id } ?? 0
                                HStack(spacing: 8) {
                                    TextField("", text: $row.text, prompt: Text("Answer \(n + 1)").foregroundStyle(Ink.faint))
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 15)).foregroundStyle(Ink.text)
                                        .focused($focus, equals: row.id)
                                        .submitLabel(.next)
                                        .onSubmit { next(after: row.id) }
                                    if rows.count > PollCard.minOptions {
                                        Button { remove(row.id) } label: { Image(systemName: "minus.circle") }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 16)).foregroundStyle(Ink.faint)
                                            .accessibilityLabel("Remove answer \(n + 1)")
                                    }
                                }
                                .padding(.horizontal, 12).frame(minHeight: 46)
                                .overlay(alignment: .bottom) {
                                    if n < rows.count - 1 || rows.count < PollCard.maxOptions {
                                        Rectangle().fill(Ink.line).frame(height: 1).padding(.leading, 12)
                                    }
                                }
                            }
                            if rows.count < PollCard.maxOptions {
                                Button {
                                    add()
                                } label: {
                                    Label("Add an answer", systemImage: "plus")
                                        .font(.system(size: 15)).foregroundStyle(theme.accent)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12).frame(minHeight: 46)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                        Text(options.count < PollCard.maxOptions ? "Up to \(PollCard.maxOptions) answers." : "That is the most answers a poll can have.")
                            .font(.system(size: 12.5)).foregroundStyle(Ink.faint)
                    }
                    Toggle(isOn: $multiple) {
                        Text("Allow several answers").font(.system(size: 15)).foregroundStyle(Ink.text)
                    }
                    .tint(theme.accent)
                    .padding(.horizontal, 12).frame(minHeight: 50)
                    .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                    Text("The chat shows only how many chose each answer. Votes travel like messages, so the app of everyone in the chat does receive who chose what.")
                        .font(.system(size: 12.5)).foregroundStyle(Ink.faint)
                        .fixedSize(horizontal: false, vertical: true)
                    if let problem {
                        Text(problem).font(.system(size: 12.5)).foregroundStyle(Ink.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        if send(question, options, multiple) { dismiss() }
                    } label: {
                        Text("Send poll").font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.onAccent)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(theme.accent, in: .rect(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(card == nil)
                    .opacity(card == nil ? 0.4 : 1)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
        .background(Ink.base)
        .onAppear { focus = Self.questionField }
    }

    private func title(_ words: String) -> some View {
        Text(words).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Ink.dim).padding(.horizontal, 4)
    }

    private func add() {
        let row = Row()
        rows.append(row)
        focus = row.id
    }

    private func next(after id: UUID) {
        guard let n = rows.firstIndex(where: { $0.id == id }) else { return }
        if n + 1 < rows.count {
            focus = rows[n + 1].id
        } else if rows.count < PollCard.maxOptions, !rows[n].text.trimmingCharacters(in: .whitespaces).isEmpty {
            add()
        }
    }

    private func remove(_ id: UUID) {
        guard rows.count > PollCard.minOptions else { return }
        focus = nil
        rows.removeAll { $0.id == id }
    }
}
