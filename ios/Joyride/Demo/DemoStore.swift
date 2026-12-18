import Foundation

/// Where a recorded demo waits for Photos.
///
/// Files here are temporary by definition: they are excluded from backups, written
/// with complete file protection where the platform supports it, and removed when
/// they are superseded, deleted by hand, or older than the retention window. A demo
/// that never left this folder is never offered as a saved demo.
enum DemoStore {
    /// How long an unsaved demo may sit on disk.
    static let retention: TimeInterval = 24 * 60 * 60

    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("joyride-demos", isDirectory: true)
    }

    /// Creates the folder with the right attributes and clears anything stale.
    @discardableResult
    static func prepare(in folder: URL = directory) -> Int {
        create(folder)
        return prune(in: folder)
    }

    static func create(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
        excludeFromBackup(folder)
    }

    /// A file this app wrote: protected, and not copied to a backup.
    static func protect(_ url: URL, in folder: URL = directory) {
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                               ofItemAtPath: url.path)
        excludeFromBackup(url)
    }

    /// Deletes demo files older than the retention window. Returns how many went.
    @discardableResult
    static func prune(in folder: URL = directory, now: Date = Date()) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return 0 }
        var removed = 0
        for name in names {
            let url = folder.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date else { continue }
            if now.timeIntervalSince(modified) > retention {
                if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
            }
        }
        return removed
    }

    /// Removes every waiting demo. Used by sign out and by launch cleanup.
    @discardableResult
    static func deleteAll(in folder: URL = directory) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return 0 }
        var removed = 0
        for name in names {
            let url = folder.appendingPathComponent(name)
            if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// Only one pending demo is kept, so nothing older is ever offered as the latest.
    /// The superseded file is deleted; `nil` clears the slot.
    @discardableResult
    static func replacePending(existing: URL?, with newest: URL?) -> URL? {
        if let existing, existing != newest {
            try? FileManager.default.removeItem(at: existing)
        }
        return newest
    }

    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
