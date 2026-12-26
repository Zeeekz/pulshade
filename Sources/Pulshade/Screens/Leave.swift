import SwiftUI

/// The Burn tab. A slider picks Lock, Detach or Burn, and holding the
/// ring for the time chosen in Privacy & Security does it, so none can happen by a stray tap. Detach wipes this device once the hold completes
/// (after a few seconds at most spent telling contacts to clear their chats); Burn deletes the account everywhere.
/// Below, Burn persona and the full Burn sheet (what Burn deletes, and burning only this device) still ask for BURN.
struct LeaveView: View {
    @Environment(AppModel.self) private var model
    @State private var mode: LeaveMode = .lock
    @State private var burning = false
    @State private var burningPersona = false

    init(mode: LeaveMode = .lock) { _mode = State(initialValue: mode) }

    var body: some View {
        ScrollView {
            LeaveBody(mode: $mode, burning: $burning, burningPersona: $burningPersona)
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .sheet(isPresented: $burning) { BurnSheet() }
        .sheet(isPresented: $burningPersona) {
            if let id = model.activePersona { PersonaBurnSheet(persona: id) }
        }
    }

}

/// Everything on the Burn tab, outside its scroll view.
struct LeaveBody: View {
    @Environment(AppModel.self) private var model
    @Binding var mode: LeaveMode
    @Binding var burning: Bool
    @Binding var burningPersona: Bool
    @State private var burnWorking = false
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 28) {
            Text("Burn").font(.system(size: 18, weight: .bold)).foregroundStyle(Ink.text)
                .frame(maxWidth: .infinity).frame(height: 52)
            LeaveModeSlider(mode: $mode)
            HoldRing(mode: mode, duration: mode.hold(in: model.data.security), busy: model.detaching || burnWorking) { perform(mode) }
                .padding(.top, 20)
            VStack(spacing: 12) {
                if let problem {
                    Text(problem).font(.system(size: 15, weight: .medium)).foregroundStyle(.red)
                }
                Text(branded: detail(mode))
                    .font(.system(size: 16)).foregroundStyle(Ink.dim)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: mode)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320)
            // Room for the longest of the three, so the rows below stay put as the slider moves.
            .frame(minHeight: 100, alignment: .top)
            VStack(spacing: 0) {
                if model.activePersona != nil {
                    Button { burningPersona = true } label: { MenuLine(symbol: "person.crop.circle.badge.xmark", title: "Burn this persona") }
                        .buttonStyle(.plain)
                    RowDivider(inset: 56)
                }
                Button { burning = true } label: { MenuLine(symbol: "list.bullet", title: "What Burn deletes") }
                    .buttonStyle(.plain)
                    .accessibilityHint("Also burns only this phone")
            }
            .background(Ink.surface, in: .rect(cornerRadius: 14))
        }
    }

    private func perform(_ mode: LeaveMode) {
        problem = nil
        switch mode {
        case .lock: model.lock()
        case .detach: Task { await model.detachNow() }
        case .burn:
            burnWorking = true
            Task {
                do {
                    try await model.burn(thisDeviceOnly: false)
                } catch AppModel.LeaveError.burnNotSaved {
                    problem = "Your chats are erased, but the rest of the erase couldn't be set up, so your account is still here. Hold to burn again."
                } catch {
                    problem = "Burn didn't go through, so nothing was erased. Try again."
                }
                burnWorking = false
            }
        }
    }

    /// What the chosen action does here, in one or two short lines.
    private func detail(_ mode: LeaveMode) -> String {
        switch mode {
        case .lock:
            return "Closes PULSHADE and clears it from memory. Your passcode opens it again."
        case .detach:
            return model.data.security.keepBackup
                ? "Wipes this phone. Your recovery code brings back contacts and groups, not chats."
                : "Wipes this phone. Backups are off, so nothing comes back."
        case .burn:
            return "Deletes your account everywhere, for good: chats for both sides, contacts, usernames and backup. Your recovery code won't bring it back."
                // Erasing doesn't wait for the yes everything else does (`Connection.erasing`).
                + (model.asksBeforeConnecting ? " This connects straight to the server." : "")
        }
    }
}

enum LeaveMode: CaseIterable {
    case lock, detach, burn

