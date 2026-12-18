import SwiftUI

/// The whole app is one screen and one main action.
///
/// Sign in, Start, talk, End. The Joy pointer from the upstream icon is the hero,
/// because a voice agent with no text to show still has to look like itself.
struct RootView: View {
    @StateObject private var session = JoyrideSession()

    var body: some View {
        // A child view is what makes the nested observable objects refresh: a
        // `@StateObject` alone only republishes JoyrideSession itself, so the
        // hands and the account used to freeze at their first values.
        Screen(session: session, account: session.account, hands: session.hands)
    }
}

private struct Screen: View {
    @ObservedObject var session: JoyrideSession
    @ObservedObject var account: SkydiveAccount
    @ObservedObject var hands: HandsBridge

    @State private var signingIn = false
    @State private var confirmingSignOut = false
    @FocusState private var typing: Bool

    private static let joyBlue = Color(red: 0.125, green: 0.427, blue: 0.953)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Spacer(minLength: 8)
                if session.phase.isLive, session.recording == .on {
                    HStack(spacing: 6) {
                        Circle().fill(.red).frame(width: 8, height: 8)
                        Text("Recording demo").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.red.opacity(0.25), in: Capsule())
                    .padding(.top, 6)
                }
                hero
                if let label = session.label, session.phase.isLive { caption(label) }
                Spacer(minLength: 8)
                conversation
                Spacer(minLength: 8)
                composer
                action
                accountRow
                demoRow
                footer
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            ink
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $signingIn) { SignInView(account: account) }
        .onAppear { hands.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            hands.recover()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            hands.recover()
        }
        .onChange(of: hands.connected) { _, connected in
            if connected { session.boardBecameReady() }
        }
    }

    // MARK: - top

    private var header: some View {
        HStack(spacing: 8) {
            Text("Joyride")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            Spacer()
        }
        .padding(.top, 4)
    }

    // MARK: - centre

    private var hero: some View {
        VStack(spacing: 14) {
            Image("JoyPointer")
                .resizable()
                .scaledToFit()
                .frame(width: heroSize, height: heroSize)
                .shadow(color: Self.joyBlue.opacity(0.45), radius: 28)
                .accessibilityHidden(true)

            Text(headline)
                .font(.system(size: heroSize > 80 ? 30 : 24, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .animation(.easeInOut(duration: 0.2), value: session.phase)

            Text(subhead)
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.25), value: session.phase)
        .animation(.easeInOut(duration: 0.25), value: account.connected)
    }

    private var heroSize: CGFloat {
        if session.phase.isLive { return 72 }
        return account.connected ? 116 : 104
    }

    private var headline: String {
        switch session.phase {
        // Live can start before the first frame arrives, so the headline never
        // claims the screen is already visible. The subhead carries the help.
        case .live: return "I'm listening."
        case let .working(step): return step
        case .failed: return "That did not work."
        case .idle: return account.connected ? "Hi, I'm Joy." : "Hi, I'm Joy."
        }
    }

    private var subhead: String {
        switch session.phase {
        case .live:
            return hands.connected
                ? "Share this screen and say what to do. I'll tap and type for you."
                : "Connect Joyride Hands to let me tap, swipe and type."
        case let .working(step):
            return step == "Starting the session"
                ? "Approve screen sharing when the system asks."
                : "This takes a few seconds."
        case let .failed(reason):
            return reason
        case .idle:
            if !account.connected {
                return "Sign in with ChatGPT, then let me use this phone."
            }
            return "Tap Start, then say what you want done."
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .multilineTextAlignment(.center)
            .padding(.top, 10)
    }

    // MARK: - conversation

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(session.lines) { line in
                        Text(line.text)
                            .font(.system(size: 14))
                            .foregroundStyle(line.fromPerson ? .white : .white.opacity(0.6))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(line.fromPerson ? 0.1 : 0.05),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .id(line.id)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: session.lines.count) {
                if let last = session.lines.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .frame(maxHeight: session.lines.isEmpty ? 0 : 180)
    }

    @ViewBuilder
    private var composer: some View {
        if session.phase.isLive {
            HStack(spacing: 8) {
                TextField("Type instead", text: $session.typed)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .focused($typing)
                    .submitLabel(.send)
                    .onSubmit { session.send() }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.09), in: Capsule())
                Button { session.send() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(canSend ? Self.joyBlue : Color.white.opacity(0.25))
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .padding(.bottom, 10)
        }
    }

    private var canSend: Bool {
        !session.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - the one action

    private var action: some View {
        Button(action: primary) {
            Text(primaryTitle)
                .font(.system(size: 18, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(primaryFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(primaryInk)
        }
        .buttonStyle(.plain)
        .disabled(primaryDisabled)
        .animation(.easeInOut(duration: 0.2), value: session.phase)
        .animation(.easeInOut(duration: 0.2), value: account.connected)
    }

    private var primaryTitle: String {
        if !account.connected { return "Sign in with ChatGPT" }
        switch session.phase {
        case .live: return "End"
        case .working: return "Cancel"
        case .idle, .failed: return "Start"
        }
    }

    private var primaryFill: Color {
        if !account.connected { return .white }
        switch session.phase {
        case .live: return .white
        case .working: return Color.white.opacity(0.14)
        case .idle, .failed: return Self.joyBlue
        }
    }

    private var primaryInk: Color {
        if !account.connected { return .black }
        switch session.phase {
        case .live: return .black
        case .working: return .white
        case .idle, .failed: return .white
        }
    }

    private var primaryDisabled: Bool { session.recording == .saving }

    private func primary() {
        signingIn = false
        if !account.connected {
            signingIn = true
            return
        }
        if session.phase.isLive || session.phase.isBusy {
            session.stop()
        } else {
            session.start()
        }
    }

    /// Off by default, and honest about what it is doing.
    private var demoRow: some View {
        VStack(spacing: 6) {
            Button {
                Task { await session.setRecordDemos(!session.recordDemos) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: session.recordDemos ? "record.circle.fill" : "record.circle")
                        .foregroundStyle(session.recordDemos ? .red : .white.opacity(0.5))
                    Text(session.recordDemos ? "Recording demos is on" : "Record demo videos")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(session.recordDemos ? 1 : 0.6))
                    Spacer()
                    Text(session.recordDemos ? "On" : "Off")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(session.recordDemos ? .red : .white.opacity(0.35))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(session.phase.isLive || session.phase.isBusy || session.recording == .saving)
            if let file = session.demoFile {
                HStack(spacing: 8) {
                    ShareLink(item: file) {
                        Text("Share the demo")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color.white.opacity(0.12), in: Capsule())
                    }
                    Button {
                        session.deleteDemo()
                    } label: {
                        Text("Delete")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color.white.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete the unsaved demo")
                }
            }
            Text(demoDetail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
                .multilineTextAlignment(.center)
        }
        .padding(.top, 10)
    }

    private var demoDetail: String {
        switch session.recording {
        case .off:
            return session.recordDemos
                ? "Save the shared screen and voices to Photos."
                : "Off. Save the shared screen and voices to Photos."
        case .needsPermission:
            return "Allow adding to Photos in Settings to keep demos."
        case .on:
            return "Save the shared screen and voices to Photos."
        case .saving:
            return "Saving the demo to Photos…"
        case .saved:
            return "Saved to Photos."
        case let .failed(reason):
            return reason
        }
    }

    // MARK: - bottom

    /// The one place Joyride Hands is reported: a green dot and Ready when it is
    /// connected, and what to do about it when it is not.
    /// Only while idle: signing out during a call would have to end it first, and
    /// the main button already does that.
    @ViewBuilder
    private var accountRow: some View {
        if account.connected, !session.phase.isLive, !session.phase.isBusy, session.recording != .saving {
            Button {
                confirmingSignOut = true
            } label: {
                Text("Sign out")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)
            .confirmationDialog("Sign out of Joyride?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { Task { await session.signOut() } }
            } message: {
                Text("This removes the saved login and unsaved demos from Joyride. Videos in Photos are kept.")
            }
            .accessibilityLabel("Sign out and remove the saved ChatGPT login")
            .padding(.top, 8)
        }
        if let note = session.signOutNote {
            Text(note)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)
                .padding(.top, 4)
        }
    }

    private var footer: some View {
        VStack(spacing: 4) {
            if hands.connected {
                HStack(spacing: 7) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text("Ready")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.green)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Joyride Hands connected. Joyride can tap, swipe and type on this phone.")
            } else {
                Text(troubleLine)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    /// Disconnected: the status already says what is missing, so it is not
    /// repeated here.
    private var troubleLine: String { hands.status }

    // MARK: - agent ink

    private var ink: some View {
        Canvas { context, size in
            let target = CGSize(width: CGFloat(session.picture.width),
                                height: CGFloat(session.picture.height))
            guard target.width > 0, target.height > 0 else { return }
            let scale = min(size.width / target.width, size.height / target.height)
            for stroke in session.ink {
                var path = Path()
                var index = 0
                while index + 1 < stroke.points.count {
                    let point = CGPoint(x: CGFloat(stroke.points[index]) * scale,
                                        y: CGFloat(stroke.points[index + 1]) * scale)
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    index += 2
                }
                context.stroke(path, with: .color(stroke.color == "white" ? .white : .blue),
                               lineWidth: max(1, stroke.width * scale))
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}
