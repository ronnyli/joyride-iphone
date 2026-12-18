import XCTest
@testable import Joyride

/// Records what the call setup does, in order. No device, no microphone, no
/// WebRTC: the rule under test is the sequence itself.
@MainActor
final class FakeAudioSession: AudioSessionConfiguring {
    private(set) var isActive = false
    private(set) var log: [String] = []
    var failure: Error?
    /// Runs after the session is live, so a test can end the call mid-setup.
    var onActivate: (() -> Void)?
    var deactivations = 0

    func activate() throws {
        log.append("activate")
        if let failure {
            self.failure = nil
            throw failure
        }
        isActive = true
        onActivate?()
    }

    func deactivate() {
        deactivations += 1
        guard isActive else { return }
        isActive = false
        log.append("deactivate")
    }
}

final class CallSetupTests: XCTestCase {
    @MainActor
    private func prepare(_ audio: FakeAudioSession,
                         permission: Bool = true,
                         wanted: @escaping () -> Bool = { true },
                         log: @escaping (String) -> Void = { _ in }) async throws -> Bool {
        try await CallSetup.prepare(
            permission: { log("permission"); return permission },
            stillWanted: wanted,
            audio: audio) {
                log("make")
                return true
            }
    }

    /// The proven order: ask, activate, then build the peer.
    @MainActor
    func testTheAudioSessionIsLiveBeforeThePeerIsBuilt() async throws {
        let audio = FakeAudioSession()
        var order: [String] = []
        var activeWhenBuilt: Bool?
        var isActive = false
        _ = try await CallSetup.prepare(
            permission: { order.append("permission"); return true },
            stillWanted: { true },
            audio: audio) {
                order.append("make")
                activeWhenBuilt = audio.isActive
                isActive = true
                return isActive
            }
        XCTAssertEqual(order, ["permission", "make"])
        XCTAssertEqual(activeWhenBuilt, true, "the session must be live before the factory exists")
        XCTAssertTrue(audio.isActive)
    }

    @MainActor
    func testActivationHappensOnceBetweenPermissionAndBuild() async throws {
        let audio = FakeAudioSession()
        var order: [String] = []
        _ = try await prepare(audio) { order.append($0) }
        XCTAssertEqual(order, ["permission", "make"])
        XCTAssertEqual(audio.log, ["activate"], "exactly one activation, between the two")
    }

    /// Declining the prompt is a settings problem. It must keep its own words and
    /// must not be reported as an audio failure, and nothing may be built.
    @MainActor
    func testDeclinedPermissionKeepsItsOwnMessageAndBuildsNothing() async throws {
        let audio = FakeAudioSession()
        var built = false
        do {
            _ = try await CallSetup.prepare(permission: { false }, stillWanted: { true },
                                            audio: audio) { built = true; return true }
            XCTFail("a declined prompt must not proceed")
        } catch let failure as MicrophonePermissionFailure {
            XCTAssertEqual(failure.errorDescription, "Microphone access is off for Joyride.")
            XCTAssertNotEqual(failure.errorDescription, AudioSetupFailure.message,
                              "permission and audio failure are different problems")
        }
        XCTAssertFalse(built)
        XCTAssertEqual(audio.log, [], "the session is never touched without permission")
    }

    /// A session that will not start is a different, actionable message, and it
    /// still builds nothing.
    @MainActor
    func testActivationFailureIsVisibleAndBalanced() async throws {
        let audio = FakeAudioSession()
        audio.failure = AudioSetupFailure()
        var built = false
        do {
            _ = try await prepare(audio) { _ in }
            XCTFail("a failed session must not proceed")
        } catch let failure as AudioSetupFailure {
            XCTAssertEqual(failure.errorDescription,
                           "Couldn't start the microphone. Close other audio apps and try again.")
        }
        XCTAssertFalse(built)
        XCTAssertFalse(audio.isActive)
    }

