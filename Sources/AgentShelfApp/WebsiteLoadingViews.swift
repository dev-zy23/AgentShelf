import SwiftUI
import AgentShelfWebsite

struct WebsiteLoadStatusView: View {
    let progress: WebsiteLoadProgress
    let startedAt: Date?
    let timeout: TimeInterval
    var compact = false
    var cancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 12) {
            HStack {
                Text(progress.stage.title).font(compact ? .caption : .headline)
                Spacer()
                if let cancel { Button("取消", action: cancel).controlSize(.small) }
            }
            if let fraction = progress.fractionCompleted {
                ProgressView(value: fraction).progressViewStyle(.linear)
                Text("已完成 \(progress.completed ?? 0) / \(progress.total ?? 0) 项资源")
                    .font(.caption).monospacedDigit().foregroundStyle(.black)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let detail = progress.detail { Text(detail).font(.caption2).foregroundStyle(.black).lineLimit(2).textSelection(.enabled) }
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let elapsed = max(0, Int(timeline.date.timeIntervalSince(startedAt ?? timeline.date)))
                Text("已等待 \(elapsed) 秒 · 本次最长 \(Int(timeout)) 秒")
                    .font(.caption2).monospacedDigit().foregroundStyle(.black)
            }
            if !compact {
                Text("正在等待实际加载结果。超过时限会停止并提示原因，可重试。")
                    .font(.caption).foregroundStyle(.black)
            }
        }
        .padding(compact ? 12 : 24)
        .frame(maxWidth: compact ? .infinity : 420, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

struct WebsiteLoadFailureView: View {
    let title: String
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.black).multilineTextAlignment(.center).textSelection(.enabled)
            Button("重试", action: retry).buttonStyle(.borderedProminent)
        }.padding(28).frame(maxWidth: 460)
    }
}

/// Keep WebKit mounted while its first layout, scripts and fonts settle.
struct WebsiteSurfaceView: View {
    @ObservedObject var editor: WebsiteEditorModel
    @ObservedObject var controller: WebsiteWebViewController
    @State private var showingFailure = false

    var body: some View {
        if let preview = editor.preview {
            WebsiteWebView(preview: preview, renderID: editor.renderID, editing: editor.editing, controller: controller,
                onEdit: { editor.applyEdit(id: $0, value: $1, nonce: $2) },
                onNavigatePage: { page in Task { await editor.selectPage(page) } },
                onError: { editor.error = $0 },
                onAsset: { data, request, nonce in Task { await editor.importUniversalImage(dataURL: data, requestID: request, nonce: nonce) } },
                onUniversalRoute: { path, nonce in Task { await editor.navigateUniversalRoute(path, nonce: nonce) } },
                onUniversalStatus: { editor.reportUniversalStatus($0, nonce: $1) })
            .allowsHitTesting(!editor.loading && controller.isCurrentPreview(preview) && controller.isReady && !controller.isLoading)
            .overlay {
                if controller.isCurrentPreview(preview), let error = controller.errorMessage {
                    WebsiteLoadFailureView(title: "网页未能呈现", message: error) { Task { await editor.retryPreview() } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                } else if !controller.isCurrentPreview(preview) || controller.isLoading || !controller.isReady {
                    WebsiteLoadStatusView(progress: WebsiteLoadProgress(stage: .preparingPreview,
                        detail: controller.isCurrentPreview(preview) ? controller.phase : "正在载入所选页面"),
                        startedAt: controller.loadingStartedAt, timeout: controller.renderTimeout)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                }
            }
            .onChange(of: controller.errorMessage) { _, value in if value != nil { showingFailure = true } }
            .alert("网页加载失败", isPresented: $showingFailure) {
                Button("重试") { Task { await editor.retryPreview() } }
                Button("关闭", role: .cancel) {}
            } message: { Text(controller.errorMessage ?? "请重新加载网页。") }
        }
    }
}
