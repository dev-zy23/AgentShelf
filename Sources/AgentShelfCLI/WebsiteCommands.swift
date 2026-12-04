import Foundation
import AgentShelfCore
import AgentShelfWebsite
import AgentShelfGitHub

/// Agent handoff uses the same documents and sources as the graphical editor.
enum WebsiteCommands {
    static func run(_ args: [String]) async throws {
        guard let command = args.first, command != "--help", command != "help" else { write(help); return }
        let options: ParsedArguments
        switch command {
        case "drafts": options = try ParsedArguments(Array(args.dropFirst()), values: [], flags: ["--json", "--all"])
        case "show", "status", "context": options = try ParsedArguments(Array(args.dropFirst()), values: [], flags: ["--json"])
        case "submit": options = try ParsedArguments(Array(args.dropFirst()), values: ["--message"], flags: ["--json"])
        default: throw WebsiteCommandError("未知 website 子命令，请运行 agentshelf website --help。")
        }
        let store = WebsiteDraftStore()
        if command == "drafts" {
            try options.requirePositionals(0)
            let values = try await store.list().filter { options.has("--all") || $0.hasChanges }
            if options.has("--json") { try json(values) }
            else if values.isEmpty { write("没有待处理的网站草稿。\n") }
            else {
                for item in values { write("\(item.id)\t\(item.location.displayName)\t\(item.hasChanges ? "待写回" : "已写回")\t\(item.savedAt.ISO8601Format())\n") }
            }
            return
        }
        try options.requirePositionals(1)
        let draft = try await store.draft(id: options.positionals[0])
        switch command {
        case "show":
            if options.has("--json") { try json(draft) }
            else {
                write("草稿：\(draft.id)\n来源：\(draft.location.displayName)\n内容文件：\(draft.contentPath)\n基准版本：\(draft.baseRevision)\n保存时间：\(draft.savedAt.ISO8601Format())\n\n")
                let document = try WebsiteDocument(content: draft.content, originalContent: draft.baseContent)
                for change in document.changes() { write("\(change.label)\n原文：\(change.oldValue)\n修改：\(change.newValue)\n\n") }
                if !document.isChanged { write("没有尚未写回的文案改动。\n") }
            }
        case "context":
            let text = "我已保存网站文案草稿，请检查改动后写回来源并跟进发布。\n草稿ID：\(draft.id)\n来源：\(draft.location.displayName)\n读取：agentshelf website show \(draft.id) --json\n提交：agentshelf website submit \(draft.id) --json\n状态：agentshelf website status \(draft.id) --json\n本地项目写回后，仍需按项目配置完成Git提交与部署。\n"
            if options.has("--json") { try json(["context": text]) } else { write(text) }
        case "submit":
            let source = try source(for: draft.location)
            if !draft.hasChanges {
                guard let receipt = draft.receipt else { throw WebsiteCommandError("这份草稿没有待写回的文案。") }
                if options.has("--json") { try json(receipt) } else { printReceipt(receipt, alreadyPresent: true) }
                return
            }
            let document = try WebsiteDocument(content: draft.content, originalContent: draft.baseContent)
            try document.validateForSaving()
            guard try document.encodedContent() == draft.content else { throw WebsiteSourceError.badDraft }
            let message = options.values["--message"] ?? "docs: update website copy"
            guard message.range(of: #"^[a-z]+(?:\([a-z0-9_-]+\))?: [^\r\n]+$"#, options: .regularExpression) != nil else {
                throw WebsiteCommandError("提交说明请使用 type: summary 格式，例如 docs: update website copy。")
            }
            let result: WebsiteSaveReceipt
            var alreadyPresent = false
            do { result = try await source.save(content: draft.content, expectedRevision: draft.baseRevision, baseline: draft.baseWriteBaseline, message: message) }
            catch WebsiteSourceError.changed {
                // A previous timed-out write may already contain this exact draft.
                // Read and compare instead of creating a duplicate commit blindly.
                let current = try await source.load()
                let compare = try? WebsiteDocument(content: current.content, originalContent: draft.content)
                guard compare?.isChanged == false else { throw WebsiteSourceError.changed }
                let advanced = UniversalWebsitePublication.requiresBundle(content: draft.content)
                if advanced {
                    let package = try await UniversalWebsitePublication.build(snapshot: current, content: draft.content)
                    guard package.files.allSatisfy({ path, data in
                        path == package.contentRelativePath ? data == Data(current.content.utf8) : current.resources[path] == data
                    }) else { throw WebsiteSourceError.changed }
                }
                let commitURL: URL?
                if let repository = draft.location.repository, let sha = current.headRevision { commitURL = URL(string: "https://github.com/\(repository)/commit/\(sha)") }
                else { commitURL = nil }
                result = WebsiteSaveReceipt(location: draft.location, revision: current.revision, commitSHA: current.headRevision, commitURL: commitURL,
                    writeBaseline: advanced ? WebsiteWriteBaseline(snapshot: current) : nil)
                alreadyPresent = true
            }
            do { _ = try await store.markSubmitted(id: draft.id, expectedContent: draft.content, receipt: result) }
            catch {
                do {
                    let latest = try await store.draft(id: draft.id)
                    _ = try await store.rebasePendingAfterSubmission(id: draft.id, expectedContent: latest.content,
                        expectedBaseRevision: draft.baseRevision, submittedContent: draft.content, receipt: result)
                } catch {
                    let warning = "来源已保存，但本机草稿随后有新编辑；新草稿未被覆盖。\n"
                    try FileHandle.standardError.write(contentsOf: Data(warning.utf8))
                }
            }
            if options.has("--json") { try json(result) } else { printReceipt(result, alreadyPresent: alreadyPresent) }
        case "status":
            let status: WebsitePublicationStatus
            if draft.hasChanges { status = WebsitePublicationStatus(state: .draft, message: "当前草稿尚有未写回的文字，不属于上一次提交的发布结果。请先核对并提交这份草稿。") }
            else if let receipt = draft.receipt { status = try await source(for: draft.location).publicationStatus(receipt: receipt) }
            else { status = WebsitePublicationStatus(state: .notConfigured, message: "草稿尚未写回来源。请先核对并提交文案。") }
            if options.has("--json") { try json(status) }
            else { write("\(status.state.rawValue)：\(status.message)\n"); if let url = status.detailsURL { write(url.absoluteString + "\n") } }
            if status.state == .failed { throw WebsiteCommandError("网站发布失败，请检查上方流程链接；不要把提交成功当作上线成功。") }
        default: break
        }
    }

