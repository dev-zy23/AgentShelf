import AppKit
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

    @MainActor
    func testNativeCodeAndPlainTextSelectionKeepExactCRLFAndWhitespace() {
        let text = "\tlet 中文 = `value`  \r\n    print(中文)\r\n\r\n\u{fffc}"
        for monospaced in [false, true] {
            let content = NoteInlineMarkdown.literal(text, monospaced: monospaced)
            let view = NoteReadingTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
            view.setContent(content)
            view.setSelectedRange(NSRange(location: 0, length: content.length))
            XCTAssertEqual(view.string, text)
            XCTAssertEqual(view.selectedPlainText(), text)
            XCTAssertEqual(content.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .black)
        }
    }

    @MainActor
    func testNativeMarkdownKeepsStylesAndLinksWhileOnlyGitHubGetsLocalMark() throws {
        let content = NoteInlineMarkdown.native("查看[GitHub 项目](https://github.com/dev-zy23/AgentShelf)和[说明](https://example.com)。 **重点**")
        XCTAssertEqual(NoteInlineMarkdown.withoutDecorations(content), "查看GitHub 项目和说明。 重点")
        var attachments: [NSTextAttachment] = []
        var destinations: [URL] = []
        content.enumerateAttribute(.attachment, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment { attachments.append(attachment) }
        }
        content.enumerateAttribute(.link, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            if let url = value as? URL { destinations.append(url) }
        }
        XCTAssertEqual(attachments.count, 1, "The official GitHub mark must be included in the app resources")
        let image = try XCTUnwrap(attachments.first?.image)
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertEqual(Set(destinations.compactMap(\.host)), ["github.com", "example.com"])
        let boldRange = (content.string as NSString).range(of: "重点")
        let boldFont = try XCTUnwrap(content.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask))
        XCTAssertEqual(content.attribute(.foregroundColor, at: boldRange.location, effectiveRange: nil) as? NSColor, .black)
        let selection = NoteReadingTextView(frame: .zero)
        selection.setContent(content)
        selection.setSelectedRange(NSRange(location: 0, length: content.length))
        XCTAssertEqual(selection.selectedPlainText(), "查看GitHub 项目和说明。 重点")
    }

    @MainActor
    func testBareGitHubURLIsLinkedButInlineCodeAndLookalikeHostsStayUndecorated() {
        let text = "https://github.com/dev-zy23/AgentShelf\n`https://github.com/code`\nhttps://github.com.example.org/path"
        let content = NoteInlineMarkdown.native(text)
        XCTAssertEqual(NoteInlineMarkdown.withoutDecorations(content), text.replacingOccurrences(of: "`", with: ""))
        var count = 0
        content.enumerateAttribute(.attachment, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            if value != nil { count += 1 }
        }
        XCTAssertEqual(count, 1)
        let codeRange = (content.string as NSString).range(of: "https://github.com/code")
        XCTAssertNil(content.attribute(.link, at: codeRange.location, effectiveRange: nil))
        XCTAssertFalse(NoteInlineMarkdown.isGitHubURL(URL(string: "https://github.com.example.org/path")!))
        XCTAssertFalse(NoteInlineMarkdown.isGitHubURL(URL(string: "https://user@github.com/path")!))
    }

    @MainActor
    func testNativeUnsafeMarkdownLinksRemainInert() {
        let content = NoteInlineMarkdown.native("[文件](file:///etc/passwd) [脚本](javascript:alert) [网站](https://example.com)")
        var destinations: [String] = []
        content.enumerateAttribute(.link, in: NSRange(location: 0, length: content.length)) { value, _, _ in
            if let url = value as? URL { destinations.append(url.absoluteString) }
        }
        XCTAssertEqual(destinations, ["https://example.com"])
    }

    @MainActor
    func testBlankClickClearsNativeSelectionWithinTextView() {
        let view = NoteReadingTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setContent(NoteInlineMarkdown.literal("可选择的中文"))
        _ = view.measuredSize(width: 600, wraps: true)
        view.setSelectedRange(NSRange(location: 0, length: 3))
        XCTAssertTrue(view.clearSelectionIfBlank(at: NSPoint(x: 500, y: 5)))
        XCTAssertEqual(view.selectedRange().length, 0)
    }

    @MainActor
    func testClickOutsideReadingBlocksClearsOnlyTheSameWindowSelection() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; other.isReleasedWhenClosed = false
        let view = NoteReadingTextView(frame: NSRect(x: 0, y: 100, width: 200, height: 60))
        let otherView = NoteReadingTextView(frame: NSRect(x: 0, y: 100, width: 200, height: 60))
        window.contentView?.addSubview(view); other.contentView?.addSubview(otherView)
        defer { view.removeFromSuperview(); otherView.removeFromSuperview(); window.close(); other.close() }
        for textView in [view, otherView] {
            textView.setContent(NoteInlineMarkdown.literal("保持窗口边界"))
            textView.setSelectedRange(NSRange(location: 0, length: 3))
        }
        NoteReadingSelection.shared.clearSelections(in: window, at: NSPoint(x: 500, y: 10))
        XCTAssertEqual(view.selectedRange().length, 0)
        XCTAssertEqual(otherView.selectedRange().length, 3)
    }

    @MainActor
    func testNativeParagraphMeasuresWrappedHeightWithoutChangingContent() {
        let text = String(repeating: "中文段落保持换行与内容。", count: 15)
        let view = NoteReadingTextView(frame: .zero)
        view.setContent(NoteInlineMarkdown.literal(text))
        let renderWidth = view.textContainer?.containerSize.width
        let narrow = view.measuredSize(width: 130, wraps: true)
        XCTAssertEqual(view.textContainer?.containerSize.width, renderWidth)
        let wide = view.measuredSize(width: 600, wraps: true)
        XCTAssertEqual(view.textContainer?.containerSize.width, renderWidth)
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertEqual(view.measuredSize(width: 130, wraps: true), narrow)
        XCTAssertEqual(view.string, text)
    }

    @MainActor
    func testProposalProbesNeverChangeLiveParagraphWidthAndActualResizeReflows() throws {
        let view = NoteReadingTextView(frame: .zero)
        view.setContent(NoteInlineMarkdown.literal(String(repeating: "中文正文应当使用完整阅读宽度。", count: 40)))
        view.setFrameSize(NSSize(width: 900, height: 500))
        let container = try XCTUnwrap(view.textContainer), layout = try XCTUnwrap(view.layoutManager)
        layout.ensureLayout(for: container)
        let original = layout.usedRect(for: container)
        for proposal: CGFloat in [130, 900, 200, 600, 130] {
            _ = view.measuredSize(width: proposal, wraps: true)
            XCTAssertEqual(container.containerSize.width, 900)
            XCTAssertEqual(view.frame.width, 900)
        }
        layout.ensureLayout(for: container)
        XCTAssertEqual(layout.usedRect(for: container), original)
        view.setFrameSize(NSSize(width: 240, height: 500))
        layout.ensureLayout(for: container)
        XCTAssertEqual(container.containerSize.width, 240)
        XCTAssertGreaterThan(layout.usedRect(for: container).height, original.height)
    }

    @MainActor
    func testMultilineTitleFitsAssignedHeaderHeightAfterLaterNarrowProbes() throws {
        let view = NoteReadingTextView(frame: .zero)
        view.setContent(NoteInlineMarkdown.literal(String(repeating: "中文收藏标题需要按真实宽度排版。", count: 14),
            font: .systemFont(ofSize: 20, weight: .bold)))
        let assigned = view.measuredSize(width: 900, wraps: true)
        view.setFrameSize(assigned)
        for width: CGFloat in [130, 220, 130] { _ = view.measuredSize(width: width, wraps: true) }
        let container = try XCTUnwrap(view.textContainer), layout = try XCTUnwrap(view.layoutManager)
        layout.ensureLayout(for: container)
        XCTAssertEqual(container.containerSize.width, assigned.width)
        XCTAssertGreaterThan(layout.usedRect(for: container).height, 20)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).maxY, view.bounds.height)
    }

    @MainActor
    func testCodeRenderKeepsNaturalWidthWhenActualFrameNarrows() throws {
        let text = String(repeating: "let 中文 = value; ", count: 30) + "\r\n\treturn 中文\r\n"
        let view = NoteReadingTextView(frame: .zero)
        view.wraps = false
        view.setContent(NoteInlineMarkdown.literal(text, monospaced: true))
        let container = try XCTUnwrap(view.textContainer), layout = try XCTUnwrap(view.layoutManager)
        view.setFrameSize(NSSize(width: 900, height: 100))
        layout.ensureLayout(for: container)
        let wide = layout.usedRect(for: container)
        _ = view.measuredSize(width: 130, wraps: true)
        view.setFrameSize(NSSize(width: 130, height: 100))
        layout.ensureLayout(for: container)
        XCTAssertGreaterThan(wide.width, 900)
        XCTAssertEqual(layout.usedRect(for: container), wide)
        XCTAssertEqual(view.string, text)
    }

    @MainActor
    func testReadingContextMenuHasOnlyUnifiedActionsAndTwoPasteDestinations() throws {
        let view = NoteReadingTextView(frame: .zero)
        XCTAssertNil(view.readingMenu(), "A standalone reader should keep the native text menu")
        view.menuActions = NoteReadingMenuActions(copyAll: {}, pasteNew: {}, pasteAppend: {}, append: {}, edit: {}, delete: {})
        let menu = try XCTUnwrap(view.readingMenu())
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["复制内容", "粘贴", "追加内容", "编辑", "删除"])
        let paste = try XCTUnwrap(menu.items.first(where: { $0.title == "粘贴" })?.submenu)
        XCTAssertEqual(paste.items.map(\.title), ["新收藏", "追加到这条收藏"])
        XCTAssertFalse(menu.items.contains { $0.title.contains("Agent") || $0.title.contains("读取") })
        XCTAssertEqual(paste.items.map(\.tag), [NoteReadingMenuCommand.pasteNew.rawValue, NoteReadingMenuCommand.pasteAppend.rawValue])
    }

    @MainActor
    func testReadingContextActionsPreferSelectionThenWholeContentAndRoutePasteTargets() {
        let view = NoteReadingTextView(frame: .zero)
        view.setContent(NoteInlineMarkdown.literal("原文\r\n内容"))
        var actions: [String] = []
        var copiedSelections: [String] = []
        view.menuActions = NoteReadingMenuActions(copyAll: { actions.append("copyAll") },
            pasteNew: { actions.append("pasteNew") }, pasteAppend: { actions.append("pasteAppend") },
            append: { actions.append("append") }, edit: { actions.append("edit") }, delete: { actions.append("delete") })
        view.setSelectedRange(NSRange(location: 0, length: 4))
        view.performContextAction(.copy) { copiedSelections.append($0) }
        XCTAssertEqual(copiedSelections, ["原文\r\n"])
        XCTAssertTrue(actions.isEmpty)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.performContextAction(.copy) { copiedSelections.append($0) }
        for command: NoteReadingMenuCommand in [.pasteNew, .pasteAppend, .append, .edit, .delete] {
            view.performContextAction(command)
        }
        XCTAssertEqual(actions, ["copyAll", "pasteNew", "pasteAppend", "append", "edit", "delete"])
        XCTAssertEqual(copiedSelections.count, 1)
    }

    @MainActor
    func testNativeLiteralTitleSupportsCustomFontWithoutChangingItsText() {
        let title = "中文 **标题**\r\n保留原文"
        let font = NSFont.systemFont(ofSize: 22, weight: .bold)
        let value = NoteInlineMarkdown.literal(title, font: font)
        XCTAssertEqual(value.string, title)
        XCTAssertEqual(value.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, font)
        XCTAssertEqual(value.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .black)
    }
}
