import XCTest
@testable import AgentShelfApp

@MainActor
final class CaptureSessionTests: XCTestCase {
    func testSuccessfulSaveClearsAllCloseGuardsAndRetainsExactSubmission() async {
        let session = CaptureSession(text: "提问\n\n回答\n", title: "收藏", source: "https://example.com")
        var submission: CaptureSubmission?
        let saved = await session.submit { value in
            XCTAssertTrue(session.saving)
            submission = value
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(submission, CaptureSubmission(body: "提问\n\n回答\n", title: "收藏", source: "https://example.com", appendTo: nil))
        XCTAssertFalse(session.hasUnsavedContent, "Closing after save must not ask the user to discard the saved text")
        XCTAssertFalse(session.saving)
        XCTAssertTrue(session.saved)
    }

    func testFailedAppendKeepsBodyMetadataAndDestinationForRetry() async {
        let session = CaptureSession(text: "新的回答", title: "保留标题", source: "invalid URL", appendTo: "record-A")
        let saved = await session.submit { _ in throw CaptureFixtureError.failed }
        XCTAssertFalse(saved)
        XCTAssertEqual(session.text, "新的回答")
        XCTAssertEqual(session.title, "保留标题")
        XCTAssertEqual(session.source, "invalid URL")
        XCTAssertEqual(session.appendTo, "record-A")
        XCTAssertTrue(session.hasUnsavedContent)
        XCTAssertTrue(session.canSave)
        XCTAssertNotNil(session.error)
    }

    func testSaveAndContinueAcceptsNewClipboardWithoutChangingAppendTarget() async {
        let session = CaptureSession(text: "第一段", appendTo: "record-A")
        var submissions: [CaptureSubmission] = []
        let firstSaved = await session.submit { submissions.append($0) }
        XCTAssertTrue(firstSaved)
        session.receiveClipboard("第二段\n原样换行")
        XCTAssertEqual(session.text, "第二段\n原样换行")
        XCTAssertEqual(session.appendTo, "record-A")
        XCTAssertFalse(session.saved)
        let secondSaved = await session.submit { submissions.append($0) }
        XCTAssertTrue(secondSaved)
        XCTAssertEqual(submissions.map(\.body), ["第一段", "第二段\n原样换行"])
        XCTAssertEqual(submissions.map(\.appendTo), ["record-A", "record-A"])
    }

    func testShortcutPreservesUnfinishedTextAndExplicitPasteAddsToEnd() {
        let session = CaptureSession(text: "已选好的片段", title: "标题", source: "https://example.com")
        session.receiveClipboard("新复制的片段")
        XCTAssertEqual(session.text, "已选好的片段")
        XCTAssertEqual(session.title, "标题")
        XCTAssertEqual(session.source, "https://example.com")
        XCTAssertNotNil(session.message)
        session.pasteAtEnd("新复制的片段")
        XCTAssertEqual(session.text, "已选好的片段\n\n新复制的片段")
        XCTAssertNil(session.message)
    }

    func testSwitchingAppendDestinationRequiresConfirmationUnlessSessionIsEmpty() {
        let empty = CaptureSession(text: "")
        XCTAssertEqual(empty.reuseDecision(text: "", title: "", appendTo: "record-A"), .replace)
        let session = CaptureSession(text: "未保存的收藏")
        XCTAssertEqual(session.reuseDecision(text: "", title: "", appendTo: "record-A"), .confirmReplacement)
        let append = CaptureSession(text: "未保存的后续", appendTo: "record-A")
        XCTAssertEqual(append.reuseDecision(text: "", title: "", appendTo: "record-B"), .confirmReplacement)
        XCTAssertEqual(append.reuseDecision(text: "", title: "", appendTo: nil), .confirmReplacement)
        XCTAssertEqual(append.reuseDecision(text: "", title: "", appendTo: "record-A"), .keep)
    }

    func testTitleOrSourceAloneAreProtectedAndDiscardClearsThem() {
        let session = CaptureSession(text: "", title: "只写了标题")
        XCTAssertTrue(session.hasUnsavedContent)
        XCTAssertFalse(session.canSave)
        XCTAssertEqual(session.reuseDecision(text: "", title: "", appendTo: "record-A"), .confirmReplacement)
        session.title = ""; session.source = "https://example.com"
        XCTAssertTrue(session.hasUnsavedContent)
        session.discard()
        XCTAssertFalse(session.hasUnsavedContent)
    }

    func testSavingRejectsRepeatedSubmissionAndContextReplacement() async {
        let session = CaptureSession(text: "保存中的正文", appendTo: "record-A")
        var writes = 0
        let saved = await session.submit { _ in
            writes += 1
            XCTAssertEqual(session.reuseDecision(text: "另一段", title: "", appendTo: "record-B"), .keep)
            session.receiveClipboard("不能覆盖")
            session.pasteAtEnd("不能追加")
            XCTAssertEqual(session.text, "保存中的正文")
            let duplicateSaved = await session.submit { _ in writes += 1 }
            XCTAssertFalse(duplicateSaved)
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(writes, 1)
    }
}

private enum CaptureFixtureError: Error { case failed }
