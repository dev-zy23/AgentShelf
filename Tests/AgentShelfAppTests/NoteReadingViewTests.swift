import Foundation
import XCTest
@testable import AgentShelfApp

final class NoteReadingViewTests: XCTestCase {
    func testBacktickCodePreservesCRLFIndentationTabsAndTrailingNewline() {
        let code = "    let 问题 = \"中文\"\r\n\tprint(问题)  \r\n\r\n"
        let input = "```swift\r\n" + code + "```\r\n"
        let document = NoteReadingDocument(text: input)
        XCTAssertEqual(document.blocks, [.code(language: "swift", text: code)])
        XCTAssertEqual(document.originalText, input)
    }

    func testLongerFenceKeepsShorterNestedFencesAndDifferentMarkers() {
        let code = "```swift\nlet x = 1\n```\n~~~\n```` trailing text\n"
        let input = "````markdown\n" + code + "`````  \t\n"
        XCTAssertEqual(NoteReadingDocument(text: input).blocks, [.code(language: "markdown", text: code)])
    }

    func testTildeFenceSupportsLanguageAndIndentedClosingWithoutChangingCode() {
        let code = "  第一行\n\t第二行\n~~\n```\n"
        let input = "  ~~~text extra-info\n" + code + "   ~~~~\n"
        XCTAssertEqual(NoteReadingDocument(text: input).blocks, [.code(language: "text", text: code)])
    }

    func testUnclosedCodePreservesExactEndOfInput() {
        for suffix in ["", "\n", "\n\n"] {
            let code = "\tlet x = `value`" + suffix
            XCTAssertEqual(NoteReadingDocument(text: "```swift\n" + code).blocks,
                [.code(language: "swift", text: code)])
        }
        XCTAssertEqual(NoteReadingDocument(text: "```").blocks, [.code(language: nil, text: "")])
    }

    func testParagraphsKeepSourceNewlinesAndRecognizeHeadingsAndLists() {
        let input = "# 标题 **强调**\n首行\n续行\n\n另一段\n- 第一项\n  2) 第二项\n"
        XCTAssertEqual(NoteReadingDocument(text: input).blocks, [
            .heading(level: 1, text: "标题 **强调**"),
            .paragraph("首行\n续行\n\n另一段\n"),
            .listItem(marker: "•", text: "第一项", indent: 0),
            .listItem(marker: "2)", text: "第二项", indent: 2)
        ])
        let paragraph = "首行\n续行\n\n另一段\n"
        XCTAssertEqual(String(NoteInlineMarkdown.attributed(paragraph).characters), paragraph)
    }

    func testChineseMarkdownLinkKeepsLabelAndHTTPDestination() throws {
        let result = NoteInlineMarkdown.attributed("查看[中文说明](https://example.com/guide?q=中文)，以及 **重点**。")
        XCTAssertEqual(String(result.characters), "查看中文说明，以及 重点。")
        let links = result.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 1)
        XCTAssertTrue(NoteInlineMarkdown.allowsOpening(try XCTUnwrap(links.first)))
        XCTAssertEqual(links.first?.host, "example.com")
    }

    func testUnsafeLinksAreInertAndOpeningGuardRejectsOtherSchemes() throws {
        for raw in ["file:///etc/passwd", "javascript:alert(1)", "data:text/plain,hello", "mailto:a@example.com", "relative/path", "https:relative", "https://user:password@example.com/"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(NoteInlineMarkdown.allowsOpening(url), raw)
        }
        let result = NoteInlineMarkdown.attributed("[文件](file:///etc/passwd) [邮件](mailto:a@example.com) [网站](https://example.com)")
        XCTAssertEqual(String(result.characters), "文件 邮件 网站")
        XCTAssertEqual(result.runs.compactMap(\.link).map(\.absoluteString), ["https://example.com"])
        XCTAssertTrue(NoteInlineMarkdown.allowsOpening(try XCTUnwrap(URL(string: "HTTP://example.com/path"))))
    }

    func testPlainTextReadingLeavesAllMarkdownAndWhitespaceLiteral() {
        let input = "# 标题\n\n[链接](https://example.com)\n```swift\n\tlet x = 1  \n```\n"
        let document = NoteReadingDocument(text: input, plainText: true)
        XCTAssertEqual(document.blocks, [.plainText(input)])
        XCTAssertEqual(document.originalText, input)
    }

    func testDirectoryLabelsRemoveMarkdownWithoutTruncatingOrMutatingInput() {
        let raw = "## **中文问题**：[文档](https://example.com) ###"
        let original = raw
        XCTAssertEqual(NoteTextPresentation.title(raw), "中文问题：文档")
        XCTAssertEqual(NoteTextPresentation.preview("# 开始\n\n- [步骤](https://example.com)\n```swift\n  let x = 1\n```"), "开始 步骤 let x = 1")
        let long = String(repeating: "中文", count: 100)
        XCTAssertEqual(NoteTextPresentation.title(long), long)
        XCTAssertEqual(raw, original)
    }

    func testFourSpaceIndentedAndInvalidBacktickInfoStayLiteralParagraphs() {
        let raw = "    ```swift\nnot a fenced block\n```in`valid\n"
        XCTAssertEqual(NoteReadingDocument(text: raw).blocks, [.paragraph(raw)])
    }
}