    var title: String {
        switch self { case .lock: "Lock"; case .detach: "Detach"; case .burn: "Burn" }
    }
    var symbol: String {
        switch self { case .lock: "lock.fill"; case .detach: "person.crop.circle.badge.minus"; case .burn: "flame.fill" }
    }
    var verb: String {
        switch self { case .lock: "lock"; case .detach: "detach"; case .burn: "burn" }
    }
    var working: String {
        switch self { case .lock: "Locking"; case .detach: "Detaching"; case .burn: "Burning" }
    }
    /// How long the ring is held for this action, and the range it can be set to.
    func hold(in s: SecuritySettings) -> Double {
        switch self { case .lock: s.lockHold; case .detach: s.detachHold; case .burn: s.burnHold }
    }
    var holdRange: ClosedRange<Double> { self == .lock ? SecuritySettings.lockHoldRange : SecuritySettings.leaveHoldRange }
    func setHold(_ value: Double, in s: inout SecuritySettings) {
        let v = SecuritySettings.clamp(value, to: holdRange)
        switch self { case .lock: s.lockHold = v; case .detach: s.detachHold = v; case .burn: s.burnHold = v }
    }
    func tint(_ accent: Color) -> Color {
        switch self { case .lock: accent; case .detach: .orange; case .burn: .red }
    }
}

/// Lock, Detach or Burn, as a three-stop slider: drag the knob or tap a stop.
private struct LeaveModeSlider: View {
    @Binding var mode: LeaveMode
    @State private var drag: CGFloat?

    private static let modes = LeaveMode.allCases

    var body: some View {
        GeometryReader { geo in
            let seg = (geo.size.width - 8) / CGFloat(Self.modes.count)
            let index = CGFloat(Self.modes.firstIndex(of: mode) ?? 0)
            let x = min(max(index * seg + (drag ?? 0), 0), seg * CGFloat(Self.modes.count - 1))
            let nearest = Self.modes[min(max(Int((x / seg).rounded()), 0), Self.modes.count - 1)]
            ZStack(alignment: .leading) {
                Capsule().fill(Ink.surface)
                Capsule()
                    .fill(Ink.hover)
                    .frame(width: seg)
                    .padding(.vertical, 4)
                    .offset(x: x + 4)
                HStack(spacing: 0) {
                    ForEach(Self.modes, id: \.self) { m in
                        Text(m.title)
                            .font(.system(size: 16, weight: nearest == m ? .semibold : .regular))
                            .foregroundStyle(nearest == m ? Ink.text : Ink.dim)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(.rect)
                            .onTapGesture { withAnimation(.snappy) { mode = m } }
                    }
                }
                .padding(.horizontal, 4)
            }
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { drag = $0.translation.width }
                    .onEnded { _ in withAnimation(.snappy) { mode = nearest; drag = nil } }
            )
        }
        .frame(height: 48)
        .frame(maxWidth: 360)
        .keepsSidewaysDrags("burn.mode")
        .sensoryFeedback(.selection, trigger: mode)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Action")
        .accessibilityValue(mode.title)
        .accessibilityAdjustableAction { direction in
            let i = Self.modes.firstIndex(of: mode) ?? 0
            let next = direction == .increment ? min(i + 1, Self.modes.count - 1) : max(i - 1, 0)
            withAnimation(.snappy) { mode = Self.modes[next] }
        }
    }
}

/// The big ring: press and hold and it fills, counting down; let go early and it drains back.
private struct HoldRing: View {
    @Environment(\.theme) private var theme
    var mode: LeaveMode
    var duration: Double
    var busy: Bool
    var action: () -> Void

    @State private var progress: Double = 0
    @State private var holding = false
    @State private var ticker: Task<Void, Never>?
    @State private var fired = 0

    private var tint: Color { mode.tint(theme.accent) }
    private var secondsLeft: Int { Int((duration * (1 - progress)).rounded(.up)) }
    private var instant: Bool { duration <= 0 }

