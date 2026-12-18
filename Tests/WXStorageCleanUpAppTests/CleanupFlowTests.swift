import XCTest
@testable import WXStorageCleanUpApp
import WXStorageCleanUpCore

@MainActor final class CleanupFlowTests: XCTestCase {
    private func waitUntilIdle(_ model: AppModel) async throws {
        let deadline = Date().addingTimeInterval(10)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.errorMessage)
    }
    func testLoadingBlocksPanelAndClipboardActions() {
        let model = AppModel()
        model.busy = true
        model.pickRoot()
        model.exportAnalysis()
        model.openConnectionGuide()
        model.copyConnectionDiagnostics()
        XCTAssertTrue(model.busy)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.plan)
    }

    func testScanPresentsConnectionAfterAnalysisAndDoesNotReopenWhenConnected() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ScanConnectionFlow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.create(parent: temporary)
        let model = AppModel(cleanup: CleanupService(journalDirectory: temporary.appendingPathComponent("journal")))
        model.scan(demo.root, demo: false)
        XCTAssertFalse(model.showingConnection)
        try await waitUntilIdle(model)
        XCTAssertNotNil(model.analysis)
        XCTAssertTrue(model.showingConnection)
        XCTAssertTrue(model.notice?.contains("请先连接聊天") == true)
        XCTAssertEqual(model.page, .overview)

        let inventory = try XCTUnwrap(model.inventory)
        let account = try XCTUnwrap(inventory.accounts.first)
        model.indexes[account.id] = try IndexReader.load(snapshot: demo.snapshot, account: account, inventory: inventory)
        model.showingConnection = false
        model.refresh()
        try await waitUntilIdle(model)
        XCTAssertFalse(model.showingConnection)
        XCTAssertNotNil(model.indexes[account.id])
    }

    func testScanWithNoAccountsDoesNotPresentConnection() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("EmptyScanFlow-" + UUID().uuidString)
        let root = temporary.appendingPathComponent("Data")
        try FileSafety.privateDirectory(root)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let model = AppModel(cleanup: CleanupService(journalDirectory: temporary.appendingPathComponent("journal")))
        model.scan(root, demo: false)
        try await waitUntilIdle(model)
        XCTAssertTrue(model.inventory?.accounts.isEmpty == true)
        XCTAssertFalse(model.showingConnection)
    }

    func testSavedConnectionWaitsForWeChatToQuitOrPromptsWithoutKeys() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("SavedScanFlow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.create(parent: temporary)
        let store = AccountConnectionStore(directory: temporary.appendingPathComponent("connections"))
        try store.save(accountID: demo.accountID, root: demo.root)
        for hasKeys in [false, true] {
            let keys = store.keyFile(root: demo.root, accountID: demo.accountID)
            if hasKeys { try Data("{}".utf8).write(to: keys) }
            // WeChat is running, so a saved connection is never refreshed automatically: WeChat is not quit for it.
            let model = AppModel(cleanup: CleanupService(journalDirectory: temporary.appendingPathComponent("journal")),
                                 connectionStore: store, weChatIsRunning: { true })
            model.scan(demo.root, demo: false)
            try await waitUntilIdle(model)
            XCTAssertNil(model.indexes[demo.accountID])
            XCTAssertTrue(model.showingConnection)
            XCTAssertEqual(model.connectionStatus[demo.accountID], hasKeys ? "需刷新连接" : nil)
            if hasKeys { XCTAssertTrue(model.status.contains("无需重新登录")) }
        }
    }

    func testCleanThenSelectAnotherChatAndCleanAgain() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("CleanupFlowTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.create(parent: temporary, includeUnassigned: true)
        let service = CleanupService(journalDirectory: temporary.appendingPathComponent("journal"))
        let model = AppModel(cleanup: service)
        model.scan(demo.root, demo: true)
        try await waitUntilIdle(model)
        let inventory = try XCTUnwrap(model.inventory)
        let index = try IndexReader.load(snapshot: demo.snapshot, account: inventory.accounts[0], inventory: inventory)
        model.indexes = [index.accountID: index]
        model.analysis = Analysis(inventory: inventory, indexes: [index])
        model.page = .chats
        let chats = ["wxid_demo_mia", "filehelper"]
        let trash = temporary.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        for internalID in chats {
            model.selectedConversation = try XCTUnwrap(model.analysis?.conversations.first { $0.conversation.internalID == internalID }?.id)
            XCTAssertTrue(model.canCleanCurrentConversation)
            let scannedAt = model.inventory?.scannedAt
            model.previewCurrentConversation()
            try await waitUntilIdle(model)
            XCTAssertFalse(try XCTUnwrap(model.plan).candidates.isEmpty)
            model.executePlan(trash: { source in
                let target = trash.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: source, to: target); return target
            })
            try await waitUntilIdle(model)
            XCTAssertEqual(model.inventory?.scannedAt, scannedAt)
            XCTAssertEqual(model.page, .chats)
            XCTAssertNotNil(model.currentConversation)
            XCTAssertTrue(model.checkedUnassigned.isEmpty)
            XCTAssertNil(model.plan)
            XCTAssertEqual(model.cleanupCompletion?.trashedCount, model.records.first?.trashedCount)
            XCTAssertTrue(model.cleanupCompletionMessage.contains("清空废纸篓"))
            let name = try XCTUnwrap(model.analysis?.conversations.first { $0.conversation.internalID == internalID }?.conversation.name)
            XCTAssertTrue(model.cleanupCompletionMessage.contains("在「\(name)」的聊天信息中清空聊天记录"))
            model.cleanupCompletion = nil
        }
        XCTAssertEqual(model.records.count, 2)
        model.selectedConversation = model.analysis?.conversations.first { $0.conversation.internalID == "wxid_demo_mia" }?.id
        XCTAssertNil(model.currentConversation)
        XCTAssertFalse(model.canCleanCurrentConversation)
    }
    func testUnassignedCleanupRefreshAndRestoreKeepsCurrentPage() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("UnassignedFlowTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.create(parent: temporary, includeUnassigned: true)
        let service = CleanupService(journalDirectory: temporary.appendingPathComponent("journal"))
        let model = AppModel(cleanup: service)
        model.scan(demo.root, demo: true)
        try await waitUntilIdle(model)
        let inventory = try XCTUnwrap(model.inventory)
        let index = try IndexReader.load(snapshot: demo.snapshot, account: inventory.accounts[0], inventory: inventory)
        model.indexes = [index.accountID: index]
        model.analysis = Analysis(inventory: inventory, indexes: [index])
        model.page = .unassigned
        let initialCount = model.accountUnassigned.count
        let file = try XCTUnwrap(model.visibleUnassigned.first { $0.identity.links > 1 })
        model.checkedUnassigned = [file.id]
        model.previewUnassigned()
        try await waitUntilIdle(model)
        let trash = temporary.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        model.executePlan(trash: { source in
            let target = trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: target); return target
        })
        try await waitUntilIdle(model)
        XCTAssertEqual(model.page, .unassigned)
        XCTAssertTrue(model.checkedUnassigned.isEmpty)
        XCTAssertEqual(model.accountUnassigned.count, initialCount - 1)
        XCTAssertEqual(model.cleanupCompletion?.trashedCount, 1)
        XCTAssertTrue(model.cleanupCompletionMessage.contains("清空废纸篓"))
        XCTAssertTrue(model.cleanupCompletionMessage.contains("其他硬链接"))
        XCTAssertFalse(model.cleanupCompletionMessage.contains("清空聊天记录"))
        model.cleanupCompletion = nil
        let record = try XCTUnwrap(model.records.first)
        XCTAssertEqual(try service.restore(record, processIsRunning: { false }).restoredCount, 1)
        model.refresh()
        try await waitUntilIdle(model)
        XCTAssertEqual(model.page, .unassigned)
        XCTAssertEqual(model.accountUnassigned.count, initialCount)
    }
    func testLegacyBrowseCleanUpdatesInPlace() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LegacyFlowTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.create(parent: temporary, includeLegacy: true)
        let model = AppModel(cleanup: CleanupService(journalDirectory: temporary.appendingPathComponent("journal")))
        model.scan(demo.root, demo: true)
        try await waitUntilIdle(model)
        // The tree is computed off the main thread with the overview breakdown.
        let deadline = Date().addingTimeInterval(10)
        while model.legacy.root == nil && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let root = try XCTUnwrap(model.legacy.root)
        XCTAssertEqual(model.legacyOccupied, root.allocatedBytes)
        model.open(.legacy)
        XCTAssertEqual(model.page, .legacy)

        // Browse: top level → version folder → legacy account folder.
        let version = try XCTUnwrap(model.visibleLegacy.first)
        XCTAssertFalse(version.cleanable)
        model.openLegacy(version)
        XCTAssertEqual(model.legacyCurrent?.id, version.id)
        let account = try XCTUnwrap(model.visibleLegacy.first { $0.cleanable })
        let other = try XCTUnwrap(model.visibleLegacy.first { !$0.cleanable })
        model.openLegacy(account)
        XCTAssertEqual(model.legacyTrail.map(\.id), [root.id, version.id, account.id])

        // Selecting a folder covers what is inside it.
        let child = try XCTUnwrap(model.visibleLegacy.first)
        model.setLegacy(child.id, checked: true)
        model.setLegacy(account.id, checked: true)
        XCTAssertEqual(model.checkedLegacy, [account.id])
        XCTAssertTrue(model.legacyCovered(child.id))
        XCTAssertEqual(model.selectedLegacyBytes, account.allocatedBytes)

        let scannedAt = model.inventory?.scannedAt
        model.previewLegacy()
        try await waitUntilIdle(model)
        XCTAssertEqual(model.plan?.scope, .legacyData)
        XCTAssertEqual(model.plan?.candidates.map(\.relativePath), [account.id])
        let trash = temporary.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        model.executePlan(trash: { source in
            let target = trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: target); return target
        })
        try await waitUntilIdle(model)
        while model.legacy.node(account.id) != nil && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.inventory?.scannedAt, scannedAt, "updated in place, not rescanned")
        XCTAssertNil(model.legacy.node(account.id))
        XCTAssertEqual(model.legacyCurrent?.id, version.id, "browsing moves up to the nearest folder that still exists")
        XCTAssertEqual(model.visibleLegacy.map(\.id), [other.id])
        XCTAssertTrue(model.checkedLegacy.isEmpty)
        XCTAssertEqual(model.page, .legacy)
        XCTAssertEqual(model.records.first?.scope, .legacyData)
        XCTAssertTrue(model.cleanupCompletionMessage.contains("1 个项目"))
        XCTAssertFalse(model.cleanupCompletionMessage.contains("清空聊天记录"))
    }
    func testUnassignedFiltersSelectionAndAccountSwitch() async throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("UnassignedModelTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let demo = try DemoFactory.createMultiple(parent: temporary, includeUnassigned: true)
        let inventory = try Scanner.scan(root: demo.root)
        let indexes = try inventory.accounts.map { try IndexReader.load(snapshot: demo.snapshots[$0.id]!, account: $0, inventory: inventory) }
        let model = AppModel(cleanup: CleanupService(journalDirectory: temporary.appendingPathComponent("journal")))
        model.isDemo = true; model.inventory = inventory
        model.analysis = Analysis(inventory: inventory, indexes: indexes)
        model.selectedAccount = inventory.accounts[0].id
        model.unassignedType = "视频"
        XCTAssertFalse(model.visibleUnassigned.isEmpty)
        XCTAssertTrue(model.visibleUnassigned.allSatisfy { $0.attachmentKind == .video && $0.accountID == model.selectedAccount })
        let file = try XCTUnwrap(model.visibleUnassigned.first { $0.identity.links == 1 })
        model.checkedUnassigned = [file.id]
        model.previewUnassigned()
        try await waitUntilIdle(model)
        XCTAssertEqual(model.plan?.scope, .unassignedAttachments)
        model.selectedAccount = inventory.accounts[1].id
        XCTAssertTrue(model.checkedUnassigned.isEmpty)
        XCTAssertEqual(model.unassignedType, "全部")
        XCTAssertNil(model.plan)
        XCTAssertTrue(model.visibleUnassigned.allSatisfy { $0.accountID == inventory.accounts[1].id })
        model.unassignedSearch = "no-match"
        XCTAssertTrue(model.visibleUnassigned.isEmpty)
    }
}
