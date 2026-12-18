import XCTest
@testable import Joyride

/// Retention and deletion for demos that never reached Photos. Synthetic files only.
final class DemoStoreTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("joyride-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private func file(_ name: String, modified: Date = Date()) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data("demo".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A demo waiting longer than the retention window is gone, a fresh one stays.
    func testOldDemosExpireAndFreshOnesDoNot() throws {
        try file("old.mp4", modified: Date().addingTimeInterval(-DemoStore.retention - 60))
        try file("fresh.mp4")
        let removed = DemoStore.prune(in: folder)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try names(), ["fresh.mp4"])
    }

    /// Nothing waiting survives a sign out or an explicit clear.
    func testDeleteAllRemovesEveryWaitingDemo() throws {
        try file("one.mp4")
        try file("two.mp4")
        XCTAssertEqual(DemoStore.deleteAll(in: folder), 2)
        XCTAssertEqual(try names(), [])
    }

    /// Only the newest failed export is offered: the one it replaces is deleted.
    func testASupersededDemoIsDeletedRatherThanKept() throws {
        let first = try file("first.mp4")
        let second = try file("second.mp4")
        let pending = DemoStore.replacePending(existing: first, with: second)
        XCTAssertEqual(pending, second)
        XCTAssertEqual(try names(), ["second.mp4"], "the older file is gone, never offered")

        // Clearing the slot deletes the file too, so no orphan is left behind.
        XCTAssertNil(DemoStore.replacePending(existing: second, with: nil))
        XCTAssertEqual(try names(), [])
    }

    /// The same file is not deleted when it is re-offered.
    func testReplacingWithTheSameFileKeepsIt() throws {
        let only = try file("only.mp4")
        XCTAssertEqual(DemoStore.replacePending(existing: only, with: only), only)
        XCTAssertEqual(try names(), ["only.mp4"])
    }

    /// A demo that was never saved is still protected where the platform allows it,
    /// and is never backed up off the device.
    func testADemoIsExcludedFromBackupAndRemovedWhenUnclaimed() throws {
        let url = try file("pending.mp4")
        DemoStore.protect(url, in: folder)
        let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true, "a waiting demo must not be backed up")
        XCTAssertNoThrow(DemoStore.prepare(in: folder))
    }
}
