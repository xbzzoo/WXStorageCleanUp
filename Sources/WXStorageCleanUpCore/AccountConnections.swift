import Foundation
import CryptoKit

public struct SavedAccountConnection: Codable, Sendable {
    public let accountID: String
    public let rootPath: String
    /// Written by versions before 0.3.17, which kept a plaintext snapshot per connection. Never read now.
    public let snapshotPath: String?
    public let connectedAt: Date
}

/// Scope persisted state by the real storage root AND account, never just a displayed name.
///
/// Only small files persist here (keys, digests, diagnostics). Plaintext index snapshots are
/// rebuilt from the saved keys on each connection and deleted as soon as the index is in memory.
public struct AccountConnectionStore: Sendable {
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/WeChatStorage/Connections")
    }
    /// The system's per-user temporary folder, so a snapshot left by a crash is still removed by macOS
    /// even if this app is never opened again.
    public static var defaultSnapshotDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("WeChatStorage/Snapshots")
    }
    public let directory: URL
    /// Where snapshots are built while connecting. Each one is removed once its index is loaded.
    public let snapshotDirectory: URL
    /// Where versions before 0.3.17 kept one snapshot per connection, never removed: the sibling "Snapshots" folder.
    public var legacySnapshotDirectory: URL { directory.deletingLastPathComponent().appendingPathComponent("Snapshots") }
    public init(directory: URL = AccountConnectionStore.defaultDirectory, snapshotDirectory: URL? = nil) {
        self.directory = directory
        // A store in a custom folder (tests) builds snapshots beside it, so it never touches real ones.
        self.snapshotDirectory = snapshotDirectory ?? (directory.standardizedFileURL == Self.defaultDirectory.standardizedFileURL
            ? Self.defaultSnapshotDirectory : directory.deletingLastPathComponent().appendingPathComponent("Snapshots"))
    }
    public static func namespace(root: URL, accountID: String) -> String {
        let path = (try? FileSafety.canonicalPath(root)) ?? root.standardizedFileURL.path
        let input = Data((path + "\0" + accountID).utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }
    public func accountDirectory(root: URL, accountID: String) -> URL {
        directory.appendingPathComponent(Self.namespace(root: root, accountID: accountID))
    }
    public func keyFile(root: URL, accountID: String) -> URL {
        accountDirectory(root: root, accountID: accountID).appendingPathComponent("keys.json")
    }
    /// Saved keys let a later connection rebuild the index without logging in again.
    public func hasKeys(root: URL, accountID: String) -> Bool {
        FileManager.default.fileExists(atPath: keyFile(root: root, accountID: accountID).path)
    }
    /// File content digests reused across index loads; removed with the rest of the account's folder on forget.
    public func digestCacheFile(root: URL, accountID: String) -> URL {
        accountDirectory(root: root, accountID: accountID).appendingPathComponent("digests.json")
    }
    public func save(accountID: String, root: URL) throws {
        let previous = saved(accountID: accountID, root: root)
        let folder = accountDirectory(root: root, accountID: accountID)
        try FileSafety.privateDirectory(folder)
        try FileSafety.writePrivate(SavedAccountConnection(accountID: accountID, rootPath: root.path,
            snapshotPath: nil, connectedAt: Date()), to: folder.appendingPathComponent("connection.json"))
        // A snapshot an earlier version kept for this connection is no longer used.
        if let path = previous?.snapshotPath { removeSnapshot(URL(fileURLWithPath: path)) }
    }

    /// Removes one `<UUID>/db_storage` snapshot folder in the snapshot or legacy snapshot folder; any other path is left untouched.
    public func removeSnapshot(_ snapshot: URL) {
        let snapshot = snapshot.standardizedFileURL, folder = snapshot.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard snapshot.lastPathComponent == "db_storage", UUID(uuidString: folder.lastPathComponent) != nil,
              [snapshotDirectory, legacySnapshotDirectory].contains(where: {
                  $0.standardizedFileURL.resolvingSymlinksInPath().path == parent }) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Deletes every snapshot folder, in the current and the legacy location: none is kept between uses,
    /// so any found is a leftover from an interrupted connection or from an earlier version.
    /// Folders changed within `grace` are skipped, so a snapshot still being created is never removed.
    @discardableResult
    public func pruneSnapshots(now: Date = Date(), grace: TimeInterval = 3600) -> Int {
        var removed = 0
        for folder in Set([snapshotDirectory, legacySnapshotDirectory].map { $0.standardizedFileURL }) {
            removed += Self.removeStaleFolders(in: folder, now: now, grace: grace)
        }
        return removed
    }

    /// Removes the UUID-named, non-symlink folders in `parent` not modified within `grace`, if `keep` allows.
    static func removeStaleFolders(in parent: URL, now: Date, grace: TimeInterval, keep: (URL) -> Bool = { _ in false }) -> Int {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: keys) else { return 0 }
        var removed = 0
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)), values.isDirectory == true, values.isSymbolicLink != true,
                  now.timeIntervalSince(values.contentModificationDate ?? now) > grace, !keep(entry) else { continue }
            if (try? fileManager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
    public func saved(accountID: String, root: URL) -> SavedAccountConnection? {
        let path = accountDirectory(root: root, accountID: accountID).appendingPathComponent("connection.json")
        guard let data = try? Data(contentsOf: path),
              let connection = try? JSONDecoder().decode(SavedAccountConnection.self, from: data),
              connection.accountID == accountID,
              URL(fileURLWithPath: connection.rootPath).standardizedFileURL == root.standardizedFileURL else { return nil }
        return connection
    }
    public func forget(accountID: String, root: URL) throws {
        let previous = saved(accountID: accountID, root: root)
        let folder = accountDirectory(root: root, accountID: accountID)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        if let path = previous?.snapshotPath { removeSnapshot(URL(fileURLWithPath: path)) }
    }
    public static func selectionKey(root: URL) -> String { "selectedAccount." + namespace(root: root, accountID: "") }
}