    var body: some View {
        ZStack {
            Circle().stroke(Ink.raised, lineWidth: 6).frame(width: 216, height: 216)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 216, height: 216)
            VStack(spacing: 8) {
                if busy {
                    ProgressView().controlSize(.large).tint(tint)
                    Text(mode.working).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.dim)
                } else if holding {
                    Text("\(secondsLeft)")
                        .font(.system(size: 52, weight: .bold, design: .rounded)).foregroundStyle(tint)
                        .contentTransition(.numericText(countsDown: true))
                        .animation(.snappy, value: secondsLeft)
                    Text("Keep holding").font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.dim)
                } else {
                    Image(systemName: mode.symbol)
                        .font(.system(size: 46)).foregroundStyle(tint)
                        .contentTransition(.symbolEffect(.replace))
                    Text(instant ? "Tap to \(mode.verb)" : "Hold to \(mode.verb)")
                        .font(.system(size: 19, weight: .semibold)).foregroundStyle(Ink.text)
                        .padding(.top, 4)
                }
            }
        }
        .frame(width: 230, height: 230)
        .contentShape(.circle)
        .keepsSidewaysDrags("burn.ring")
        .onLongPressGesture(minimumDuration: .infinity, maximumDistance: 60, perform: {}) { pressing in
            pressing ? start() : stop()
        }
        .disabled(busy)
        .sensoryFeedback(.impact(weight: .medium), trigger: holding ? secondsLeft : 0) { _, new in holding && new > 0 }
        .sensoryFeedback(.success, trigger: fired)
        .onChange(of: mode) { stop() }
        .onChange(of: duration) { stop() }
        .onDisappear { stop() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hold to \(mode.verb)")
        .accessibilityHint(instant ? "Tap to \(mode.verb) at once." : "Touch and hold for \(holdLabel(duration)).")
        .accessibilityAddTraits(.isButton)
    }

    private func start() {
        guard !busy, ticker == nil else { return }
        if instant {
            fired += 1
            action()
            return
        }
        holding = true
        let began = Date.now
        let duration = duration
        ticker = Task { @MainActor in
            while !Task.isCancelled {
                let p = min(Date.now.timeIntervalSince(began) / duration, 1)
                progress = p
                if p >= 1 {
                    ticker = nil
                    holding = false
                    fired += 1
                    action()
                    withAnimation(.easeOut(duration: 0.4)) { progress = 0 }
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func stop() {
        ticker?.cancel()
        ticker = nil
        holding = false
        withAnimation(.spring(duration: 0.45)) { progress = 0 }
    }
}

/// "Instant", "1 second", "2.5 seconds".
func holdLabel(_ seconds: Double) -> String {
    if seconds <= 0 { return "Instant" }
    let n = seconds.formatted(.number.precision(.fractionLength(0...1)))
    return seconds == 1 ? "1 second" : "\(n) seconds"
}

/// Sets how long the ring is held for the chosen action: a row of times in half seconds, saved as soon as one is tapped.
struct HoldTimeControl: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var mode: LeaveMode

    private var steps: [Double] {
        stride(from: mode.holdRange.lowerBound, through: mode.holdRange.upperBound, by: 0.5).map { $0 }
    }

    var body: some View {
        let current = mode.hold(in: model.data.security)
        let tint = mode.tint(theme.accent)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "timer").font(.system(size: 12, weight: .semibold))
                Text("\(mode.title) hold time").font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(Ink.dim)
            HStack(spacing: 4) {
                ForEach(steps, id: \.self) { step in
                    let chosen = step == current
                    Button {
                        withAnimation(.snappy) { model.updateSecurity { mode.setHold(step, in: &$0) } }
                    } label: {
                        Text(short(step))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(chosen ? (mode == .lock ? Ink.onAccent : Color.white) : Ink.dim)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(chosen ? AnyShapeStyle(tint) : AnyShapeStyle(Ink.raised), in: .rect(cornerRadius: 9))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(holdLabel(step))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 360)
        .sensoryFeedback(.selection, trigger: current)
    }

    private func short(_ seconds: Double) -> String { shortHold(seconds) }
}

/// "Now", "0.5s", "2s".
func shortHold(_ seconds: Double) -> String {
    seconds <= 0 ? "Now" : seconds.formatted(.number.precision(.fractionLength(0...1))) + "s"
}

/// Burn: the account is gone everywhere, as if it never existed. Typing BURN makes sure it's meant.
struct BurnSheet: View {
    @Environment(AppModel.self) private var model
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        SheetBody(width: 460) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(symbol: "flame.fill", title: "Burn")
                Text("This deletes your account everywhere. It can't be undone, and the recovery code won't bring it back.")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                BurnPoints()
                if model.asksBeforeConnecting {
                    Text("Burning connects this iPhone straight to the server, which sees its IP address.")
                        .font(.system(size: 14)).foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                BurnConfirmField(confirm: $confirm)
                if let problem {
                    ProblemText(problem)
                }
                BurnButton(working: working, enabled: confirm == "BURN", action: { burn() })
                Text("Burn erases this phone and the server. Detach keeps your encrypted backup on the server for 180 days.")
                    .font(.system(size: 13)).foregroundStyle(Ink.dim)
                    .fixedSize(horizontal: false, vertical: true)
                Text(BurnSheet.leftBehind)
                    .font(.system(size: 13)).foregroundStyle(Ink.dim)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Burn this device only") { burn(deviceOnly: true) }
                    .disabled(working || confirm != "BURN")
            }
        }
    }

    /// What Burn can't take with it on an iPhone: Apple's wake-up token belongs to this copy of the app, not the account.
    static let pushTokenNote = "A new account made in this copy of Pulshade gets the same notification address from Apple, which the server could match to this one. To start completely fresh, delete Pulshade and install it again."

    /// What a Burn leaves on this device until the server side is done, said plainly (see docs/burn-order.md).
    static let leftBehind = "Until the server confirms (up to 30 days if it can't be reached), this iPhone keeps an encrypted list of what's still to erase. Someone who examines the device in that time can tell an account was burned here, but sees no names or messages."

    private func burn(deviceOnly: Bool = false) {
        working = true
        problem = nil
        Task {
            do {
                try await model.burn(thisDeviceOnly: deviceOnly)
            } catch AppModel.LeaveError.burnNotSaved {
                problem = "Your chats are erased, but the rest of the erase couldn't be set up, so your account is still here. Try Burn again."
            } catch {
                problem = "Burn didn't go through, so nothing was erased. Try again."
            }
            working = false
        }
    }
}

/// Burns one persona for good, like Burn does the whole account, leaving everything else alone.
struct PersonaBurnSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var persona: UUID
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?

    private var name: String { model.activeProfile.displayName }

    var body: some View {
        SheetBody(width: 460) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(symbol: "flame.fill", title: "Burn \(name)")
                Text("This deletes the persona \(name) everywhere. It can't be undone.")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    BurnPoint(symbol: "bubble.left.and.bubble.right", text: "Its chats are deleted for both sides. Groups it owns are deleted for everyone; it leaves the rest.")
                    BurnPoint(symbol: "person.crop.circle.badge.xmark", text: "Its contacts forget it, along with its messages, stories and requests.")
                    BurnPoint(symbol: "at", text: "Its usernames can't be claimed for 3 months, and the server forgets they were its.")
                }
                BurnConfirmField(confirm: $confirm)
                if let problem {
                    ProblemText(problem)
                }
                BurnButton(working: working, enabled: confirm == "BURN", action: burn)
            }
        }
    }

    private func burn() {
        working = true
        problem = nil
        Task {
            do {
                try await model.burnPersona(persona)
                dismiss()
            } catch {
                problem = "Can't connect right now, so nothing was burned. Check your internet and try again."
            }
            working = false
        }
    }
}