    /// The prompt can be up for a long time. If the call was stopped or replaced
    /// while it was, the answer must not switch the microphone on for the next
    /// person to ask.
    @MainActor
    func testAPromptAnsweredAfterTheCallEndedTouchesNothing() async throws {
        let audio = FakeAudioSession()
        var built = false
        do {
            _ = try await CallSetup.prepare(permission: { true }, stillWanted: { false },
                                            audio: audio) { built = true; return true }
            XCTFail("a cancelled call must not proceed")
        } catch is CallCancelled {
        }
        XCTAssertFalse(built)
        XCTAssertEqual(audio.log, [], "no activation for a call nobody is waiting for")
    }

    /// Cancelled after activation: the session is released again, so the next call
    /// starts from a clean state.
    @MainActor
    func testCancellationAfterActivationReleasesTheSession() async throws {
        let audio = FakeAudioSession()
        var wanted = true
        var built = false
        // The stop lands while the session is coming up, not after it is ready.
        audio.onActivate = { wanted = false }
        do {
            _ = try await CallSetup.prepare(permission: { true },
                                            stillWanted: { wanted },
                                            audio: audio) { built = true; return true }
            XCTFail("a cancelled call must not build a peer")
        } catch is CallCancelled {
        }
        XCTAssertFalse(built)
        XCTAssertEqual(audio.log, ["activate", "deactivate"])
        XCTAssertFalse(audio.isActive)
        XCTAssertEqual(audio.deactivations, 1)
    }
}

final class AudioStatsTests: XCTestCase {
    private func entry(_ type: String, _ values: [String: Any]) -> (type: String, values: [String: Any]) {
        (type, values)
    }

    /// The distinction that decided the last diagnosis: nothing negotiated is
    /// `nil`, nothing sent is `0`.
    func testAnAbsentSenderIsNotAZero() {
        let stats = AudioStats.read([])
        XCTAssertNil(stats.outgoing)
        XCTAssertNil(stats.incoming)
        XCTAssertNil(stats.sourceSeconds)
        XCTAssertNil(stats.sourceEnergy)
        XCTAssertNil(stats.heardSound, "no energy reading means unknown, not silent")
    }

    func testAZeroSenderReportsZero() {
        let stats = AudioStats.read([
            entry("outbound-rtp", ["kind": "audio", "packetsSent": NSNumber(value: 0)]),
        ])
        XCTAssertEqual(stats.outgoing, 0)
    }

    func testIncomingAndCaptureHealthAreReadFromTheirOwnStreams() {
        let stats = AudioStats.read([
            entry("outbound-rtp", ["kind": "audio", "packetsSent": NSNumber(value: 812)]),
            entry("inbound-rtp", ["kind": "audio", "packetsReceived": NSNumber(value: 44)]),
            entry("media-source", ["kind": "audio", "totalSamplesDuration": NSNumber(value: 12.5),
                                   "totalAudioEnergy": NSNumber(value: 0.0031)]),
        ])
        XCTAssertEqual(stats.outgoing, 812)
        XCTAssertEqual(stats.incoming, 44)
        XCTAssertEqual(stats.sourceSeconds, 12.5)
        XCTAssertEqual(stats.heardSound, true)
    }

    func testAVideoSenderIsNotMistakenForTheMicrophone() {
        let stats = AudioStats.read([
            entry("outbound-rtp", ["kind": "video", "packetsSent": NSNumber(value: 900)]),
            entry("media-source", ["kind": "video", "totalSamplesDuration": NSNumber(value: 9.0)]),
        ])
        XCTAssertNil(stats.outgoing)
        XCTAssertNil(stats.sourceSeconds)
    }

    /// Silence is a real reading, and it is not the same as a missing one.
    func testSilenceIsZeroEnergyNotUnknown() {
        let stats = AudioStats.read([
            entry("media-source", ["kind": "audio", "totalSamplesDuration": NSNumber(value: 0),
                                   "totalAudioEnergy": NSNumber(value: 0)]),
        ])
        XCTAssertEqual(stats.sourceSeconds, 0)
        XCTAssertEqual(stats.heardSound, false)
    }
}
