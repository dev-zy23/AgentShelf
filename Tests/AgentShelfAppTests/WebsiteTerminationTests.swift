import Foundation
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

@MainActor
final class WebsiteTerminationTests: XCTestCase {
    private func setup() throws -> (WebsiteEditorModel, WebsiteDraftStore, TerminationWebsiteSource) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-Termination-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AgentShelf.Termination." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let content = try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: "index.html")])).encodedContent()
        let store = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        return (WebsiteEditorModel(drafts: store, defaults: defaults), store,
                TerminationWebsiteSource(directory: directory.appendingPathComponent("site"), content: content))
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The controlled source operation did not start")
    }

    private func edit(_ model: WebsiteEditorModel) throws -> String {
        var manifest = try XCTUnwrap(model.document).universalManifest
        manifest.patches = [.init(id: "heading", pagePath: "/", anchor: .init(selector: "#heading", tag: "h1", textNodeIndex: 0, exact: "原文"), text: "未提交中文\n草稿")]
        model.applyEdit(id: WebsiteDocument.universalFieldID, value: String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self),
                        nonce: try XCTUnwrap(model.preview?.nonce))
        return try XCTUnwrap(model.document).encodedContent()
    }

    func testTerminationDoesNotWaitForANoncooperativeInitialReadAndRejectsItsLateResult() async throws {
        let (model, _, source) = try setup()
        await source.blockReads()
        let opening = Task { await model.open(source) }
        try await waitFor { await source.hasPendingRead }
        let finished = expectation(description: "Termination finished while the read is still blocked")
        let closing = Task {
            defer { finished.fulfill() }
            try await model.prepareForTermination()
        }
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.loadProgress)
        XCTAssertNil(model.loadStartedAt)
        XCTAssertNil(model.loadFailure)
        XCTAssertNil(model.snapshot)
        await source.releaseReads()
        await opening.value
        try await closing.value
        XCTAssertNil(model.snapshot)
        XCTAssertNil(model.preview)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.loading)
    }

    func testTerminationPreservesPendingDraftDuringABlockedRefreshAndIgnoresTheLateSnapshot() async throws {
        let (model, store, source) = try setup()
        await model.open(source)
        let pending = try edit(model)
        await source.blockReads()
        let refreshing = Task { await model.open(source, force: true) }
        try await waitFor { await source.hasPendingRead }
        let finished = expectation(description: "Pending draft saved without waiting for refresh")
        let closing = Task {
            defer { finished.fulfill() }
            try await model.prepareForTermination()
        }
        await fulfillment(of: [finished], timeout: 1)
        let savedID = try XCTUnwrap(model.draft?.id)
        let saved = try await store.draft(id: savedID)
        XCTAssertEqual(saved.content, pending)
        XCTAssertEqual(saved.baseRevision, "revision-1")
        XCTAssertTrue(saved.hasChanges)
        XCTAssertFalse(model.loading)
        await source.releaseReads()
        await refreshing.value
        try await closing.value
        XCTAssertEqual(model.snapshot?.revision, "revision-1")
        XCTAssertEqual(try model.document?.encodedContent(), pending)
        let afterLateRead = try await store.draft(id: savedID)
        XCTAssertEqual(afterLateRead, saved)
    }

    func testTerminationWaitsForTheRealWriteReceiptButNotItsNoncooperativePublicationCheck() async throws {
        let (model, store, source) = try setup()
        await model.open(source)
        let content = try edit(model)
        await source.blockWritesAndPublication()
        let submitting = Task { await model.submit(message: "docs: preserve the receipt") }
        try await waitFor { await source.hasPendingWrite }
        var closingStarted = false, closingFinished = false
        let finished = expectation(description: "Termination finished after the receipt, while publication remains blocked")
        let closing = Task {
            closingStarted = true
            defer { closingFinished = true; finished.fulfill() }
            try await model.prepareForTermination()
        }
        try await waitFor { closingStarted }
        XCTAssertTrue(model.publishing)
        XCTAssertNil(model.receipt)
        XCTAssertFalse(closingFinished, "A real write must not be abandoned")
        await source.releaseWrites()
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertFalse(model.publishing)
        XCTAssertEqual(model.receipt?.revision, "revision-2")
        let saved = try await store.draft(id: XCTUnwrap(model.draft?.id))
        XCTAssertEqual(saved.baseRevision, "revision-2")
        XCTAssertEqual(saved.baseContent, content)
        XCTAssertEqual(saved.content, content)
        XCTAssertFalse(saved.hasChanges)
        await source.releasePublication()
        await submitting.value
        try await closing.value
        XCTAssertNotEqual(model.publication?.state, .succeeded, "A late read-only result must not update the terminated session")
    }
}

/// Continuations deliberately ignore task cancellation to model a kernel file
/// open or another external read that cannot finish until the OS responds.
private actor TerminationWebsiteSource: WebsiteProjectSource {
    nonisolated let location: WebsiteLocation
    private var content: String
    private var revision = "revision-1"
    private var readsBlocked = false, writesBlocked = false, publicationBlocked = false
    private var reads: [CheckedContinuation<WebsiteSnapshot, Never>] = []
    private var writes: [CheckedContinuation<Void, Never>] = []
    private var publications: [CheckedContinuation<Void, Never>] = []
    var hasPendingRead: Bool { !reads.isEmpty }
    var hasPendingWrite: Bool { !writes.isEmpty }

    init(directory: URL, content: String) { location = .folder(directory); self.content = content }

    private func snapshot(revision: String? = nil) -> WebsiteSnapshot {
        WebsiteSnapshot(location: location, contentPath: "agentshelf.design.json", resourceRoot: "", revision: revision ?? self.revision,
            content: content, resources: ["index.html": Data("<html><head></head><body><h1 id=\"heading\">原文</h1></body></html>".utf8)])
    }

    func load() async throws -> WebsiteSnapshot {
        if readsBlocked { return await withCheckedContinuation { reads.append($0) } }
        return snapshot()
    }

    func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt {
        guard expectedRevision == revision else { throw WebsiteSourceError.changed }
        if writesBlocked { await withCheckedContinuation { writes.append($0) } }
        self.content = content; revision = "revision-2"
        return WebsiteSaveReceipt(location: location, revision: revision)
    }

    func publicationStatus(receipt: WebsiteSaveReceipt) async throws -> WebsitePublicationStatus {
        if publicationBlocked { await withCheckedContinuation { publications.append($0) } }
        return WebsitePublicationStatus(state: .succeeded, message: "Late publication result")
    }

    func blockReads() { readsBlocked = true }
    func releaseReads() {
        readsBlocked = false
        let pending = reads; reads = []
        let result = snapshot(revision: "late-revision")
        for continuation in pending { continuation.resume(returning: result) }
    }
    func blockWritesAndPublication() { writesBlocked = true; publicationBlocked = true }
    func releaseWrites() {
        writesBlocked = false
        let pending = writes; writes = []
        for continuation in pending { continuation.resume() }
    }
    func releasePublication() {
        publicationBlocked = false
        let pending = publications; publications = []
        for continuation in pending { continuation.resume() }
    }
}
