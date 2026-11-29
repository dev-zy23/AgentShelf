import XCTest
@testable import AgentShelfApp

final class NoteClipboardCommandsTests: XCTestCase {
    func testCopySelectedReadingTextKeepsNativeCopy() {
        XCTAssertEqual(NoteClipboardPolicy.destination(for: .copy, isNotesMainWindow: true,
            isEditableText: false, selectedTextLength: 12), .responder)
    }

    func testCopyWithoutTextSelectionCopiesTheCollection() {
        XCTAssertEqual(NoteClipboardPolicy.destination(for: .copy, isNotesMainWindow: true,
            isEditableText: false, selectedTextLength: 0), .collection)
    }

    func testPasteInReadingModeCreatesANewCollection() {
        XCTAssertEqual(NoteClipboardPolicy.destination(for: .paste, isNotesMainWindow: true,
            isEditableText: false, selectedTextLength: 12), .collection)
    }

    func testEditableFieldsRetainNativeCopyAndPaste() {
        for action in [NoteClipboardAction.copy, .paste] {
            for count in [0, 8] {
                XCTAssertEqual(NoteClipboardPolicy.destination(for: action, isNotesMainWindow: true,
                    isEditableText: true, selectedTextLength: count), .responder)
            }
        }
    }

    func testWebsiteAndCaptureWindowsAreNeverIntercepted() {
        for action in [NoteClipboardAction.copy, .paste] {
            XCTAssertEqual(NoteClipboardPolicy.destination(for: action, isNotesMainWindow: false,
                isEditableText: false, selectedTextLength: 0), .responder)
        }
    }
}
