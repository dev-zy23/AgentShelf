import AppKit
import SwiftUI

/// A read-only presentation of saved text. The parent owns vertical scrolling.
/// Parsing never supplies content to editing, persistence, export, or whole-note copying.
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
                    Text(verbatim: text).font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .paragraph(text):
                    Text(NoteInlineMarkdown.attributed(text)).font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .heading(level, text):
                    Text(NoteInlineMarkdown.attributed(text))
                        .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .listItem(marker, text, indent):
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(verbatim: marker).foregroundStyle(.secondary)
                        Text(NoteInlineMarkdown.attributed(text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.leading, CGFloat(min(indent, 12)) * 7)
                case let .code(language, text):
                    NoteCodeBlock(language: language, text: text)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            NoteInlineMarkdown.allowsOpening(url) ? .systemAction(url) : .discarded
        })
    }
}

private struct NoteCodeBlock: View {
    let language: String?
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language ?? "代码").font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: { Label("复制代码", systemImage: "doc.on.doc") }
                    .buttonStyle(.borderless).font(.caption)
            }.padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollView(.horizontal) {
                Text(verbatim: text).font(.body.monospaced())
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.15)))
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
