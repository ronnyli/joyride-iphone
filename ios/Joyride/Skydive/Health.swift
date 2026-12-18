import Foundation

#if DEBUG
/// The device-check health file.
///
/// Counts, call status and the last 16 gesture events. It never contains a frame, a keystroke, a
/// coordinate, a label, a transcript, a token, an exception string or any
/// identifier — only how much happened and whether it worked. Writes are atomic
/// and file-protected, so a crash cannot leave half a report behind.
enum Health {
    static let name = "joyride-health.json"

    struct Snapshot {
        var stage: String
        var closed: Bool
        var frames: Int
        var microphonePackets: Int?
        /// Inbound audio packets: the service's own voice coming back.
        var audioPacketsIn: Int?
        /// `totalSamplesDuration` — advances only while capture really produces
        /// samples, so it distinguishes a silent room from a dead microphone.
        var microphoneSeconds: Double?
        /// `totalAudioEnergy > 0` — the microphone actually heard something.
        var microphoneHeard: Bool?
        var actions: Int
        var failures: Int
        /// Delivered commands by kind, e.g. `{"tap": 3, "editor_key": 2}`.
        var delivered: [String: Int]
        // Demo recording and spoken captions: counts and booleans only, never text.
        var labelsAccepted: Int
        var speechPlayed: Int
        var demoFrames: Int
        var demoMicrophone: Int
        var demoPlayback: Int
        var demoSpoken: Int
        var demoMarks: Int
        /// Raw WebRTC callbacks per tap: tells "never ran" from "ran and was empty".
        var demoMicCallbacks: Int
        var demoPlaybackCallbacks: Int
        var demoSaved: Bool
        /// Click guard: what the first tap did and how often a stale repeat was
        /// refused. No coordinates and no picture, only counts and ratios.
        var tapsDelivered: Int
        var tapsRefusedStale: Int
        var sceneFormat: String
        /// Bounded trail of the last 16 gestures. Relative milliseconds, a percentage of
        /// changed cells and an outcome. Never text, coordinates or an image.
        var gestures: [[String: Any]]
    }

    /// The exact JSON the file holds. Pure: no disk, no clock, no user data.
    static func data(_ snapshot: Snapshot) -> Data? {
        var payload: [String: Any] = [
            "stage": snapshot.stage,
            "closed": snapshot.closed,
            "frames": snapshot.frames,
            "actions": snapshot.actions,
            "failures": snapshot.failures,
            "delivered": snapshot.delivered,
            "labelsAccepted": snapshot.labelsAccepted,
            "speechPlayed": snapshot.speechPlayed,
            "demoFrames": snapshot.demoFrames,
            "demoMicrophone": snapshot.demoMicrophone,
            "demoPlayback": snapshot.demoPlayback,
            "demoSpoken": snapshot.demoSpoken,
            "demoMarks": snapshot.demoMarks,
            "demoMicCallbacks": snapshot.demoMicCallbacks,
            "demoPlaybackCallbacks": snapshot.demoPlaybackCallbacks,
            "demoSaved": snapshot.demoSaved,
            "tapsDelivered": snapshot.tapsDelivered,
            "tapsRefusedStale": snapshot.tapsRefusedStale,
            "sceneFormat": snapshot.sceneFormat,
            "gestures": snapshot.gestures,
        ]
        // Absent stays absent: a missing number is not a zero, and the
        // difference is the whole point of the file.
        if let packets = snapshot.microphonePackets { payload["microphonePackets"] = packets }
        if let packets = snapshot.audioPacketsIn { payload["audioPacketsIn"] = packets }
        if let seconds = snapshot.microphoneSeconds { payload["microphoneSeconds"] = seconds }
        if let heard = snapshot.microphoneHeard { payload["microphoneHeard"] = heard }
        // A duplicate key in the literal above would trap here, not at the call site:
        // this is the one place that builds the dictionary, and the test reads it.
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func write(_ snapshot: Snapshot) {
        guard let data = data(snapshot) else { return }
        let url = URL.documentsDirectory.appendingPathComponent(name)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }
}
#endif