/// The lock screen's flame: Burn or Detach without the passcode, using the recovery code instead.
struct LockedLeaveSheet: View {
    @Environment(AppModel.self) private var model
    @State private var burning = false
    @State private var code = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?

    /// Someone who used Tor in an older build is asked before this connects to anything.
    @State private var asking = Connection.asksFirst
    @State private var agreed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if asking {
            ConnectionNotice(agree: { agreed = true; withAnimation(.smooth) { asking = false } },
                             later: { dismiss() })
                .background(Ink.base)
                .preferredColorScheme(Ink.scheme)
        } else {
            choices
        }
    }

    private var choices: some View {
        SheetBody(width: 460) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(symbol: "flame.fill", title: "Burn or detach")
                VStack(spacing: 8) {
                    LeaveChoice(title: "Detach", detail: "This device lets go of the account. Your recovery code brings back your profile, contacts and groups for 180 days.",
                                chosen: !burning) { burning = false }
                    LeaveChoice(title: "Burn", detail: "The account is deleted everywhere.",
                                chosen: burning) { burning = true }
                }
                Text("Without the passcode, your recovery code proves it's yours.")
                    .font(.system(size: 14)).foregroundStyle(Ink.dim)
                    .fixedSize(horizontal: false, vertical: true)
                RecoveryCodeField(code: $code)
                if burning {
                    BurnPoints()
                    BurnConfirmField(confirm: $confirm)
                }
                if let problem {
                    ProblemText(problem)
                }
                if burning {
                    BurnButton(working: working, enabled: confirm == "BURN" && !code.isEmpty, action: leave)
                } else {
                    Button(action: leave) { WorkingLabel(title: "Detach", working: working) }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(working || code.isEmpty)
                }
            }
        }
    }

    private func leave() {
        working = true
        problem = nil
        Task {
            do {
                try await model.leaveFromLock(burning: burning, recoveryCode: code, agreed: agreed)
            } catch AppModel.LeaveError.wrongRecoveryCode {
                problem = "That isn't the recovery code for the account on this iPhone. Check each word and try again."
            } catch AppModel.LeaveError.burnNotSaved {
                problem = "Your chats are erased, but the rest of the erase couldn't be set up, so your account is still here. Try Burn again."
            } catch AppModel.LeaveError.backupNotRemoved {
                problem = "Your saved backup couldn't be removed, so nothing was burned. Check your internet and try again."
            } catch {
                problem = "Can't connect right now. Check your internet and try again."
            }
            working = false
        }
    }
}

