import AppKit
import SwiftUI

struct NoteReadingMenuActions {
    let copyAll: () -> Void
    let pasteNew: () -> Void
    let pasteAppend: () -> Void
    let append: () -> Void
    let edit: () -> Void
    let delete: () -> Void
}

private struct NoteReadingMenuActionsKey: EnvironmentKey {
    static let defaultValue: NoteReadingMenuActions? = nil
}

extension EnvironmentValues {
    var noteReadingMenuActions: NoteReadingMenuActions? {
        get { self[NoteReadingMenuActionsKey.self] }
        set { self[NoteReadingMenuActionsKey.self] = newValue }
    }
}

enum NoteReadingMenuCommand: Int { case copy, pasteNew, pasteAppend, append, edit, delete }

/// Read-only native selection; the parent continues to own vertical scrolling.
/// Presentation never supplies text to editing, persistence or whole-note copying.
struct NoteReadingView: View {
    private let document: NoteReadingDocument

    init(text: String, plainText: Bool = false) {
        document = NoteReadingDocument(text: text, plainText: plainText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .plainText(text):
                    NoteSelectableText(content: NoteInlineMarkdown.literal(text), wraps: true)
                case let .paragraph(text):
                    NoteSelectableText(content: NoteInlineMarkdown.native(text), wraps: true)
                case let .heading(level, text):
                    NoteSelectableText(content: NoteInlineMarkdown.native(text,
                        font: .systemFont(ofSize: level == 1 ? 20 : level == 2 ? 17 : 14, weight: .bold)), wraps: true)
                case let .listItem(marker, text, indent):
                    HStack(alignment: .top, spacing: 9) {
                        Text(verbatim: marker).foregroundStyle(.black)
                        NoteSelectableText(content: NoteInlineMarkdown.native(text), wraps: true)
                    }.padding(.leading, CGFloat(min(indent, 12)) * 7)
                case let .code(language, text):
                    NoteCodeBlock(language: language, text: text)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.black)
    }
}

private struct NoteCodeBlock: View {
    let language: String?
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language ?? "代码").font(.caption.monospaced()).foregroundStyle(.black)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: { Label("复制代码", systemImage: "doc.on.doc") }
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(.black)
            }.padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollView(.horizontal) {
                NoteSelectableText(content: NoteInlineMarkdown.literal(text, monospaced: true), wraps: false)
                    .padding(12)
            }
        }
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.black.opacity(0.15)))
    }
}

struct NoteSelectableText: NSViewRepresentable {
    @Environment(\.noteReadingMenuActions) private var menuActions
    let content: NSAttributedString
    let wraps: Bool

    func makeNSView(context: Context) -> NoteReadingTextView {
        let view = NoteReadingTextView(frame: .zero)
        view.isEditable = false; view.isSelectable = true; view.isRichText = true
        view.drawsBackground = false; view.allowsUndo = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false; view.isVerticallyResizable = false
        view.wraps = wraps
        view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.menuActions = menuActions
        view.setContent(content)
        return view
    }

    func updateNSView(_ view: NoteReadingTextView, context: Context) {
        view.wraps = wraps
        view.menuActions = menuActions
        view.setContent(content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NoteReadingTextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(1, $0) : nil } ?? 600
        return nsView.measuredSize(width: width, wraps: wraps)
    }

    static func dismantleNSView(_ view: NoteReadingTextView, coordinator: ()) {
        NoteReadingSelection.shared.remove(view)
    }
}

final class NoteReadingTextView: NSTextView {
    var menuActions: NoteReadingMenuActions?
    var wraps = true { didSet { synchronizeRenderWidth() } }
    private var rendererConfigured = false

    func setContent(_ content: NSAttributedString) {
        configureRenderer()
        guard textStorage?.isEqual(to: content) != true else { return }
        textStorage?.setAttributedString(content)
        invalidateIntrinsicContentSize()
    }

