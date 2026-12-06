import Foundation
import Darwin
import AgentShelfMedia

struct AgentCLIReportedError: Error {}

enum AgentCommands {
    static func run(_ args: [String], gateway: AgentGateway = AgentGateway(), usage: AgentUsageStore = AgentUsageStore()) async throws {
        do { try await execute(args, gateway: gateway, usage: usage) }
        catch {
            if args.contains("--json") {
                let payload = try JSONEncoder().encode(AgentFailure(error))
                try FileHandle.standardError.write(contentsOf: payload + Data([10]))
                throw AgentCLIReportedError()
            }
            throw error
        }
    }
    private static func execute(_ args: [String], gateway: AgentGateway, usage: AgentUsageStore) async throws {
        guard let command = args.first, command != "--help", command != "help" else { print(help); return }
        switch command {
        case "list-tools":
            let options = try ParsedArguments(Array(args.dropFirst()), values: [], flags: ["--json"])
            try options.requirePositionals(0)
            try MediaCommands.json(AgentGateway.tools())
        case "call":
            let options = try ParsedArguments(Array(args.dropFirst()), values: ["--file"], flags: ["--stdin", "--json"])
            try options.requirePositionals(1); try options.rejectTogether(["--file", "--stdin"])
            guard options.has("--stdin") || options.values["--file"] != nil else { throw MediaError.invalid("请用 --file request.json 或 --stdin 提供 JSON 参数对象。") }
            let bytes: Data
            if let path = options.values["--file"] { bytes = try MediaFiles.read(MediaCommands.url(path)) }
            else { bytes = try readInput() }
            let arguments: MediaJSON
            do { arguments = try JSONDecoder().decode(MediaJSON.self, from: bytes) }
            catch { throw MediaError.invalid("请求需要合法的 UTF-8 JSON 对象。") }
            guard case .object = arguments else { throw MediaError.invalid("工具参数必须是 JSON 对象。") }
            try MediaCommands.json(await gateway.invoke(options.positionals[0], arguments: arguments, transport: "cli"))
        case "usage":
            let options = try ParsedArguments(Array(args.dropFirst()), values: ["--output"], flags: ["--json", "--reset", "--disable", "--enable"])
            try options.requirePositionals(0); try options.rejectTogether(["--disable", "--enable"])
            if options.has("--disable") { try await usage.setEnabled(false) }
            if options.has("--enable") { try await usage.setEnabled(true) }
            if options.has("--reset") { try await usage.clear() }
            // Usage administration is deliberately not routed through the usage gateway.
            let data = try await usage.exportJSON(tools: AgentGateway.tools().map(\.name))
            if let path = options.values["--output"] { try writeNew(data, to: MediaCommands.url(path)) }
            else { try FileHandle.standardOutput.write(contentsOf: data + Data([10])) }
        default: throw MediaError.invalid("未知 agent 子命令，请运行 agentshelf agent --help。")
        }
    }
    static func mcp(_ args: [String]) async throws {
        guard args.isEmpty || args == ["stdio"] else { throw MediaError.invalid("用法：agentshelf mcp [stdio]。只支持本机标准输入输出。") }
        signal(SIGPIPE, SIG_IGN)
        try await MCPServer().run()
    }
    static func readInput(_ input: FileHandle = .standardInput) throws -> Data {
        var bytes = Data()
        while bytes.count <= MediaLimits.jsonBytes {
            let chunk = try input.read(upToCount: min(64 * 1024, MediaLimits.jsonBytes + 1 - bytes.count)) ?? Data()
            if chunk.isEmpty { break }; bytes.append(chunk)
        }
        guard bytes.count <= MediaLimits.jsonBytes else { throw MediaError.invalid("JSON 参数超过 4 MiB 限制。") }
        return bytes
    }
    private static func writeNew(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw MediaError.invalid("无法创建导出文件；请使用尚不存在的路径并检查目录权限。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do { try file.write(contentsOf: data); try file.synchronize(); try file.close() }
        catch { try? file.close(); try? FileManager.default.removeItem(at: url); throw MediaError.disk }
    }
    static let help = """
    本机 Agent 协作（所有工具与 GUI 共用业务和存储；不会自动发布到平台）：
      agentshelf agent list-tools --json
      agentshelf agent call TOOL --file request.json --json
      agentshelf agent call TOOL --stdin --json
      agentshelf agent usage [--json] [--output NEW_FILE] [--reset] [--disable|--enable]
      agentshelf mcp [stdio]

    list-tools 返回每个工具的 JSON Schema；写操作按工具要求提交 expected_revision 和 idempotency_key。
    JSON 请求最多 4 MiB；--json 失败在 stderr 返回 code/message/可恢复 result，退出码非零。
    usage 只聚合工具名、来源、次数、耗时及错误码，不保存参数、文件路径或文案。
    --reset 清空次数且不计自身调用；--disable 保留已有统计并停止记录，--enable 恢复记录。
    MCP 协商 2025-11-25 或 2025-03-26；stdout 仅输出 JSON-RPC 消息。
    """
}
