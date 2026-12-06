import AppKit
import Darwin
import Foundation
import AgentShelfCore
import AgentShelfGitHub

@main
struct AgentShelfCLI {
    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            if error is AgentCLIReportedError { exit(1) }
            let message = (error as? LocalizedError)?.errorDescription ?? "操作失败，请检查输入、磁盘空间及目录权限。"
            writeError("错误：\(message)")
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        let (args, databaseURL) = try extractDatabase(arguments)
        guard let command = args.first else { write(help); return }
        if args == ["--help"] || args == ["help"] { write(help); return }
        if args == ["--version"] { write("\(ProductInfo.name) \(ProductInfo.version)\n"); return }
        let rest = Array(args.dropFirst())
        if command == "github" { try await github(rest); return }
        if command == "website" { try await WebsiteCommands.run(rest); return }
        if command == "media" { try await MediaCommands.run(rest); return }
        if command == "content" { try await ContentCommands.run(rest); return }
        if command == "project" { try await CreativeProjectCommands.run(rest); return }
        if command == "agent" { try await AgentCommands.run(rest); return }
        if command == "mcp" { try await AgentCommands.mcp(rest); return }

        // Validate command and arguments before opening or creating a database.
        let options: ParsedArguments
        switch command {
        case "add": options = try ParsedArguments(rest, values: ["--file", "--title", "--source"], flags: ["--stdin", "--clipboard"])
        case "append": options = try ParsedArguments(rest, values: ["--file", "--source"], flags: ["--stdin", "--clipboard"])
        case "list": options = try ParsedArguments(rest, values: ["--search", "--limit", "--offset"], flags: ["--json"])
        case "show": options = try ParsedArguments(rest, values: [], flags: ["--json"])
        case "edit": options = try ParsedArguments(rest, values: ["--file", "--title", "--source"], flags: ["--stdin", "--clear-source"])
        case "export": options = try ParsedArguments(rest, values: ["--output"], flags: ["--all"])
        case "delete": options = try ParsedArguments(rest, values: [], flags: [])
        default: throw CLIError("未知命令，请运行 agentshelf --help。")
        }
        let store = try NoteStore(databaseURL: databaseURL ?? AppPaths.databaseURL)
        switch command {
        case "add":
            try options.requirePositionals(0)
            let body = try readInput(options)
            let record = try await store.create(body: body, title: options.values["--title"], sourceURL: options.values["--source"])
            write("\(record.id)\n")
        case "append":
            try options.requirePositionals(1)
            let body = try readInput(options)
            let record = try await store.append(id: options.positionals[0], body: body, sourceURL: options.values["--source"])
            write("\(record.id)\n")
        case "list":
            try options.requirePositionals(0)
            let limit = try integer(options.values["--limit"], default: 200, range: 1...1000)
            let offset = try integer(options.values["--offset"], default: 0, range: 0...Int.max)
            let notes = try await store.list(search: options.values["--search"] ?? "", limit: limit, offset: offset)
            if options.has("--json") { try writeJSON(notes) }
            else {
                for note in notes {
                    write("\(note.id)\t\(date(note.updatedAt))\t\(singleLine(note.title))\t后续问答：\(note.followUpCount)\n")
                }
            }
        case "show":
            try options.requirePositionals(1)
            let note = try await store.record(id: options.positionals[0])
            if options.has("--json") { try writeJSON(note) }
            else { write(MarkdownExporter.render([note])) }
        case "edit":
            try options.requirePositionals(1)
            try options.rejectTogether(["--source", "--clear-source"])
            try options.rejectTogether(["--file", "--stdin"])
            guard !options.values.isEmpty || !options.flags.isEmpty else { throw CLIError("edit 需要正文输入、--title、--source 或 --clear-source。") }
            let current = try await store.record(id: options.positionals[0])
            let body = options.has("--file") || options.has("--stdin") ? try readInput(options) : current.body
            let source = options.has("--clear-source") ? nil : options.values["--source"] ?? current.sourceURL
            let record = try await store.update(id: current.id, title: options.values["--title"] ?? current.title, body: body, sourceURL: source, expectedUpdatedAt: current.updatedAt)
            write("\(record.id)\n")
        case "export":
            if options.has("--all") && !options.positionals.isEmpty { throw CLIError("--all 不能与记录 ID 同时使用。") }
            guard options.has("--all") || !options.positionals.isEmpty else { throw CLIError("请指定至少一个记录 ID，或显式使用 --all。") }
            guard Set(options.positionals).count == options.positionals.count else { throw CLIError("记录 ID 不能重复。") }
            var ids = options.positionals
            if options.has("--all") {
                var offset = 0
                repeat {
                    let page = try await store.list(limit: 1000, offset: offset)
                    ids.append(contentsOf: page.map(\.id))
                    offset += page.count
                    if page.count < 1000 { break }
                } while true
                var seen = Set<String>()
                ids = ids.filter { seen.insert($0).inserted }
            }
            guard !ids.isEmpty else { throw CLIError("没有可导出的记录。") }
            var records: [NoteRecord] = []
            for id in ids { records.append(try await store.record(id: id)) }
            let content = MarkdownExporter.render(records)
            if let output = options.values["--output"] {
                do { try Data(content.utf8).write(to: fileURL(output), options: .atomic) }
                catch { throw CLIError("无法写入导出文件，请检查目标目录和文件权限。") }
            } else { write(content) }
        case "delete":
            try options.requirePositionals(1)
            try await store.delete(id: options.positionals[0])
            write("\(options.positionals[0])\n")
        default: break
        }
    }

    private static func github(_ args: [String]) async throws {
        guard let action = args.first else { throw CLIError("github 需要 status、list 或 show 子命令。") }
        let options: ParsedArguments
        switch action {
        case "status": options = try ParsedArguments(Array(args.dropFirst()), values: [], flags: ["--json"])
        case "list": options = try ParsedArguments(Array(args.dropFirst()), values: ["--repo", "--branch"], flags: ["--json"])
        case "show": options = try ParsedArguments(Array(args.dropFirst()), values: ["--repo", "--branch", "--sha"], flags: ["--json"])
        default: throw CLIError("未知 GitHub 子命令，请运行 agentshelf --help。")
        }
        try options.requirePositionals(0)
        let service = GitHubService()
        if action == "status" {
            let connection = await service.connectionStatus()
            if options.has("--json") { try writeJSON(ConnectionOutput(isConnected: connection.isConnected, message: connection.message)) }
            else { write("\(connection.message)\n") }
            if !connection.isConnected { throw CLIError(connection.message) }
            return
        }
        guard let repository = options.values["--repo"], !repository.isEmpty else { throw CLIError("需要 --repo owner/repository。") }
        let branch = options.values["--branch"] ?? "main"
        if action == "list" {
            do { try printSnapshot(await service.recent(repository: repository, branch: branch), json: options.has("--json")) }
            catch {
                if let cached = await service.cached(repository: repository, branch: branch) {
                    writeError("刷新失败，以下为本机缓存；上次刷新：\(date(cached.refreshedAt))")
                    try printSnapshot(cached, json: options.has("--json"))
                }
                throw error
            }
            return
        }
        guard var sha = options.values["--sha"], !sha.isEmpty else { throw CLIError("需要 --sha SHA，或 --sha latest。") }
        if sha == "latest" {
            let snapshot = try await service.recent(repository: repository, branch: branch)
            guard let latest = snapshot.commits.first else { throw CLIError("该仓库分支没有可查看的提交。") }
            sha = latest.sha
        } else if options.has("--branch") {
            throw CLIError("--branch 仅用于 github list 或 github show --sha latest。")
        }
        do { try printDetail(await service.detail(repository: repository, sha: sha), json: options.has("--json")) }
        catch {
            if let cached = await service.cachedDetail(repository: repository, sha: sha) {
                writeError("请求失败，以下为此前保存的提交详情缓存。")
                try printDetail(cached, json: options.has("--json"))
            }
            throw error
        }
    }

    private static func printSnapshot(_ snapshot: GitHubSnapshot, json: Bool) throws {
        if json { try writeJSON(snapshot); return }
        write("\(snapshot.repository) · \(snapshot.branch)\n刷新时间：\(date(snapshot.refreshedAt))\n")
        if snapshot.commits.isEmpty { write("没有提交。\n") }
        for commit in snapshot.commits {
            write("\(commit.shortSHA)\t\(date(commit.date))\t\(singleLine(commit.title))\n\(commit.htmlURL)\n")
        }
    }

    private static func printDetail(_ detail: CommitDetail, json: Bool) throws {
        if json { try writeJSON(detail); return }
        let commit = detail.summary
        write("\(commit.sha)\n\(commit.message)\n\n\(commit.authorName) · \(date(commit.date))\n\(commit.htmlURL)\n\n涉及文件（\(detail.files.count)）：\n")
        for file in detail.files { write("\(file.status)\t+\(file.additions) -\(file.deletions)\t\(file.filename)\n") }
        if detail.filesTruncated { write("文件数量达到 API 显示上限，请打开 GitHub 原页查看。\n") }
    }

    private static func readInput(_ options: ParsedArguments) throws -> String {
        try options.rejectTogether(["--file", "--stdin", "--clipboard"])
        if options.has("--clipboard") {
            guard let text = NSPasteboard.general.string(forType: .string) else { throw CLIError("剪贴板中没有纯文本。") }
            guard text.utf8.count <= NoteError.maximumTextBytes else { throw NoteError.textTooLarge }
            return text
        }
        let handle: FileHandle
        let shouldClose: Bool
        if let path = options.values["--file"] {
            do { handle = try FileHandle(forReadingFrom: fileURL(path)); shouldClose = true }
            catch { throw CLIError("无法读取输入文件，请检查路径和权限。") }
        } else {
            guard isatty(STDIN_FILENO) == 0 else { throw CLIError("请通过管道输入文本，或指定 --file / --clipboard。") }
            handle = .standardInput
            shouldClose = false
        }
        defer { if shouldClose { try? handle.close() } }
        var data = Data()
        do {
            while let chunk = try handle.read(upToCount: min(64 * 1024, NoteError.maximumTextBytes - data.count + 1)), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= NoteError.maximumTextBytes else { throw NoteError.textTooLarge }
            }
        } catch let error as NoteError { throw error }
        catch { throw CLIError("读取文本失败，请检查文件或标准输入。") }
        guard let text = String(data: data, encoding: .utf8) else { throw CLIError("输入必须是有效的 UTF-8 文本。") }
        return text
    }

    private static func extractDatabase(_ args: [String]) throws -> ([String], URL?) {
        let valueOptions: Set<String> = ["--file", "--title", "--source", "--search", "--limit", "--offset", "--output", "--repo", "--branch", "--sha", "--message"]
        var remaining: [String] = [], database: URL?, index = 0
        while index < args.count {
            let token = args[index]
            if token == "--database" {
                guard database == nil else { throw CLIError("--database 不能重复。") }
                guard index + 1 < args.count, !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--") else { throw CLIError("--database 需要路径。") }
                database = fileURL(args[index + 1]); index += 2
            } else {
                remaining.append(token); index += 1
                if valueOptions.contains(token), index < args.count {
                    remaining.append(args[index]); index += 1
                }
            }
        }
        return (remaining, database)
    }

    private static func integer(_ value: String?, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let value else { return fallback }
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let number = Int(value), range.contains(number) else {
            throw CLIError("--limit 需为 1–1000 的整数；--offset 需为非负整数。")
        }
        return number
    }

    private static func fileURL(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL }
    private static func date(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
    private static func singleLine(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\t", with: " ") }
    private static func write(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }
    private static func writeError(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
    private static func writeJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        write("\n")
    }

    private struct ConnectionOutput: Encodable { let isConnected: Bool; let message: String }

    private static let help = """
    \(ProductInfo.name) \(ProductInfo.version) — 网页、媒体编辑与本机问答记录

    用法：agentshelf [--database PATH] COMMAND [OPTIONS]
      --help                         显示帮助
      --version                      显示版本
      --database PATH                指定问答数据库（也可放在子命令参数中）

    网站编辑与 Agent 交接：
      website drafts [--all] [--json]
      website show ID [--json]
      website context ID
      website submit ID [--message 'docs: update website copy'] [--json]
      website status ID [--json]
      website --help                 显示网站草稿命令说明
      project --help                 显示共享创作项目命令
      media --help                   显示图片、视频与成品命令
      content --help                 显示社交文案与素材包命令
      agent --help                   显示 Agent 工具、JSON 调用与使用统计
      mcp [stdio]                    启动本机 MCP stdio 服务

    问答记录：
      add [--file PATH|--stdin|--clipboard] [--title TITLE] [--source URL]
      append ID [--file PATH|--stdin|--clipboard] [--source URL]
      list [--search TEXT] [--limit 1..1000] [--offset N] [--json]
      show ID [--json]
      edit ID [--file PATH|--stdin] [--title TITLE] [--source URL|--clear-source]
      export ID... [--output PATH]
      export --all [--output PATH]
      delete ID

    add / append 默认读取 stdin；文本须为 UTF-8，单次最多 10 MiB。
    edit 未指定正文输入时保留原文；来源仅支持 http/https，留空或 --clear-source 可移除。
    add / append / edit / delete 成功输出记录 ID；export 默认输出 Markdown。
    list 默认最多 200 条；JSON 日期为 ISO 8601。

    GitHub：
      github status [--json]
      github list --repo OWNER/REPO [--branch BRANCH] [--json]
      github show --repo OWNER/REPO --sha SHA [--json]
      github show --repo OWNER/REPO --sha latest [--branch BRANCH] [--json]

    分支默认为 main；SHA 为 7–40 位十六进制。GitHub 需要安装 gh 并运行 gh auth login。
    刷新失败时可输出已有缓存，但仍返回非零退出码，并在 stderr 标明缓存。

    """
}

private struct CLIError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ParsedArguments {
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []

    init(_ args: [String], values allowedValues: Set<String>, flags allowedFlags: Set<String>) throws {
        var index = 0
        while index < args.count {
            let token = args[index]
            if allowedValues.contains(token) {
                guard values[token] == nil else { throw CLIError("同一参数不能重复。") }
                guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else { throw CLIError("参数缺少值，请运行 agentshelf --help。") }
                values[token] = args[index + 1]; index += 2
            } else if allowedFlags.contains(token) {
                guard flags.insert(token).inserted else { throw CLIError("同一参数不能重复。") }
                index += 1
            } else if token.hasPrefix("-") {
                throw CLIError("未知参数，请运行 agentshelf --help 查看支持的参数。")
            } else {
                positionals.append(token); index += 1
            }
        }
    }
    func has(_ name: String) -> Bool { flags.contains(name) || values[name] != nil }
    func requirePositionals(_ count: Int) throws {
        guard positionals.count == count else { throw CLIError("记录 ID 或位置参数数量不正确，请运行 agentshelf --help。") }
    }
    func rejectTogether(_ names: [String]) throws {
        guard names.filter(has).count <= 1 else { throw CLIError("输入选项互相冲突，请只选择一种输入方式或来源选项。") }
    }
}
