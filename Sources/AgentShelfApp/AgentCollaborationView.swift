// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AgentShelfCore
import AgentShelfMedia

struct AgentCopyInput: Equatable {
    enum Mode: String, CaseIterable, Identifiable { case append, replace; var id: String { rawValue } }
    var title = ""
    var body = ""
    var topics: [String] = []
    var mode = Mode.append
    func patch(existing: PublicationDraft) -> MediaJSON {
        let nextBody: String, nextTitle: String, nextTopics: [String]
        if mode == .append {
            nextBody = [existing.body, body].filter { !$0.isEmpty }.joined(separator: "\n\n")
            nextTitle = existing.title.isEmpty ? title : existing.title
            var seen = Set<String>()
            nextTopics = (existing.topics + topics).filter { seen.insert($0).inserted }
        } else { nextBody = body; nextTitle = title; nextTopics = topics }
        return .object(["title": .string(nextTitle), "body": .string(nextBody), "topics": .array(nextTopics.map(MediaJSON.string))])
    }
}

@MainActor
final class AgentCollaborationModel: ObservableObject {
    enum Sheet: String, Identifiable { case text, connection, usage, importPackage; var id: String { rawValue } }
    @Published var sheet: Sheet?
    @Published var input = AgentCopyInput()
    @Published private(set) var working = false
    @Published private(set) var cancelRequested = false
    @Published var error: String?
    @Published private(set) var notice: String?
    @Published private(set) var usageSnapshot: AgentUsageSnapshot?
    @Published private(set) var usageLoading = false
    @Published private(set) var usageWarning = false
    @Published private(set) var interfaceCheck: LocalAgentInterfaceCheck?
    @Published private(set) var inspectedPackage: MediaJSON?
    @Published private(set) var packageURL: URL?
    weak var workspace: CreativeWorkspaceModel?
    let gateway: AgentGateway
    let usage: AgentUsageStore
    let helperURL: URL
    private struct RunningOperation {
        let token: UUID
        let cancel: () -> Void
        let wait: () async -> Void
    }
    private var activeOperation: RunningOperation?

