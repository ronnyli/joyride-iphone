import XCTest
@testable import Joyride

/// A keychain that can pretend to fail, and remembers what it holds.
final class FakeLoginStorage: LoginStorage {
    var items: [String: String] = [:]
    var refusesRemoval = false
    private(set) var removals = 0

    func get(_ account: String) -> String? { items[account] }

    @discardableResult func set(_ value: String, account: String) -> Bool {
        items[account] = value
        return true
    }

    func remove(_ account: String) -> Bool {
        removals += 1
        guard !refusesRemoval else { return false }
        items.removeValue(forKey: account)
        return true
    }
}

private func grant(expiresIn: TimeInterval = 3_600, refresh: String? = "refresh") -> LoginGrant {
    var object: [String: Any] = ["token_type": "bearer", "access_token": "access-\(UUID().uuidString)",
                                 "expires_in": expiresIn]
    if let refresh { object["refresh_token"] = refresh }
    let data = try! JSONSerialization.data(withJSONObject: object)
    return try! LoginGrant(data)
}

final class SignOutTests: XCTestCase {
    /// Signing out must leave nothing behind for the next launch to pick up.
    @MainActor
    func testSignOutRemovesTheGrantAndARealaunchSeesNoLogin() throws {
        let storage = FakeLoginStorage()
        let account = SkydiveAccount(storage: storage, renew: { _ in grant() })
        try account.save(grant())
        XCTAssertTrue(account.connected)
        XCTAssertEqual(storage.removals, 0)

        try account.signOut()
        XCTAssertFalse(account.connected)
        XCTAssertEqual(storage.removals, 1)
        XCTAssertNil(storage.get("skydive.login.v1"), "the stored grant is gone")

        // A relaunch builds a fresh account over the same storage.
        let relaunched = SkydiveAccount(storage: storage, renew: { _ in grant() })
        XCTAssertFalse(relaunched.connected, "no previous grant reappears")
    }

    /// A keychain that refuses must be reported, not hidden, and the account must
    /// not claim to be signed out while the grant is still readable.
    @MainActor
    func testAFailedRemovalIsReportedAndKeepsTheLoginVisible() throws {
        let storage = FakeLoginStorage()
        let account = SkydiveAccount(storage: storage, renew: { _ in grant() })
        try account.save(grant())
        storage.refusesRemoval = true

        XCTAssertThrowsError(try account.signOut()) { error in
            XCTAssertTrue(error.localizedDescription.contains("remove"))
        }
        XCTAssertTrue(account.connected, "the grant is still there")
        XCTAssertNotNil(storage.get("skydive.login.v1"))

        // Once the keychain allows it, the same action finishes the job.
        storage.refusesRemoval = false
        XCTAssertNoThrow(try account.signOut())
        XCTAssertFalse(account.connected)
    }

    /// A refresh that completes after sign out must not store a grant again.
    @MainActor
    func testARefreshFinishingAfterSignOutCannotRestoreTheLogin() async throws {
        let storage = FakeLoginStorage()
        let released = expectation(description: "refresh released")
        let finish = AsyncFlag()
        let account = SkydiveAccount(storage: storage, renew: { _ in
            released.fulfill()
            await finish.wait()
            return grant()
        })
        // Expiring grant with a refresh token: the next access() renews.
        try account.save(grant(expiresIn: 1, refresh: "refresh"))

        let renewing = Task { try await account.access() }
        await fulfillment(of: [released], timeout: 5)
        try account.signOut()
        await finish.release()

        do {
            _ = try await renewing.value
            XCTFail("a cancelled refresh must not succeed")
        } catch {
        }
        XCTAssertFalse(account.connected)
        XCTAssertNil(storage.get("skydive.login.v1"), "the late refresh did not persist")
    }
}

/// A one-shot gate a test can open.
actor AsyncFlag {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
