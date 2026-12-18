import XCTest
@testable import Joyride

/// The health file is written on every call. A duplicate key in its dictionary
/// literal traps inside `JSONSerialization`, which no other test noticed, so this
/// one builds the real bytes from a fixture and reads them back.
final class HealthTests: XCTestCase {
    private var snapshot: Health.Snapshot {
        Health.Snapshot(stage: "live", closed: false,
                        frames: 11, microphonePackets: 22, audioPacketsIn: 33,
                        microphoneSeconds: 1.5, microphoneHeard: true,
                        actions: 4, failures: 1, delivered: ["tap": 3, "editor_key": 1],
                        labelsAccepted: 2, speechPlayed: 2,
                        demoFrames: 7, demoMicrophone: 8, demoPlayback: 9, demoSpoken: 10,
                        demoMarks: 5, demoMicCallbacks: 12, demoPlaybackCallbacks: 13,
                        demoSaved: true,
                        tapsDelivered: 4, tapsRefusedStale: 1, sceneFormat: "420f",
                        gestures: [["t": 3, "kind": "click", "outcome": "delivered",
                                    "scene": 0, "repeated": false, "ms": 42]])
    }

    func testTheHealthJSONContainsBothCallbackCountsExactlyOnce() throws {
        let data = try XCTUnwrap(Health.data(snapshot), "the snapshot must encode")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["demoMicCallbacks"] as? Int, 12)
        XCTAssertEqual(object["demoPlaybackCallbacks"] as? Int, 13)
        // Exact set equality: 16 mandatory fields plus the 4 optional ones this
        // fixture provides. A duplicate key is a runtime trap and a stray field is
        // a name that does not belong here.
        let expected: Set<String> = [
            "stage", "closed", "frames", "actions", "failures", "delivered",
            "labelsAccepted", "speechPlayed",
            "demoFrames", "demoMicrophone", "demoPlayback", "demoSpoken", "demoMarks",
            "demoMicCallbacks", "demoPlaybackCallbacks", "demoSaved",
            "microphonePackets", "audioPacketsIn", "microphoneSeconds", "microphoneHeard",
            "tapsDelivered", "tapsRefusedStale", "sceneFormat", "gestures",
        ]
        XCTAssertEqual(Set(object.keys), expected)
        XCTAssertEqual(object["stage"] as? String, "live")
        XCTAssertEqual(object["delivered"] as? [String: Int], ["tap": 3, "editor_key": 1])
        XCTAssertEqual(object["microphoneHeard"] as? Bool, true)
        XCTAssertEqual(object["demoSaved"] as? Bool, true)
    }

    /// Unknown stays unknown: a field that was not measured is absent, not zero.
    func testFieldsWithoutAValueAreLeftOutRatherThanZeroed() throws {
        var bare = snapshot
        bare.microphonePackets = nil
        bare.audioPacketsIn = nil
        bare.microphoneSeconds = nil
        bare.microphoneHeard = nil
        let data = try XCTUnwrap(Health.data(bare))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["microphonePackets"])
        XCTAssertNil(object["audioPacketsIn"])
        XCTAssertNil(object["microphoneSeconds"])
        XCTAssertNil(object["microphoneHeard"])
        XCTAssertEqual(object["demoMicCallbacks"] as? Int, 12, "counts are still there")
    }
}