    convenience init(workspace: CreativeWorkspaceModel) {
        let usage = AgentUsageStore()
        let service = CreativeAgentService(library: workspace.library, projects: workspace.store, publications: workspace.publication.store)
        let exchange = AgentExchangeService(library: workspace.library, projects: workspace.store, publications: workspace.publication.store)
        self.init(workspace: workspace, gateway: AgentGateway(service: service, exchange: exchange, usage: usage), usage: usage)
    }
    init(workspace: CreativeWorkspaceModel, gateway: AgentGateway, usage: AgentUsageStore, helperURL: URL? = nil) {
        self.workspace = workspace; self.gateway = gateway; self.usage = usage
        self.helperURL = helperURL ?? Self.bundledHelper()
    }
    private static func bundledHelper() -> URL {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agentshelf")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.standardizedFileURL }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let candidates = [executable.deletingLastPathComponent().appendingPathComponent("agentshelf"),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/debug/agentshelf")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }?.resolvingSymlinksInPath() ?? bundled.standardizedFileURL
    }
    var configurationJSON: String {
        let configuration: [String: Any] = ["mcpServers": ["AgentShelf": [
            "command": helperURL.path, "args": ["mcp"],
            "env": ["AGENTSHELF_DATA_DIRECTORY": AppPaths.applicationSupport.path,
                    "AGENTSHELF_CACHE_DIRECTORY": AppPaths.cacheDirectory.path]
        ]]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: configuration, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let value = String(data: bytes, encoding: .utf8) else { return "" }
        return value
    }
    struct LocalAgentInterfaceCheck {
        let version: String
        let toolCount: Int
        let mcpCalls: Int
        let lastMCPUse: Date?
        let usageEnabled: Bool
    }
    func checkLocalInterface() async {
        interfaceCheck = nil
        do {
            try await operation { [self] in
                guard helperURL.isFileURL, FileManager.default.isExecutableFile(atPath: helperURL.path),
                      (try? helperURL.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                    throw MediaError.invalid("内置 CLI 不可执行；请打开完整的 AgentShelf.app，或先完成本机构建。")
                }
                let capabilities = try await gateway.invoke("get_capabilities", arguments: .object([:]), transport: "gui")
                guard case .object(let fields) = capabilities, case .string(let version) = fields["version"] else {
                    throw MediaError.invalid("本机接口未返回有效的版本信息。")
                }
                let snapshot = try await usage.snapshot(tools: AgentGateway.tools().map(\.name))
                let records = snapshot.tools.flatMap(\.transports).filter { $0.transport == "mcp" }
                interfaceCheck = LocalAgentInterfaceCheck(version: version, toolCount: AgentGateway.tools().count,
                    mcpCalls: records.reduce(0) { $0 + $1.calls }, lastMCPUse: records.compactMap(\.lastUsed).max(), usageEnabled: snapshot.enabled)
                notice = "本机业务接口检查通过；这不表示外部 MCP 客户端已经连接。"
            }
        } catch { show(error) }
    }
    func copyConfiguration() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(configurationJSON, forType: .string)
        notice = "已复制本机 stdio MCP 配置；没有修改其他应用设置。"
    }
    func openTextImport() {
        input = AgentCopyInput(body: NSPasteboard.general.string(forType: .string) ?? "")
        error = nil; notice = nil; sheet = .text
    }
    func loadTextFile() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.plainText, .text]; panel.canChooseDirectories = false
        panel.message = "读取 UTF-8 文案后可编辑，再明确选择追加或替换。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let text = String(data: try MediaFiles.read(url), encoding: .utf8) else { throw MediaError.invalid("文案文件需要 UTF-8 编码。") }
            input.body = text; error = nil
        } catch { show(error) }
    }
    /// One native request owns its cancellation and cleanup until its task ends.
    func operation<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        guard !working, let workspace, !workspace.busy else { throw MediaError.invalid("请先结束当前项目操作。") }
        let token = UUID()
        working = true; cancelRequested = false; workspace.agentWorking = true; error = nil; notice = nil
        let job = Task { @MainActor [self] in
            defer {
                if activeOperation?.token == token {
                    activeOperation = nil; working = false; cancelRequested = false; workspace.agentWorking = false
                }
            }
            try Task.checkCancellation()
            let result = try await body()
            // Preserve a completed receipt even after late cancellation.
            usageWarning = await gateway.lastUsageRecordingError != nil
            return result
        }
        activeOperation = RunningOperation(token: token, cancel: { job.cancel() }, wait: { _ = try? await job.value })
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }
    func cancelAndWait() async {
        guard let active = activeOperation else { return }
        cancelRequested = true; active.cancel()
        await active.wait()
    }
    func prepareForTermination() async { await cancelAndWait() }
    func importCopy() async {
        do {
            try await operation { [self] in
                guard let workspace else { throw MediaError.notFound }
                if workspace.current == nil { await workspace.create() }
                try await workspace.flush()
                guard let project = workspace.current, let draft = workspace.publication.draft else { throw MediaError.notFound }
                let projectID = project.id
                _ = try await gateway.invoke("update_draft", arguments: .object([
                    "draft_id": .string(draft.id), "expected_revision": .number(Double(draft.revision)), "patch": input.patch(existing: draft)
                ]), transport: "gui")
                do { try await workspace.refreshAfterAgentWrite(projectID: projectID) }
                catch { notice = "文案已保存，但界面重新读取未完成；请读取 Agent 更新，不要重复追加。"; throw error }
                workspace.page = .publication
                notice = input.mode == .append ? "已追加 Agent 文案，原有内容保留。" : "已按您的选择替换文案，素材引用保持不变。"
                sheet = nil
            }
        } catch { show(error) }
    }
    func createDraft(platform: PublicationPlatform, format: PublicationFormat) async {
        do {
            try await operation { [self] in
                guard let workspace else { throw MediaError.notFound }
                try await workspace.flush()
                guard let project = workspace.current else { throw MediaError.invalid("请先新建创作项目。") }
                _ = try await gateway.invoke("create_draft", arguments: .object([
                    "project_id": .string(project.id), "expected_revision": .number(Double(project.revision)),
                    "platform": .string(platform.rawValue), "format": .string(format.rawValue),
                    "title": .string(project.title), "body": .string("")
                ]), transport: "gui")
                do { try await workspace.refreshAfterAgentWrite(projectID: project.id) }
                catch { notice = "新草稿已保存，但界面重新读取未完成；请读取 Agent 更新，不要重复新建。"; throw error }
                workspace.page = .publication; notice = "已为当前项目新增\(platform.title)\(format.title)草稿。"
            }
        } catch { show(error) }
    }
    func readUpdates() async {
        do {
            try await operation { [self] in
                guard let workspace else { throw MediaError.notFound }
                try await workspace.flush()
                let result = try await gateway.invoke("list_projects", arguments: .object([:]), transport: "gui")
                guard case .object(let object) = result, let projectList = object["projects"] else { throw MediaError.invalid("本机接口没有返回项目目录。") }
                let projects = try projectList.decode([CreativeProject].self)
                if let projectID = workspace.current?.id {
                    _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(projectID)]), transport: "gui")
                }
                try await workspace.reloadAgentUpdates(discoveredProjects: projects)
                notice = projects.isEmpty ? "尚未发现创作项目，可以新建或导入 Agent 项目包。" : "已刷新项目目录并读取 CLI / Agent 保存的内容。"
            }
        } catch { show(error) }
    }
    func copyHandoff() async {
        do {
            try await operation { [self] in
                guard let workspace else { throw MediaError.notFound }
                try await workspace.flush()
                guard let project = workspace.current else { throw MediaError.invalid("请先新建创作项目。") }
                _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(project.id)]), transport: "gui")
                let text = handoffText(project: project)
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                notice = "已复制项目交接说明和本机 MCP 配置。"
            }
        } catch { show(error) }
    }
    func handoffText(project: CreativeProject) -> String {
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let prefix = "env AGENTSHELF_DATA_DIRECTORY=" + quote(AppPaths.applicationSupport.path) +
                     " AGENTSHELF_CACHE_DIRECTORY=" + quote(AppPaths.cacheDirectory.path) + " " + quote(helperURL.path)
        let request = "{\"project_id\":\"\(project.id)\"}"
        let parameters = quote(request)
        return """
        请先通过统一 Agent 接口读取项目、素材及准确修订，再修改。保留原件，不覆盖较新的编辑，不自动发布。
        项目：\(project.title)
        ID：\(project.id)
        当前修订：\(project.revision)
        读取项目（计入本机接口统计）：
        printf '%s\\n' \(parameters) | \(prefix) agent call get_project --stdin --json
        读取素材：
        printf '%s\\n' \(parameters) | \(prefix) agent call list_assets --stdin --json
        发现接口：\(prefix) agent list-tools --json
        使用返回的工具参数和 expected_revision 写入；不要把旧修订改成新值来绕过冲突。
        若使用 MCP，请在目标 Agent 应用中添加以下本机 stdio 配置。不会自动修改外部应用，也不是远程文件服务器。
        \(configurationJSON)
        """
    }
    func chooseProjectImport() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.message = "选择 .agentshelf 项目目录或其 manifest.json；会先检查，导入为新副本。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await inspectPackage(at: url) }
    }
    func inspectPackage(at url: URL) async {
        do {
            try await operation { [self] in
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                inspectedPackage = try await gateway.invoke("inspect_project", arguments: .object(["path": .string(url.path)]), transport: "gui")
                packageURL = url; sheet = .importPackage
            }
        } catch { show(error) }
    }
    func importInspectedPackage() async {
        do {
            try await operation { [self] in
                guard let workspace, let packageURL else { throw MediaError.notFound }
                try await workspace.flush()
                let access = packageURL.startAccessingSecurityScopedResource(); defer { if access { packageURL.stopAccessingSecurityScopedResource() } }
                let result = try await gateway.invoke("import_project", arguments: .object(["path": .string(packageURL.path)]), transport: "gui")
                guard case .object(let object) = result, let projectJSON = object["project"] else { throw MediaError.invalid("项目副本已导入，但返回信息不完整；请从项目目录重新读取。") }
                let project = try projectJSON.decode(CreativeProject.self)
                do { try await workspace.adoptAgentProject(project) }
                catch { notice = "新项目副本已导入，但打开未完成；请从项目目录读取，不要重复导入。"; throw error }
                sheet = nil; notice = "已打开新项目副本，原项目未覆盖。"
            }
        } catch { show(error) }
    }
    func chooseExport(publication: Bool) {
        guard !working, workspace?.current != nil else { return }
        let panel = NSSavePanel(); panel.canCreateDirectories = true
        panel.title = publication ? "导出发布包（不自动发布）" : "导出可编辑项目给 Agent"
        panel.nameFieldStringValue = publication ? "发布素材包" : "创作项目.agentshelf"
        panel.message = publication ? "保存文案与当前平台素材副本；不会向平台上传。" : "新建包含原件、配方和各平台草稿的项目目录；不会覆盖原项目。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await export(to: url, publication: publication) }
    }
    func export(to url: URL, publication: Bool) async {
        do {
            try await operation { [self] in
                guard let workspace else { throw MediaError.notFound }
                try await workspace.flush()
                guard let project = workspace.current else { throw MediaError.notFound }
                var args: [String: MediaJSON] = ["project_id": .string(project.id), "output": .string(url.path)]
                if publication {
                    guard let draft = workspace.publication.draft, project.allPublicationDraftIDs.contains(draft.id) else { throw MediaError.invalid("请选择当前项目的发布草稿。") }
                    args["draft_id"] = .string(draft.id); args["expected_revision"] = .number(Double(draft.revision))
                } else { args["expected_revision"] = .number(Double(project.revision)) }
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                _ = try await gateway.invoke(publication ? "export_package" : "export_project", arguments: .object(args), transport: "gui")
                notice = publication ? "发布包已导出；尚未向平台发布。" : "可编辑项目包已导出，可交给 Agent 处理后作为副本导入。"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch { show(error) }
    }
    func refreshUsage() async {
        usageLoading = true; defer { usageLoading = false }
        do {
            usageSnapshot = try await usage.snapshot(tools: AgentGateway.tools().map(\.name))
            usageWarning = await gateway.lastUsageRecordingError != nil
        }
        catch { show(error) }
    }
    func setUsageEnabled(_ enabled: Bool) async {
        do { try await usage.setEnabled(enabled); await refreshUsage() } catch { show(error) }
    }
    func clearUsage() async {
        do { try await usage.clear(); await refreshUsage() } catch { show(error) }
    }
    func exportUsage() async {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "AgentShelf接口统计.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try MediaFiles.atomicWrite(try await usage.exportJSON(tools: AgentGateway.tools().map(\.name)), to: url); notice = "已导出本机聚合统计。" }
        catch { show(error) }
    }
    private func show(_ error: Error) {
        let failure = AgentFailure(error)
        if failure.code == "cancelled" {
            self.error = nil
            if notice == nil { notice = "已停止未完成的处理；已完成结果仍保留，请读取 Agent 更新核对。" }
            return
        }
        self.error = failure.message
        if failure.result != nil { notice = "操作已有部分结果，请读取 Agent 更新后核对；不要直接重复写入。" }
    }
    func dismissStatus() { error = nil; notice = nil }
}

struct AgentCollaborationStatusView: View {
    @ObservedObject var model: AgentCollaborationModel
    var body: some View {
        if model.working {
            HStack {
                ProgressView().controlSize(.small)
                Text(model.cancelRequested ? "正在取消 Agent 处理并等待收尾…" : "Agent 协作处理中…").font(.caption)
                Spacer()
                Button("取消处理") { Task { await model.cancelAndWait() } }.disabled(model.cancelRequested)
            }.padding(.horizontal, 12).padding(.vertical, 8)
        } else if model.sheet == nil, let message = model.error ?? model.notice ?? (model.usageWarning ? "操作已完成，但本机接口统计未能写入。" : nil) {
            HStack {
                Text(message).font(.caption).foregroundStyle(model.error == nil ? Color.black : Color.red).textSelection(.enabled)
                Spacer(minLength: 4)
                Button("关闭提示", action: model.dismissStatus).font(.caption)
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}

struct AgentCollaborationMenu: View {
    @ObservedObject var model: AgentCollaborationModel
    var body: some View {
        Menu {
            Button("粘贴 / 导入 Agent 文案…", action: model.openTextImport)
            Button("导入素材…") { model.workspace?.chooseImport() }
            Button("导入 Agent 项目包…", action: model.chooseProjectImport)
            Divider()
            Button("复制交接说明") { Task { await model.copyHandoff() } }.disabled(model.workspace?.current == nil)
            Button("导出项目给 Agent…") { model.chooseExport(publication: false) }.disabled(model.workspace?.current == nil)
            Button("导出发布包…") { model.chooseExport(publication: true) }.disabled(model.workspace?.current == nil)
            Button("读取 Agent 更新") { Task { await model.readUpdates() } }
            Divider()
            Button("连接配置…") { model.sheet = .connection }
            Button("接口使用情况…") { model.sheet = .usage }
        } label: { Label("Agent 协作", systemImage: "person.2") }
        .disabled(model.working)
        .sheet(item: $model.sheet) { sheet in
            Group {
                switch sheet {
                case .text: AgentTextImportView(model: model)
                case .connection: AgentConnectionView(model: model)
                case .usage: AgentUsageView(model: model)
                case .importPackage: AgentPackageReviewView(model: model)
                }
            }.environment(\.isEnabled, true)
        }
    }
}

private struct AgentTextImportView: View {
    @ObservedObject var model: AgentCollaborationModel
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("导入 Agent 文案").font(.headline)
            Text("文案会保存到当前项目的当前平台草稿。素材和其他平台草稿保留。")
                .font(.caption).foregroundStyle(.black)
            BlackPlaceholderTextField("标题（可选）", text: $model.input.title).textFieldStyle(.roundedBorder).disabled(model.working)
            TextEditor(text: $model.input.body).frame(minHeight: 220).overlay(RoundedRectangle(cornerRadius: 6).stroke(.black.opacity(0.2))).disabled(model.working)
            BlackPlaceholderTextField("话题，以空格分隔", text: Binding(get: { model.input.topics.joined(separator: " ") }, set: {
                model.input.topics = $0.split(whereSeparator: \.isWhitespace).map(String.init)
            })).textFieldStyle(.roundedBorder).disabled(model.working)
            Picker("导入方式", selection: $model.input.mode) {
                Text("追加到现有正文").tag(AgentCopyInput.Mode.append)
                Text("替换标题、正文和话题").tag(AgentCopyInput.Mode.replace)
            }.pickerStyle(.segmented).disabled(model.working)
            Text(model.input.mode == .append ? "追加会保留已有标题、合并话题；正文按原样添加到末尾。" : "替换会采用上方填写的三个字段；请确认后保存。")
                .font(.caption).foregroundStyle(.black)
            if let error = model.error { Text(error).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            HStack {
                Button("从文本文件读取…", action: model.loadTextFile).disabled(model.working)
                Spacer()
                Button(model.working ? "取消处理" : "取消") {
                    if model.working { Task { await model.cancelAndWait() } } else { model.sheet = nil }
                }.keyboardShortcut(.cancelAction).disabled(model.cancelRequested)
                Button(model.input.mode == .append ? "保存追加" : "确认替换") { Task { await model.importCopy() } }.keyboardShortcut(.defaultAction).disabled(model.working)
            }
        }.padding(20).frame(width: 620)
    }
}

private struct AgentConnectionView: View {
    @ObservedObject var model: AgentCollaborationModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机 Agent 连接").font(.headline)
            Text("在支持 MCP 的 Agent 应用里添加 stdio 配置。只复制配置，不会自动更改其他应用。")
                .font(.caption).foregroundStyle(.black)
            Text(model.helperURL.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Text("启动参数：mcp").font(.caption)
            Button("检查本机接口") { Task { await model.checkLocalInterface() } }.disabled(model.working)
            if let check = model.interfaceCheck {
                Text("本机业务版本 \(check.version) · 已注册 \(check.toolCount) 个接口").font(.caption)
                Text("已记录 MCP 调用 \(check.mcpCalls) 次 · 最近：" + (check.lastMCPUse?.formatted(date: .abbreviated, time: .shortened) ?? "无记录"))
                    .font(.caption)
                if !check.usageEnabled { Text("统计已停用，最近调用记录可能不完整。").font(.caption) }
                Text("此检测仅验证本机路径与业务接口，不验证外部客户端连接。").font(.caption)
            }
            ScrollView { Text(model.configurationJSON).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 250).padding(10).background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            Text("这是这台 Mac 的文件与项目。远程 Agent 需要导出的项目包，不能直接读取本机绝对路径。")
                .font(.caption).foregroundStyle(.black)
            HStack { Button("复制 MCP 配置", action: model.copyConfiguration); Spacer(); Button("完成") { model.sheet = nil } }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if let notice = model.notice { Text(notice).font(.caption) }
        }.padding(20).frame(width: 610)
    }
}

private struct AgentPackageReviewView: View {
    @ObservedObject var model: AgentCollaborationModel
    private func value(_ key: String) -> String {
        guard let inspected = model.inspectedPackage, case .object(let fields) = inspected, let field = fields[key] else { return "—" }
        switch field { case .string(let text): return text; case .number(let count): return String(Int(count)); default: return "—" }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("导入 Agent 项目副本").font(.headline)
            Text(value("title")).font(.title3)
            Text("原件 \(value("asset_count")) · 文案 \(value("draft_count")) · 成品 \(value("artifact_count"))")
            Text("将创建新的创作项目，保留完整素材与配方。现有项目和原件不会覆盖。")
                .font(.caption).foregroundStyle(.black)
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button(model.working ? "取消处理" : "取消") {
                    if model.working { Task { await model.cancelAndWait() } } else { model.sheet = nil }
                }.disabled(model.cancelRequested)
                Spacer()
                Button("导入为新副本") { Task { await model.importInspectedPackage() } }.keyboardShortcut(.defaultAction).disabled(model.working)
            }
        }.padding(20).frame(width: 480)
    }
}