    func measuredSize(width: CGFloat, wraps: Bool) -> CGSize {
        // SwiftUI probes several proposals, sometimes after assigning the real
        // frame. Never leave a proposal's width in the renderer's text container.
        let current: NSAttributedString = textStorage ?? NSAttributedString(string: "")
        let storage = NSTextStorage(attributedString: current)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: wraps ? max(1, width) : 10_000_000, height: 10_000_000))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let rect = layout.usedRect(for: container)
        let extra = layout.extraLineFragmentRect
        let height = max(18, ceil(max(rect.maxY, extra.maxY)))
        return CGSize(width: wraps ? width : max(1, ceil(rect.maxX)), height: height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        synchronizeRenderWidth()
    }

    override func layout() {
        super.layout()
        synchronizeRenderWidth()
    }

    private func configureRenderer() {
        guard !rendererConfigured else { synchronizeRenderWidth(); return }
        rendererConfigured = true
        isHorizontallyResizable = false; isVerticallyResizable = false
        minSize = .zero; maxSize = NSSize(width: 10_000_000, height: 10_000_000)
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.heightTracksTextView = false
        synchronizeRenderWidth()
    }

    private func synchronizeRenderWidth() {
        guard rendererConfigured, let textContainer else { return }
        let width = wraps ? max(1, bounds.width) : 10_000_000
        let size = NSSize(width: width, height: 10_000_000)
        if textContainer.containerSize != size { textContainer.containerSize = size }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { NoteReadingSelection.shared.add(self) }
        else { NoteReadingSelection.shared.remove(self) }
    }

    override func mouseDown(with event: NSEvent) {
        if clearSelectionIfBlank(at: convert(event.locationInWindow, from: nil)) {
            window?.makeFirstResponder(self)
            return
        }
        super.mouseDown(with: event)
    }

    @discardableResult
    func clearSelectionIfBlank(at point: NSPoint) -> Bool {
        guard let textContainer, let layoutManager else { return false }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: local, in: textContainer)
        let inText = glyph < layoutManager.numberOfGlyphs &&
            layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(local)
        guard !inText else { return false }
        setSelectedRange(NSRange(location: selectedRange().location, length: 0))
        return true
    }

    /// Decorations are visual only: copying a selection never adds image or
    /// object-replacement characters to the user's text.
    func selectedPlainText() -> String {
        guard let textStorage, selectedRange().length > 0 else { return "" }
        return NoteInlineMarkdown.withoutDecorations(textStorage.attributedSubstring(from: selectedRange()))
    }

    override func copy(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedPlainText(), forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? { readingMenu() ?? super.menu(for: event) }

    func readingMenu() -> NSMenu? {
        guard menuActions != nil else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ command: NoteReadingMenuCommand, symbol: String? = nil) -> NSMenuItem {
            let value = NSMenuItem(title: title, action: #selector(performReadingMenu(_:)), keyEquivalent: "")
            value.target = self; value.tag = command.rawValue
            if let symbol { value.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            return value
        }
        menu.addItem(item("复制内容", .copy, symbol: "doc.on.doc"))
        menu.addItem(.separator())
        let paste = NSMenuItem(title: "粘贴", action: nil, keyEquivalent: "")
        paste.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        let destinations = NSMenu()
        destinations.autoenablesItems = false
        destinations.addItem(item("新收藏", .pasteNew))
        destinations.addItem(item("追加到这条收藏", .pasteAppend))
        paste.submenu = destinations
        menu.addItem(paste)
        menu.addItem(item("追加内容", .append, symbol: "plus.bubble"))
        menu.addItem(item("编辑", .edit, symbol: "square.and.pencil"))
        menu.addItem(.separator())
        menu.addItem(item("删除", .delete, symbol: "trash"))
        return menu
    }

    @objc private func performReadingMenu(_ item: NSMenuItem) {
        guard let command = NoteReadingMenuCommand(rawValue: item.tag) else { return }
        performContextAction(command)
    }

    func performContextAction(_ command: NoteReadingMenuCommand, copySelection: ((String) -> Void)? = nil) {
        guard let menuActions else { return }
        switch command {
        case .copy:
            if selectedRange().length > 0 {
                if let copySelection { copySelection(selectedPlainText()) }
                else { copy(nil) }
            } else { menuActions.copyAll() }
        case .pasteNew: menuActions.pasteNew()
        case .pasteAppend: menuActions.pasteAppend()
        case .append: menuActions.append()
        case .edit: menuActions.edit()
        case .delete: menuActions.delete()
        }
    }
}

@MainActor
final class NoteReadingSelection {
    static let shared = NoteReadingSelection()
    private let views = NSHashTable<NoteReadingTextView>.weakObjects()
    private var monitor: Any?

    func add(_ view: NoteReadingTextView) {
        views.add(view)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                if let window = event.window { self?.clearSelections(in: window, at: event.locationInWindow) }
            }
            return event
        }
    }

    func remove(_ view: NoteReadingTextView) {
        views.remove(view)
        if views.allObjects.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func clearSelections(in window: NSWindow, at location: NSPoint) {
        for view in views.allObjects where view.window === window && view.selectedRange().length > 0 {
            let point = view.convert(location, from: nil)
            if !view.bounds.contains(point) { view.setSelectedRange(NSRange(location: view.selectedRange().location, length: 0)) }
            else { view.clearSelectionIfBlank(at: point) }
        }
    }
}