    private static func source(for location: WebsiteLocation) throws -> any WebsiteProjectSource {
        switch location.kind {
        case .github:
            guard let account = location.accountID, let repository = location.repository, let branch = location.branch else { throw WebsiteSourceError.badDraft }
            return GitHubWebsiteSource(accountID: account, repository: repository, branch: branch)
        case .folder:
            guard let path = location.directoryPath else { throw WebsiteSourceError.badDraft }
            return LocalFolderWebsiteSource(directory: URL(fileURLWithPath: path))
        }
    }

    private static func printReceipt(_ receipt: WebsiteSaveReceipt, alreadyPresent: Bool) {
        write((alreadyPresent ? "来源已包含这份文案：" : "已写回来源：") + receipt.location.displayName + "\n")
        if let sha = receipt.commitSHA { write("GitHub提交：\(sha)\n网站发布请继续检查状态。\n") }
        else { write("本地项目已更新；Git提交与部署仍需按项目配置继续处理。\n") }
        if let url = receipt.commitURL { write(url.absoluteString + "\n") }
    }

    private static func json<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(value); data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
    private static func write(_ value: String) { try? FileHandle.standardOutput.write(contentsOf: Data(value.utf8)) }
    private static let help = """
    网站草稿与 Agent 接手：
      agentshelf website drafts [--all] [--json]
      agentshelf website show ID [--json]
      agentshelf website context ID [--json]
      agentshelf website submit ID [--message 'docs: update website copy'] [--json]
      agentshelf website status ID [--json]

    submit 写回草稿来源：GitHub创建文案提交；本地文件夹保存正式文案。
    所有写入核对基准版本，冲突/不确定结果保留草稿，不强制覆盖。
    status 检查对应提交的发布工作流，不会把提交成功当作网站上线。
    \n
    """
}

private struct WebsiteCommandError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
