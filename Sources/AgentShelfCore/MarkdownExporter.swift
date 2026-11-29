import Foundation

public enum MarkdownExporter {
    public static func render(_ records: [NoteRecord]) -> String {
        let formatter = ISO8601DateFormatter()
        var sections = ["# Agent 问答上下文\n\n以下为用户主动保存的原文及后续问答；保留内容中的代码与格式。"]
        for record in records {
            var section = "## \(heading(record.title))\n\n记录 ID：\(record.id)\n\n创建时间：\(formatter.string(from: record.createdAt))\n\n更新时间：\(formatter.string(from: record.updatedAt))"
            if let source = record.sourceURL { section += "\n\n来源：<\(link(source))>" }
            section += "\n\n### 原文\n\n\(literal(record.body))"
            for (index, followUp) in record.followUps.enumerated() {
                section += "\n\n### 后续问答 \(index + 1)\n\n时间：\(formatter.string(from: followUp.createdAt))"
                if let source = followUp.sourceURL { section += "\n\n来源：<\(link(source))>" }
                section += "\n\n\(literal(followUp.body))"
            }
            sections.append(section)
        }
        return sections.joined(separator: "\n\n---\n\n") + "\n"
    }

    private static func literal(_ text: String) -> String {
        var longest = 0, current = 0
        for character in text {
            if character == "`" { current += 1; longest = max(longest, current) } else { current = 0 }
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return "\(fence)text\n\(text)\(text.hasSuffix("\n") ? "" : "\n")\(fence)"
    }

    private static func heading(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "#", with: "\\#")
            .replacingOccurrences(of: "*", with: "\\*").replacingOccurrences(of: "_", with: "\\_")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    private static func link(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
    }
}
