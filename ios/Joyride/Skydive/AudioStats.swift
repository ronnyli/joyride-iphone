import Foundation

/// The audio numbers the health file needs, kept apart from WebRTC so the rule
/// "missing is not zero" can be checked without a peer connection.
///
/// Every field is `nil` when the report does not mention it. A sender that was
/// never negotiated must not look like a sender that sent nothing: that is the
/// difference between "the microphone is broken" and "the call never had audio".
struct AudioStats: Equatable {
    /// `outbound-rtp`/audio `packetsSent`.
    var outgoing: Int?
    /// `inbound-rtp`/audio `packetsReceived` — the service's voice coming back.
    var incoming: Int?
    /// `media-source`/audio `totalSamplesDuration`: a clock that only advances
    /// while the capture device is really producing samples.
    var sourceSeconds: Double?
    /// `media-source`/audio `totalAudioEnergy`: above zero only when the
    /// microphone actually heard something.
    var sourceEnergy: Double?

    var heardSound: Bool? { sourceEnergy.map { $0 > 0 } }

    /// `entries` is `[(RTCStatistics.type, RTCStatistics.values)]`, flattened so
    /// this stays pure.
    static func read(_ entries: [(type: String, values: [String: Any])]) -> AudioStats {
        var stats = AudioStats()
        for entry in entries {
            let kind = entry.values["kind"] as? String
            switch entry.type {
            case "outbound-rtp" where kind == "audio":
                stats.outgoing = (entry.values["packetsSent"] as? NSNumber)?.intValue ?? stats.outgoing
            case "inbound-rtp" where kind == "audio":
                stats.incoming = (entry.values["packetsReceived"] as? NSNumber)?.intValue ?? stats.incoming
            case "media-source" where kind == "audio":
                stats.sourceSeconds = (entry.values["totalSamplesDuration"] as? NSNumber)?.doubleValue
                    ?? stats.sourceSeconds
                stats.sourceEnergy = (entry.values["totalAudioEnergy"] as? NSNumber)?.doubleValue
                    ?? stats.sourceEnergy
            default:
                continue
            }
        }
        return stats
    }
}