private struct AgentUsageView: View {
    @ObservedObject var model: AgentCollaborationModel
    @State private var clearConfirmation = false
    private var rows: [AgentToolUsage] { model.usageSnapshot?.tools ?? [] }
    private var used: [AgentToolUsage] { rows.filter { $0.calls > 0 }.sorted { $0.calls > $1.calls } }
    private var unused: [AgentToolUsage] { rows.filter { $0.calls == 0 } }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("接口使用情况").font(.headline); Spacer(); Button("刷新") { Task { await model.refreshUsage() } } }
            Text("仅统计 Agent 接口（CLI / MCP / 协作菜单），不包含全部日常编辑。记录次数、结果与耗时，不记录参数、文案、素材、路径或凭据。")
                .font(.caption).foregroundStyle(.black)
            Toggle("启用本机使用统计", isOn: Binding(get: { model.usageSnapshot?.enabled ?? true }, set: { enabled in Task { await model.setUsageEnabled(enabled) } }))
                .disabled(model.usageSnapshot == nil || model.usageLoading)
            Text("停用仅停止记录，接口仍然可用。").font(.caption).foregroundStyle(.black)
            if let snapshot = model.usageSnapshot {
                Text("开始记录：" + snapshot.startedAt.formatted(date: .abbreviated, time: .shortened) +
                     " · 最近清空：" + (snapshot.resetAt?.formatted(date: .abbreviated, time: .shortened) ?? "尚未清空"))
                    .font(.caption).foregroundStyle(.black)
            }
            if model.usageWarning { Text("部分调用的统计未能写入；已完成的业务操作不会因此重试。").font(.caption).foregroundStyle(.red) }
            if model.usageLoading { ProgressView().controlSize(.small) }
            let calls = rows.reduce(0) { $0 + $1.calls }, successes = rows.reduce(0) { $0 + $1.succeeded }
            HStack(spacing: 24) {
                Text("总调用 \(calls)")
                Text(calls == 0 ? "成功率 —" : "成功率 \(Int(Double(successes) / Double(calls) * 100))%")
                Text("累计 \(seconds(rows.reduce(0) { $0 + $1.totalDuration })) 秒")
            }.font(.subheadline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(used) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.name).font(.system(.subheadline, design: .monospaced))
                            Text("\(row.calls) 次 · 成功 \(row.succeeded) · 失败 \(row.failed) · 取消 \(row.cancelled) · 平均 \(seconds(row.totalDuration / Double(row.calls))) 秒")
                                .font(.caption)
                            Text("成功率 \(String(format: "%.1f", Double(row.succeeded) / Double(row.calls) * 100))% · " + sourceCounts(row)).font(.caption)
                            Text("最近使用：" + (row.lastUsed?.formatted(date: .abbreviated, time: .shortened) ?? "—")).font(.caption)
                            DisclosureGroup("耗时与错误码") {
                                Text("最快 \(seconds(row.minDuration)) 秒 · 最慢 \(seconds(row.maxDuration)) 秒 · 累计 \(seconds(row.totalDuration)) 秒").font(.caption)
                                ForEach(row.errorCodeCounts.keys.sorted(), id: \.self) { code in
                                    Text("\(code)：\(row.errorCodeCounts[code] ?? 0) 次").font(.system(.caption, design: .monospaced))
                                }
                                if row.errorCodeCounts.isEmpty { Text("尚无错误码记录").font(.caption) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                    DisclosureGroup("尚未使用的接口（\(unused.count)）") {
                        ForEach(unused) { Text($0.name).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }.padding(4)
            }.frame(minHeight: 220)
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("清空统计…") { clearConfirmation = true }
                Button("导出统计…") { Task { await model.exportUsage() } }
                Spacer(); Button("完成") { model.sheet = nil }
            }
        }.padding(20).frame(width: 690, height: 530).foregroundStyle(.black)
            .task { await model.refreshUsage() }
            .confirmationDialog("清空本机统计？项目、素材与草稿不受影响。", isPresented: $clearConfirmation) {
                Button("清空统计", role: .destructive) { Task { await model.clearUsage() } }
                Button("取消", role: .cancel) { }
            }
    }
    private func seconds(_ number: Double) -> String { String(format: "%.2f", number) }
    private func sourceCounts(_ row: AgentToolUsage) -> String {
        ["cli", "mcp", "gui"].map { source in
            source.uppercased() + " " + String(row.transports.first { $0.transport == source }?.calls ?? 0)
        }.joined(separator: " · ")
    }
}
