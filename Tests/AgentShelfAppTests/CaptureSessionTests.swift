import XCTest
import AppKit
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

    func testExplicitPasteRequestsEndScrollingEachTimeWithoutChangingAppendTarget() {
        let session = CaptureSession(text: "原有正文\n", appendTo: "record-A")
        let initialRevision = session.scrollToEndRevision
        session.pasteAtEnd("第一段\n保留换行")
        XCTAssertEqual(session.text, "原有正文\n\n第一段\n保留换行")
        XCTAssertEqual(session.scrollToEndRevision, initialRevision + 1)
        session.pasteAtEnd("第二段")
        XCTAssertEqual(session.text, "原有正文\n\n第一段\n保留换行\n\n第二段")
        XCTAssertEqual(session.scrollToEndRevision, initialRevision + 2)
        XCTAssertEqual(session.appendTo, "record-A")
        session.pasteAtEnd(" \n ")
        XCTAssertEqual(session.scrollToEndRevision, initialRevision + 2, "Rejected paste must not move an unfinished editor")
    }

    func testClipboardCaptureOnlyRequestsScrollingWhenItFillsTheBody() {
        let session = CaptureSession(text: "")
        XCTAssertEqual(session.scrollToEndRevision, 0)
        session.receiveClipboard("复制的中文\n😀")
        XCTAssertEqual(session.text, "复制的中文\n😀")
        XCTAssertEqual(session.scrollToEndRevision, 1)
        session.receiveClipboard("另一段，需明确追加")
        XCTAssertEqual(session.text, "复制的中文\n😀")
        XCTAssertEqual(session.scrollToEndRevision, 1)
    }

    func testNativePastePreservesInsertionAndRevealsLongDocumentEnd() throws {
        // A detached native editor and a unique pasteboard exercise AppKit paste
        // decoding without opening a window or touching the user's clipboard.
        let scrollView = NoteTextEditor.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 340, height: 140)
        scrollView.tile()
        let editor = try XCTUnwrap(scrollView.documentView as? NoteEditorTextView)
        let original = (0..<180).map { "第\($0)段中文长问答，保留原来的顺序。" }.joined(separator: "\n")
        editor.string = original
        editor.setSelectedRange(NSRange(location: (original as NSString).length, length: 0))
        editor.revealEnd()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertEqual(scrollView.contentView.bounds.minY, 0, accuracy: 1)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("\n新粘贴的回答😀\n末尾仍可见", forType: .string)
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .string))
        XCTAssertEqual(editor.string, original + "\n新粘贴的回答😀\n末尾仍可见")
        XCTAssertGreaterThan(scrollView.contentView.bounds.minY, 0, "The user must see pasted content below a long document")
        try assertEndIsVisible(editor)

        // Native paste replaces the selection instead of silently appending.
        // Even an insertion near the top leaves the requested document end visible.
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        pasteboard.setString("替换", forType: .string)
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .string))
        XCTAssertTrue(editor.string.hasPrefix("替换段中文"))
        try assertEndIsVisible(editor)
    }

    private func assertEndIsVisible(_ editor: NoteEditorTextView, file: StaticString = #filePath, line: UInt = #line) throws {
        let layout = try XCTUnwrap(editor.layoutManager, file: file, line: line)
        let container = try XCTUnwrap(editor.textContainer, file: file, line: line)
        let range = NSRange(location: (editor.string as NSString).length - 1, length: 1)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let endRect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: editor.textContainerInset.width, dy: editor.textContainerInset.height)
        XCTAssertTrue(editor.visibleRect.intersects(endRect), "The last pasted line must be visible", file: file, line: line)
    }
}

private enum CaptureFixtureError: Error { case failed }
