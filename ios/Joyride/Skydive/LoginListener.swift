import Foundation
import Network

/// A loopback listener on the OAuth client's fixed redirect port. The
/// authorization server redirects here; the first request with this attempt's
/// state and a code finishes the sign-in. Nothing is forwarded or logged.
@MainActor
final class LoginListener {
    private let server: NWListener
    private var clients: [NWConnection] = []
    private var active = true
    private var timeout: Task<Void, Never>?
    private var attempt: LoginAttempt?

    /// Fired once the port is open, with the URL to show in the browser.
    var ready: (URL) -> Void = { _ in }
    var completed: (Result<LoginGrant, Error>) -> Void = { _ in }

    init() throws {
        let parameters = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: LoginAttempt.port) else {
            throw LoginFailure("The sign-in port is unavailable.")
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        server = try NWListener(using: parameters)
    }

    func start() {
        server.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                switch state {
                case .ready:
                    guard self.attempt == nil else { return }
                    let attempt = LoginAttempt()
                    self.attempt = attempt
                    self.ready(attempt.browserURL)
                case .failed:
                    self.finish(.failure(LoginFailure("Could not open the sign-in callback on port 1455.")))
                default:
                    break
                }
            }
        }
        server.newConnectionHandler = { [weak self] client in
            MainActor.assumeIsolated {
                guard let self, self.active, self.clients.count < 8 else { client.cancel(); return }
                self.clients.append(client)
                client.start(queue: .main)
                self.read(client, Data())
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak client] in
                    if let client { self?.drop(client) }
                }
            }
        }
        server.start(queue: .main)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            if !Task.isCancelled { self?.finish(.failure(LoginFailure("Sign-in timed out. Try again."))) }
        }
    }

    private func drop(_ client: NWConnection) {
        client.cancel()
        clients.removeAll { $0 === client }
    }

    private func read(_ client: NWConnection, _ prefix: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384 - prefix.count) { [weak self] bytes, _, end, error in
            MainActor.assumeIsolated {
                guard let self, self.active, let bytes, error == nil, let attempt = self.attempt else {
                    client.cancel()
                    return
                }
                let data = prefix + bytes
                guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if end || data.count >= 16384 { self.drop(client) } else { self.read(client, data) }
                    return
                }
                let header = String(decoding: data[..<boundary.lowerBound], as: UTF8.self)
                do {
                    guard let code = try attempt.callback(header) else { self.drop(client); return }
                    self.reply(client)
                    Task { @MainActor in
                        do { self.finish(.success(try await attempt.exchange(code))) }
                        catch { self.finish(.failure(error)) }
                    }
                } catch {
                    self.reply(client)
                    self.finish(.failure(error))
                }
            }
        }
    }

    private func reply(_ client: NWConnection) {
        clients.removeAll { $0 === client }
        let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
            + "Return to Joyride.\n"
        client.send(content: Data(response.utf8), completion: .contentProcessed { _ in client.cancel() })
    }

    private func finish(_ result: Result<LoginGrant, Error>) {
        guard active else { return }
        let callback = completed
        cancel()
        callback(result)
    }

    func cancel() {
        active = false
        timeout?.cancel()
        server.cancel()
        clients.forEach { $0.cancel() }
        clients.removeAll()
        attempt = nil
    }
}
