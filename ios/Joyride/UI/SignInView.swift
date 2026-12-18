import SafariServices
import SwiftUI

/// Direct ChatGPT sign-in: the loopback listener supplies the exact redirect the
/// OAuth client is registered for, and the browser page is the familiar one.
struct SignInView: View {
    @ObservedObject var account: SkydiveAccount
    @Environment(\.dismiss) private var dismiss

    @State private var browser: URL?
    @State private var status = "Opening the local callback on port 1455…"
    @State private var listener: LoginListener?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "person.badge.key").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Sign in with ChatGPT").font(.title3.weight(.semibold))
                Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if browser == nil, listener != nil {
                    ProgressView()
                }
                Spacer()
            }
            .padding(28)
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel") { close() } } }
            .sheet(item: $browser) { url in
                Browser(url: url) { close() }
                    .ignoresSafeArea()
            }
        }
        .onAppear(perform: begin)
        .onDisappear { listener?.cancel(); listener = nil }
    }

    private func begin() {
        guard listener == nil else { return }
        do {
            let listener = try LoginListener()
            self.listener = listener
            listener.ready = { url in
                status = "Finish signing in, then come back to Joyride."
                browser = url
            }
            listener.completed = { result in
                switch result {
                case let .success(grant):
                    do {
                        try account.save(grant)
                        close()
                    } catch {
                        status = error.localizedDescription
                        browser = nil
                    }
                case let .failure(error):
                    status = error.localizedDescription
                    browser = nil
                }
            }
            listener.start()
        } catch {
            status = error.localizedDescription
        }
    }

    private func close() {
        listener?.cancel()
        listener = nil
        browser = nil
        dismiss()
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

private struct Browser: UIViewControllerRepresentable {
    let url: URL
    let close: () -> Void

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let safari = SFSafariViewController(url: url)
        safari.delegate = context.coordinator
        safari.dismissButtonStyle = .cancel
        return safari
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(close: close) }

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let close: () -> Void
        init(close: @escaping () -> Void) { self.close = close }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { close() }
    }
}
