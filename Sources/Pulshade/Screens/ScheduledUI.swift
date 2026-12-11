import SwiftUI

/// Picking when a message goes: a few usual times, or any date and time.
struct ScheduleSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    var text: String
    var schedule: (Date) -> Void
    @State private var date = Date().addingTimeInterval(3600)

    private var soonest: Date { Date().addingTimeInterval(AppModel.scheduleSoonest) }
    private var furthest: Date { Date().addingTimeInterval(AppModel.scheduleFurthest) }

    /// Tomorrow at nine in the morning, by this phone's calendar.
    static func tomorrowMorning(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86_400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow.addingTimeInterval(9 * 3600)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Send later").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.buttonStyle(.plain).foregroundStyle(Ink.dim)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 16).frame(height: 52)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(text)
                        .font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                    HStack(spacing: 8) {
                        quick("In 1 hour") { Date().addingTimeInterval(3600) }
                        quick("Tonight 8pm", shown: Calendar.current.component(.hour, from: Date()) < 19) {
                            Calendar.current.date(bySettingHour: 20, minute: 0, second: 0, of: Date()) ?? Date()
                        }
                        quick("Tomorrow 9am") { Self.tomorrowMorning() }
                    }
                    DatePicker("Send at", selection: $date, in: soonest...furthest)
                        .font(.system(size: 15)).foregroundStyle(Ink.text)
                        .tint(theme.accent)
                        .padding(.horizontal, 12).frame(minHeight: 50)
                        .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                    Text("It stays on this iPhone until then, and goes at that time if Pulshade is open and unlocked. If it isn't, it goes the next time you open the app.")
                        .font(.system(size: 12.5)).foregroundStyle(Ink.faint)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        schedule(max(date, soonest))
                        dismiss()
                    } label: {
                        Text("Schedule").font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.onAccent)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(theme.accent, in: .rect(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
        .background(Ink.base)
    }

    @ViewBuilder private func quick(_ title: String, shown: Bool = true, _ when: @escaping () -> Date) -> some View {
        if shown {
            Button { withAnimation(.snappy) { date = when() } } label: {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                    .padding(.horizontal, 12).frame(height: 34)
                    .background(Ink.raised, in: .capsule)
                    .overlay(Capsule().strokeBorder(Ink.line))
            }
            .buttonStyle(.plain)
        }
    }
}

/// A slim line over the composer while messages are waiting to go in this chat; tapping it lists them.
struct ScheduledBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var conversation: Conversation.ID
    @State private var listing = false

    var body: some View {
        let waiting = model.scheduled(in: conversation)
        if let next = waiting.first {
            Button { listing = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "clock").font(.system(size: 13, weight: .medium)).foregroundStyle(theme.accent)
                    Text(waiting.count == 1 ? "1 scheduled message" : "\(waiting.count) scheduled messages")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                    Spacer(minLength: 8)
                    Text(ScheduledList.when(next.sendAt)).font(.system(size: 12)).foregroundStyle(Ink.faint).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                }
                .padding(.horizontal, 12).frame(height: 36)
                .background(Ink.raised, in: .rect(cornerRadius: 10, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $listing) {
                ScheduledList(conversation: conversation).presentationDetents([.medium, .large])
            }
        }
    }
}

/// The messages waiting to go in one chat: each can be sent now or taken back.
struct ScheduledList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    var conversation: Conversation.ID

    /// "Today 20:00", "Tomorrow 09:00", or the date and time.
    static func when(_ date: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today \(time)" }
        if calendar.isDateInTomorrow(date) { return "Tomorrow \(time)" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        let waiting = model.scheduled(in: conversation)
        VStack(spacing: 0) {
            ZStack {
                Text("Scheduled").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.buttonStyle(.plain).foregroundStyle(theme.accent)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 16).frame(height: 52)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(waiting) { one in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(one.text).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 14) {
                                Label(Self.when(one.sendAt), systemImage: "clock")
                                    .font(.system(size: 12.5)).foregroundStyle(one.sendAt <= Date() ? Color.orange : Ink.faint)
                                Spacer(minLength: 8)
                                Button("Send now") { model.sendScheduledNow(one.id) }
                                    .foregroundStyle(theme.accent)
                                Button("Delete") { withAnimation(.snappy) { model.cancelScheduled(one.id) } }
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                        }
                        .padding(12)
                        .background(Ink.surface, in: .rect(cornerRadius: 12, style: .continuous))
                    }
                    Text("These are kept on this iPhone only. Each goes at its time if Pulshade is open and unlocked, or the next time you open it.")
                        .font(.system(size: 12.5)).foregroundStyle(Ink.faint)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
        .background(Ink.base)
        .onChange(of: waiting.isEmpty) { _, empty in if empty { dismiss() } }
    }
}