enum NoteReadingBlock: Equatable {
    case plainText(String)
    case paragraph(String)
    case heading(level: Int, text: String)
    case listItem(marker: String, text: String, indent: Int)
    case code(language: String?, text: String)
}

struct NoteReadingDocument: Equatable {
    let originalText: String
    let blocks: [NoteReadingBlock]

    init(text: String, plainText: Bool = false) {
        originalText = text
        blocks = plainText ? [.plainText(text)] : Self.parse(text)
    }

    private struct Line {
        let content: String
        let raw: String
    }

    private struct Fence {
        let marker: Character
        let length: Int
        let language: String?

        init?(_ line: String) {
            let leadingSpaces = line.prefix { $0 == " " }.count
            guard leadingSpaces <= 3 else { return nil }
            let remaining = line.dropFirst(leadingSpaces)
            guard let marker = remaining.first, marker == "`" || marker == "~" else { return nil }
            let length = remaining.prefix { $0 == marker }.count
            guard length >= 3 else { return nil }
            let info = remaining.dropFirst(length).trimmingCharacters(in: .whitespaces)
            guard marker != "`" || !info.contains("`") else { return nil }
            self.marker = marker
            self.length = length
            language = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
        }

        func closes(_ line: String) -> Bool {
            let leadingSpaces = line.prefix { $0 == " " }.count
            guard leadingSpaces <= 3 else { return false }
            let remaining = line.dropFirst(leadingSpaces)
            let run = remaining.prefix { $0 == marker }.count
            return run >= length && remaining.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
        }
    }

    private static func lines(_ text: String) -> [Line] {
        var result: [Line] = []
        var start = text.startIndex
        for index in text.indices where text[index].isNewline {
            let next = text.index(after: index)
            result.append(Line(content: String(text[start..<index]), raw: String(text[start..<next])))
            start = next
        }
        if start < text.endIndex {
            let tail = String(text[start...])
            result.append(Line(content: tail, raw: tail))
        }
        return result
    }

    private static func parse(_ text: String) -> [NoteReadingBlock] {
        var blocks: [NoteReadingBlock] = []
        var paragraph = ""
        var fence: Fence?
        var code = ""

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph))
                paragraph = ""
            }
        }

        for line in lines(text) {
            if let current = fence {
                if current.closes(line.content) {
                    blocks.append(.code(language: current.language, text: code))
                    fence = nil
                    code = ""
                } else {
                    code += line.raw
                }
            } else if let opening = Fence(line.content) {
                flushParagraph()
                fence = opening
            } else if let heading = heading(line.content) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: heading.text))
            } else if let item = listItem(line.content) {
                flushParagraph()
                blocks.append(.listItem(marker: item.marker, text: item.text, indent: item.indent))
            } else {
                paragraph += line.raw
            }
        }
        if let fence { blocks.append(.code(language: fence.language, text: code)) }
        flushParagraph()
        return blocks
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let leadingSpaces = line.prefix { $0 == " " }.count
        guard leadingSpaces <= 3 else { return nil }
        let remaining = line.dropFirst(leadingSpaces)
        let level = remaining.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let tail = remaining.dropFirst(level)
        guard tail.isEmpty || tail.first?.isWhitespace == true else { return nil }
        var value = tail.trimmingCharacters(in: .whitespaces)
        let closing = value.reversed().prefix { $0 == "#" }.count
        if closing > 0 {
            let before = value.dropLast(closing)
            if before.last?.isWhitespace == true { value = before.trimmingCharacters(in: .whitespaces) }
        }
        return (level, value)
    }

    private static func listItem(_ line: String) -> (marker: String, text: String, indent: Int)? {
        let indent = line.prefix { $0 == " " }.count
        let remaining = line.dropFirst(indent)
        guard let first = remaining.first else { return nil }
        let marker: String
        let tail: Substring
        if ["-", "*", "+"].contains(first) {
            marker = "•"
            tail = remaining.dropFirst()
        } else {
            let digits = remaining.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let afterNumber = remaining.dropFirst(digits.count)
            guard let delimiter = afterNumber.first, delimiter == "." || delimiter == ")" else { return nil }
            marker = String(digits) + String(delimiter)
            tail = afterNumber.dropFirst()
        }
        guard tail.first == " " || tail.first == "\t" else { return nil }
        return (marker, String(tail.drop { $0 == " " || $0 == "\t" }), indent)
    }
}

