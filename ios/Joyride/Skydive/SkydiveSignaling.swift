import Foundation

/// The computer profile this client declares. It is deliberately the same shape
/// the reference client sends, with `platform:"macos"` because the service
/// selects its Skydive abilities from that field. Anything the iPhone cannot do
/// is absent from `drawing` and `previews`, so the peer never asks. No symbolic
/// hotkeys are advertised: the iPhone client does not offer any.
enum SkydiveProfile {
    static func body(sdp: String) -> [String: Any] {
        let computer: [String: Any] = [
            "platform": "macos",
            "reasoning_effort": "low",
            "command_extensions": ["hangup"],
            "timing": ["sleep_mode": "relative", "client_monotonic": true,
                       "client_action_freshness": true],
            "keyboard": ["keys": [], "symbolic_hotkeys": [] as [String]],
            "drawing": ["supported": []],
            "previews": [],
        ]
        return [
            "session": ["type": "skydive", "computer": computer, "input": []],
            "transport": ["type": "webrtc", "dcid": 0, "sdp": sdp],
        ]
    }
}

struct SkydiveAnswer {
    let id: String
    let sdp: String
}

enum SignalingFailure: LocalizedError {
    case refused(Int)
    case malformed

    var errorDescription: String? {
        switch self {
        case let .refused(status):
            return [401, 403].contains(status)
                ? "Skydive refused this account (HTTP \(status))."
                : "Skydive is unavailable (HTTP \(status))."
        case .malformed:
            return "Skydive sent a malformed answer."
        }
    }

    var accessDenied: Bool {
        if case let .refused(status) = self { return status == 401 || status == 403 }
        return false
    }
}

/// One POST of the local offer. No cookies, no cache, no redirects: the answer is
/// the only thing this call is allowed to carry back.
enum SkydiveSignaling {
    static func answer(sdp: String, token: String, timeout: TimeInterval = 20) async throws -> SkydiveAnswer {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/realtime/sd")!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Joyride/0.1 (iPhone)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: SkydiveProfile.body(sdp: sdp))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SignalingFailure.malformed }
        guard http.statusCode == 201 else {
            // One path for every refusal. 401 and 403 keep their own wording inside
            // SignalingFailure, which is what the sign-in screen reacts to.
            throw SignalingFailure.refused(http.statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let transport = json["transport"] as? [String: Any],
              let answer = transport["sdp"] as? String, !answer.isEmpty,
              let session = json["session"] as? [String: Any],
              let id = session["id"] as? String, !id.isEmpty else { throw SignalingFailure.malformed }
        return SkydiveAnswer(id: id, sdp: answer)
    }
}