// MARK: Pieces

private struct LeaveChoice: View {
    @Environment(\.theme) private var theme
    var title: String
    var detail: String
    var chosen: Bool
    var choose: () -> Void

    var body: some View {
        Button { withAnimation(.snappy) { choose() } } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(chosen ? theme.accent : Ink.faint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Ink.text)
                    Text(detail).font(.system(size: 13)).foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Ink.raised, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(chosen ? theme.accent.opacity(0.6) : Ink.line))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct RecoveryCodeField: View {
    @Binding var code: String

    var body: some View {
        TextField("", text: $code, prompt: Text("Recovery code").foregroundStyle(Ink.faint), axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 14, design: .monospaced))
            .foregroundStyle(Ink.text)
            #if os(iOS)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            #endif
            .lineLimit(2...4)
            .padding(14)
            .background(Ink.raised, in: .rect(cornerRadius: 12))
    }
}

private struct BurnPoints: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            BurnPoint(symbol: "bubble.left.and.bubble.right", text: "Every chat is deleted for both sides. Groups you own are deleted for everyone; you leave the rest.")
            BurnPoint(symbol: "person.crop.circle.badge.xmark", text: "Your contacts forget you, along with your messages, stories and requests.")
            BurnPoint(symbol: "at", text: "Your usernames can't be claimed for 3 months, and the server forgets they were yours.")
            BurnPoint(symbol: "server.rack", text: "The server keeps nothing: no backup, no waiting messages.")
            BurnPoint(symbol: "iphone.gen3", text: "This iPhone is wiped and keeps no trace of it.")
            #if os(iOS)
            BurnPoint(symbol: "bell.slash", text: BurnSheet.pushTokenNote)
            #endif
        }
    }
}

private struct BurnPoint: View {
    var symbol: String
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Ink.dim).frame(width: 20)
            Text(text).font(.system(size: 13)).foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct BurnConfirmField: View {
    @Binding var confirm: String

    var body: some View {
        TextField("", text: $confirm, prompt: Text("Type BURN to confirm").foregroundStyle(Ink.faint))
            .textFieldStyle(LargeFieldStyle())
            #if os(iOS)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            #endif
    }
}

private struct BurnButton: View {
    var working: Bool
    var enabled: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if working { ProgressView().controlSize(.small).tint(.white) } else { Label("Burn", systemImage: "flame.fill") }
            }
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Color.red.opacity(enabled ? 0.9 : 0.35), in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(working || !enabled)
    }
}