enum NoteInlineMarkdown {
    private static let inlineCode = NSAttributedString.Key("AgentShelfInlineCode")
    private static let decoration = NSAttributedString.Key("AgentShelfLinkDecoration")

    @MainActor
    static func literal(_ text: String, monospaced: Bool = false, font: NSFont? = nil) -> NSAttributedString {
        let resolvedFont = font ?? (monospaced ? NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) : NSFont.preferredFont(forTextStyle: .body))
        return NSAttributedString(string: text, attributes: [.font: resolvedFont, .foregroundColor: NSColor.black])
    }

    @MainActor
    static func native(_ text: String, font: NSFont = .preferredFont(forTextStyle: .body)) -> NSAttributedString {
        let parsed = attributed(text)
        let result = NSMutableAttributedString(string: "")
        for run in parsed.runs {
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) { runFont = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
            if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: NSColor.black]
            if intent.contains(.code) { attributes[inlineCode] = true }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link, allowsOpening(url) {
                attributes[.link] = url
                attributes[.foregroundColor] = NSColor.linkColor
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        // Bare URLs in copied chat text are useful links too. Inline code and
        // existing Markdown destinations retain their original interpretation.
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let full = NSRange(location: 0, length: result.length)
            for match in detector.matches(in: result.string, range: full) {
                guard let url = match.url, allowsOpening(url) else { continue }
                var protected = false
                result.enumerateAttributes(in: match.range) { attributes, _, _ in
                    if attributes[inlineCode] != nil || attributes[.link] != nil { protected = true }
                }
                guard !protected else { continue }
                result.addAttributes([.link: url, .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
            }
        }
        var githubLinks: [(NSRange, URL)] = []
        result.enumerateAttribute(.link, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            guard let url = value as? URL, isGitHubURL(url) else { return }
            githubLinks.append((range, url))
        }
        if let image = githubMark {
            for (range, url) in githubLinks.reversed() {
                let attachment = NSTextAttachment()
                attachment.image = image
                let height = font.pointSize + 1
                attachment.bounds = NSRect(x: 0, y: -2, width: height * image.size.width / image.size.height, height: height)
                let marker = NSMutableAttributedString(attachment: attachment)
                marker.append(NSAttributedString(string: "\u{00a0}"))
                marker.addAttributes([decoration: true, .link: url], range: NSRange(location: 0, length: marker.length))
                result.insert(marker, at: range.location)
            }
        }
        return result
    }

    static func isGitHubURL(_ url: URL) -> Bool {
        allowsOpening(url) && ["github.com", "www.github.com"].contains(url.host?.lowercased() ?? "")
    }

    static func withoutDecorations(_ text: NSAttributedString) -> String {
        let value = NSMutableAttributedString(attributedString: text)
        var ranges: [NSRange] = []
        value.enumerateAttribute(decoration, in: NSRange(location: 0, length: value.length)) { decoration, range, _ in
            if decoration != nil { ranges.append(range) }
        }
        for range in ranges.reversed() { value.deleteCharacters(in: range) }
        return value.string
    }

    @MainActor
    private static let githubMark: NSImage? = {
        // Unmodified official black Invertocat, identifying links to GitHub.
        // Attribution and permitted-use source are bundled in GitHubMarkNotice.txt.
        guard let url = AppResources.bundle.url(forResource: "GitHubMarkBlack", withExtension: "svg") else { return nil }
        return NSImage(contentsOf: url)
    }()

    static func attributed(_ text: String) -> AttributedString {
        guard var result = try? AttributedString(markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(text)
        }
        // The renderer never grants arbitrary URL schemes an opening action.
        let unsafeLinks = result.runs.compactMap { run -> Range<AttributedString.Index>? in
            guard let url = run.link, !allowsOpening(url) else { return nil }
            return run.range
        }
        for range in unsafeLinks { result[range].link = nil }
        return result
    }

    static func allowsOpening(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        return true
    }
}

/// Labels for the collection directory only. Stored text remains untouched.
enum NoteTextPresentation {
    static func title(_ raw: String) -> String { simplified(raw) }
    static func preview(_ raw: String) -> String { simplified(raw) }

    private static func simplified(_ raw: String) -> String {
        let parts = NoteReadingDocument(text: raw).blocks.map { block -> String in
            switch block {
            case let .plainText(text), let .code(_, text): return text
            case let .paragraph(text), let .heading(_, text), let .listItem(_, text, _):
                return String(NoteInlineMarkdown.attributed(text).characters)
            }
        }
        return parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
