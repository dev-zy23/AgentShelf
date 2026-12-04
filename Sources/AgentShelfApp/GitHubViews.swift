import SwiftUI
import AgentShelfGitHub
import AgentShelfWebsite

@MainActor
private enum WebsiteSourceActions {
    static func canStart(browser: GitHubBrowserModel, editor: WebsiteEditorModel) -> Bool {
        guard !editor.loading, !editor.publishing else { return false }
        if editor.sourceChoice == .folder { return editor.canStartFolderLoading }
        guard !browser.startupRestoring, !browser.repositoriesLoading, !browser.branchesLoading,
              !browser.bindingLoading else { return false }
        return browser.boundAccount != nil && !browser.identityMismatch && browser.selectedRepository != nil && browser.selectedBranch != nil
    }

    static func start(browser: GitHubBrowserModel, editor: WebsiteEditorModel) async {
        guard canStart(browser: browser, editor: editor) else { return }
        if editor.sourceChoice == .github {
            guard await editor.prepareForSelectionChange(), await browser.startLoadingSelection() else { return }
            await editor.openGitHub(browser: browser)
        } else { await editor.startFolderLoading() }
    }

    static func hasOpenedSelection(browser: GitHubBrowserModel, editor: WebsiteEditorModel) -> Bool {
        guard editor.preview != nil, let location = editor.location else { return false }
        if editor.sourceChoice == .folder { return location.kind == .folder }
        return location.kind == .github && !browser.identityMismatch && location.accountID == browser.boundAccount?.id
            && location.repository == browser.selectedRepository && location.branch == browser.selectedBranch
    }

}

struct WebsiteSourceView: View {
    @ObservedObject var browser: GitHubBrowserModel
    @ObservedObject var editor: WebsiteEditorModel
    @State private var choosingRepository = false
    @State private var unbinding = false
    @State private var showingCatalogFailure = false
    @State private var catalogFailureMessage = ""

    private var catalogLoading: Bool {
        editor.sourceChoice == .github && (browser.startupRestoring || browser.repositoriesLoading || browser.branchesLoading || browser.requestProgress != nil)
    }

    private var catalogError: String? { browser.repositoryError ?? browser.branchError ?? browser.bindingError }

    private func retryCatalog() {
        Task {
            if browser.identityMismatch { await browser.bindAccount() }
            else if browser.branchError != nil, let repository = browser.selectedRepository {
                guard await editor.prepareForSelectionChange() else { return }
                await browser.chooseRepository(repository)
            } else { await browser.refreshRepositories() }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("打开网站项目").font(.headline)
                Picker("网站来源", selection: Binding(get: { editor.sourceChoice }, set: { choice in
                    if choice != editor.sourceChoice, editor.sourceChoice == .github, catalogLoading { browser.cancelLoadingSelection() }
                    Task { await editor.chooseSource(choice) }
                })) {
                    ForEach(WebsiteSourceChoice.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().disabled(editor.publishing)
                if editor.sourceChoice == .github { accountControls }
                else {
                    Button { editor.openFolder() } label: { Label(editor.canStartFolderLoading ? "选择其他文件夹…" : "选择网站文件夹…", systemImage: "folder") }.disabled(editor.publishing || editor.loading)
                    if let name = editor.folderDisplayName { Text(name).font(.caption).foregroundStyle(.black).textSelection(.enabled) }
                    Text("选择网站项目或 public 目录，再点“开始加载”。选择文件夹不会读取网站。").font(.caption).foregroundStyle(.black)
                }
                if !WebsiteSourceActions.hasOpenedSelection(browser: browser, editor: editor) {
                    Button("开始加载", systemImage: "play.fill") {
                        Task { await WebsiteSourceActions.start(browser: browser, editor: editor) }
                    }.buttonStyle(.borderedProminent)
                        .disabled(!WebsiteSourceActions.canStart(browser: browser, editor: editor))
                }
            }.padding(16)
            Divider()
            if catalogLoading {
                WebsiteLoadStatusView(progress: browser.requestProgress ?? WebsiteLoadProgress(stage: .checkingAccount),
                    startedAt: browser.requestStartedAt, timeout: browser.requestTimeout, cancel: browser.cancelLoadingSelection)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if editor.loading, editor.pages.isEmpty {
                WebsiteLoadStatusView(progress: editor.loadProgress ?? WebsiteLoadProgress(stage: .readingContent),
                    startedAt: editor.loadStartedAt, timeout: editor.loadTimeout, cancel: editor.cancelLoading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !editor.pages.isEmpty, WebsiteSourceActions.hasOpenedSelection(browser: browser, editor: editor) {
                if editor.loading {
                    WebsiteLoadStatusView(progress: editor.loadProgress ?? WebsiteLoadProgress(stage: .readingContent),
                        startedAt: editor.loadStartedAt, timeout: editor.loadTimeout, compact: true, cancel: editor.cancelLoading)
                }
                HStack { Text("网站页面").font(.caption.bold()).foregroundStyle(.black); Spacer(); Text("\(editor.pages.count) 页").font(.caption2).foregroundStyle(.black) }.padding(14)
                List(selection: Binding<String?>(get: { editor.selectedPageID }, set: { if let page = $0 { Task { await editor.selectPage(page) } } })) {
                    ForEach(editor.pages) { page in Label(page.label, systemImage: page.id == "home" ? "house" : "doc.text").padding(.vertical, 5).tag(page.id) }
                }.listStyle(.inset)
                VStack(alignment: .leading, spacing: 7) {
                    Label("在右侧网页里直接改文字", systemImage: "cursorarrow.and.square.on.square.dashed")
                    Text("保存草稿后，可以告诉 Agent：改好了，帮我提交。").foregroundStyle(.black)
                }.font(.caption).padding(16)
            } else if let message = catalogError, editor.sourceChoice == .github {
                WebsiteLoadFailureView(title: "GitHub 未能加载", message: message, retry: retryCatalog)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = editor.loadFailure {
                WebsiteLoadFailureView(title: "网站未能加载", message: message) { Task { await editor.retryLoading() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewColumnWidth(min: 270, ideal: 305, max: 400)
        .sheet(isPresented: $choosingRepository) { WebsiteRepositoryChooser(browser: browser, editor: editor) }
        .confirmationDialog("解除本机 GitHub 账号绑定？", isPresented: $unbinding, titleVisibility: .visible) {
            Button("解除绑定", role: .destructive) { Task { guard await editor.prepareForSelectionChange() else { return }; browser.unbind(); await editor.clearGitHubSelection() } }
        } message: { Text("网站草稿和问答记录会保留，不会注销 gh。") }
        .confirmationDialog("未安装 GitHub CLI，是否自动安装？", isPresented: $browser.installPrompt, titleVisibility: .visible) {
            Button("安装") { Task { await browser.installCLI() } }
            Button("取消", role: .cancel) {}
        } message: { Text("从 GitHub 官方发布下载并校验，安装到应用自己的工具目录，无需管理员权限。") }
        .confirmationDialog("GitHub CLI 安装完成，现在绑定账号？", isPresented: $browser.bindingAfterInstallPrompt, titleVisibility: .visible) {
            Button("立即绑定") { Task { await browser.bindAccount() } }
            Button("稍后", role: .cancel) {}
        }
        .onChange(of: browser.identityMismatch) { _, mismatch in
            if mismatch, editor.sourceChoice == .github { Task { await editor.clearGitHubSelection() } }
        }
        .onChange(of: browser.repositoryError) { _, value in
            if let value, editor.sourceChoice == .github { catalogFailureMessage = "读取仓库失败：\n\(value)"; showingCatalogFailure = true }
        }
        .onChange(of: browser.branchError) { _, value in
            if let value, editor.sourceChoice == .github { catalogFailureMessage = "读取分支失败：\n\(value)"; showingCatalogFailure = true }
        }
        .onChange(of: browser.bindingError) { _, value in
            if let value, browser.identityMismatch, editor.sourceChoice == .github { catalogFailureMessage = value; showingCatalogFailure = true }
        }
        .alert("GitHub 加载失败", isPresented: $showingCatalogFailure) {
            if !browser.identityMismatch { Button("重试", action: retryCatalog) }
            Button("重新绑定账号") { Task { await browser.bindAccount() } }
            Button("关闭", role: .cancel) {}
        } message: { Text(catalogFailureMessage) }
    }

    private var accountControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "person.crop.circle.fill").foregroundStyle(.tint)
                Text(browser.boundAccount.map { "@\($0.login)" } ?? "GitHub 账号").font(.subheadline.bold())
                Spacer()
                if browser.boundAccount != nil, !browser.bindingLoading {
                    Menu {
                        Button("刷新仓库权限") { Task { guard await editor.prepareForSelectionChange() else { return }; await browser.refreshRepositories() } }
                        Button("重新授权或更换账号…") { Task { guard await editor.prepareForSelectionChange() else { return }; await browser.bindAccount(forceAuthorization: true) } }
                        Button("解除本机绑定", role: .destructive) { unbinding = true }
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).frame(width: 24)
                }
            }
            Text(browser.connection).font(.caption).foregroundStyle(.black).textSelection(.enabled)
            if browser.installingCLI {
                ProgressView("正在安装 GitHub CLI…").controlSize(.small)
                Button("取消安装") { browser.cancelInstallation() }.controlSize(.small)
            } else if browser.bindingLoading {
                if let code = browser.deviceCode {
                    Text(code).font(.title3.monospaced().bold()).textSelection(.enabled)
                    if let url = browser.deviceURL { Link("打开 GitHub 授权页", destination: url).font(.caption) }
                } else { ProgressView().controlSize(.small) }
                Button("取消绑定") { browser.cancelBinding() }.controlSize(.small)
            } else if browser.boundAccount == nil || browser.identityMismatch {
                Button(browser.identityMismatch ? "使用当前账号重新绑定" : "绑定 GitHub 账号") { Task { await browser.bindAccount() } }.buttonStyle(.borderedProminent)
            }
            if let error = browser.installError {
                Text(error).font(.caption).foregroundStyle(.orange)
                Button("重试安装") { Task { await browser.installCLI() } }.controlSize(.small)
            }
            if let error = browser.bindingError { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            if browser.boundAccount != nil, !browser.identityMismatch, !browser.bindingLoading {
                Button {
                    choosingRepository = true
                    if browser.repositories.isEmpty { Task { await browser.refreshRepositories() } }
                } label: {
                    HStack { Image(systemName: "folder"); Text(browser.selectedRepository ?? "选择网站仓库").lineLimit(1).truncationMode(.middle); Spacer(); Image(systemName: "chevron.up.chevron.down").font(.caption2) }
                }.disabled(browser.repositoriesLoading || browser.startupRestoring || editor.loading)
                if let error = browser.repositoryError { Text(error).font(.caption).foregroundStyle(.orange); Button("重新读取仓库") { Task { await browser.refreshRepositories() } }.controlSize(.small) }
                if !browser.branches.isEmpty {
                    Picker("分支", selection: Binding(get: { browser.selectedBranch ?? "" }, set: { branch in Task { guard await editor.prepareForSelectionChange() else { return }; await browser.chooseBranch(branch) } })) {
                        ForEach(browser.branches) { Text($0.name).tag($0.name) }
                    }.disabled(editor.publishing || editor.loading || browser.startupRestoring)
                } else if let branch = browser.selectedBranch {
                    Text("分支候选：\(branch)").font(.caption).foregroundStyle(.black)
                }
                if let error = browser.branchError { Text(error).font(.caption).foregroundStyle(.orange); Button("重新读取分支", action: retryCatalog).controlSize(.small) }
            }
        }.disabled(editor.publishing)
    }
}

private struct WebsiteRepositoryChooser: View {
    @ObservedObject var browser: GitHubBrowserModel
    @ObservedObject var editor: WebsiteEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private var repositories: [GitHubRepository] { query.isEmpty ? browser.repositories : browser.repositories.filter { $0.fullName.localizedCaseInsensitiveContains(query) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text("选择网站代码仓库").font(.title2.bold()); Spacer(); Button("完成") { dismiss() } }
            Text("选择你部署网站所用的代码仓库，随后选择对应分支。").font(.caption).foregroundStyle(.black)
            BlackPlaceholderTextField("搜索仓库名称", text: $query).textFieldStyle(.roundedBorder)
            List(selection: Binding<String?>(get: { browser.selectedRepository }, set: { value in
                guard let value else { return }; dismiss()
                Task { guard await editor.prepareForSelectionChange() else { return }; await browser.chooseRepository(value) }
            })) {
                ForEach(repositories) { repo in
                    HStack { Image(systemName: repo.isPrivate ? "lock.fill" : "folder"); Text(repo.fullName); Spacer(); if repo.isPrivate { Text("私有").font(.caption).foregroundStyle(.black) } }.padding(.vertical, 6).tag(repo.fullName)
                }
            }.listStyle(.inset)
            if browser.repositoriesLoading {
                WebsiteLoadStatusView(progress: browser.requestProgress ?? WebsiteLoadProgress(stage: .loadingRepositories),
                    startedAt: browser.requestStartedAt, timeout: browser.requestTimeout, compact: true)
            } else if repositories.isEmpty { Text("没有匹配的可访问仓库").font(.caption).foregroundStyle(.black) }
            Button("刷新仓库列表") { Task { await browser.refreshRepositories() } }.disabled(browser.repositoriesLoading)
        }.padding(22).frame(width: 560, height: 480)
    }
}

struct WebsiteCanvasView: View {
    @ObservedObject var editor: WebsiteEditorModel
    @ObservedObject var browser: GitHubBrowserModel
    let isFullscreen: Bool
    let fullscreenTransitioning: Bool
    let enterFullscreen: () -> Void
    let exitFullscreen: () -> Void
    @State private var confirmingDiscard = false
    @State private var commitMessage = "docs: update website copy"
    @State private var showingLoadFailure = false

    private var catalogLoading: Bool {
        editor.sourceChoice == .github && (browser.startupRestoring || browser.repositoriesLoading || browser.branchesLoading || browser.requestProgress != nil)
    }
    private var hasOpenedSelection: Bool { WebsiteSourceActions.hasOpenedSelection(browser: browser, editor: editor) }

    var body: some View {
        VStack(spacing: 0) {
            if hasOpenedSelection {
                header
                feedback
            }
            pageContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .onChange(of: catalogLoading) { _, value in if value { editor.webView.resignEditingFocus() } }
        .onChange(of: editor.loadFailure) { _, message in if message != nil { showingLoadFailure = true } }
        .alert("网站加载失败", isPresented: $showingLoadFailure) {
            Button("重试") { Task { await editor.retryLoading() } }
            Button("关闭", role: .cancel) {}
        } message: { Text(editor.loadFailure ?? "请重新加载网站。") }
        .sheet(isPresented: $editor.reviewing) { reviewSheet }
        .confirmationDialog("放弃这个来源尚未提交的草稿？", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("放弃草稿并重新读取", role: .destructive) { Task { await editor.discardDraftAndReload() } }
        } message: { Text("来源中的正式文案不会改动。若需要保留当前文字，请先保存并复制给 Agent。") }
    }

    @ViewBuilder private var header: some View {
        if !isFullscreen {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(editor.location?.displayName ?? "网页文字编辑器").font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(editor.loading || catalogLoading ? "正在准备网站…" : editor.hasChanges ? "\(editor.changes.count) 处网页改动" : "双击网页文字编辑；兼容文字框可单击").font(.caption).foregroundStyle(.black)
                }
                Spacer()
                Button(editor.editing ? "预览模式" : "编辑文字") { Task { await editor.toggleEditing() } }.disabled(editor.preview == nil || editor.publishing || editor.loading || catalogLoading)
                Button("保存草稿") { Task { await editor.saveDraft() } }.keyboardShortcut("s").disabled(editor.preview == nil || editor.publishing || editor.loading || catalogLoading)
                Button(editor.location?.kind == .folder ? "重新读取文件夹" : "重新读取仓库") { Task { await editor.refreshWebsite() } }
                    .help("重新读取来源的最新文案、样式、脚本和图片，再刷新页面；未提交草稿会保留，冲突时不会覆盖。")
                    .disabled(editor.preview == nil || editor.publishing || editor.loading || catalogLoading)
                Button(action: enterFullscreen) { Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right") }
                    .help("全屏预览网页（⇧⌘F）").accessibilityLabel("全屏预览")
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(editor.preview == nil || editor.publishing || editor.loading || catalogLoading || fullscreenTransitioning)
                Menu {
                    Button("保存并复制给 Agent") { Task { await editor.copyHandoff() } }
                    Button("核对修改并\(editor.submissionLabel)…") { Task { await editor.beginReview() } }
                        .disabled(!editor.canSubmit || (editor.sourceChoice == .github && !browser.selectionIsReady))
                    Divider()
                    Button("用草稿刷新预览") { Task { await editor.refreshPreview() } }
                    Button("重新读取来源（保留草稿）") { Task { await editor.reloadSource() } }
                    if editor.receipt != nil { Button("检查网站发布状态") { Task { await editor.checkPublication() } } }
                    if let url = editor.snapshot?.websiteURL { Link("打开线上网站", destination: url) }
                    Divider()
                    Button("放弃草稿并重新读取…", role: .destructive) { confirmingDiscard = true }
                } label: { Label("下一步", systemImage: "arrow.up.forward") }
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(editor.preview == nil || editor.publishing || editor.loading || catalogLoading)
            }.padding(14).background(.bar)
            Divider()
        }
    }

    @ViewBuilder private var feedback: some View {
        if editor.loading, editor.preview != nil {
            WebsiteLoadStatusView(progress: editor.loadProgress ?? WebsiteLoadProgress(stage: .readingContent),
                startedAt: editor.loadStartedAt, timeout: editor.loadTimeout, compact: true, cancel: editor.cancelLoading)
        } else if catalogLoading, editor.preview != nil {
            WebsiteLoadStatusView(progress: browser.requestProgress ?? WebsiteLoadProgress(stage: .checkingAccount),
                startedAt: browser.requestStartedAt, timeout: browser.requestTimeout, compact: true)
        }
        if editor.publishing { ProgressView("正在写回来源…").padding(8) }
        if editor.unresolvedEditCount > 0 {
            Text("有 \(editor.unresolvedEditCount) 处修改暂时找不到唯一匹配位置，草稿仍保留。请核对页面及来源变化。")
                .font(.caption).foregroundStyle(.orange).padding(10).frame(maxWidth: .infinity, alignment: .leading)
        }
        if let error = editor.error {
            HStack(alignment: .top) { Image(systemName: "exclamationmark.bubble"); Text(error).textSelection(.enabled); Spacer(); Button { editor.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
                .font(.caption).foregroundStyle(.orange).padding(12).background(.orange.opacity(0.06))
        }
        if !isFullscreen, let notice = editor.notice {
            HStack { Text(notice).textSelection(.enabled); Spacer(); Button { editor.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }.font(.caption).foregroundStyle(.black).padding(10)
        }
        if !isFullscreen, let publication = editor.publication {
            HStack { Image(systemName: publication.state == .succeeded ? "checkmark.circle" : "clock"); Text(publication.message); Spacer(); if let url = publication.detailsURL { Link("查看发布流程", destination: url) } }
                .font(.caption).padding(10).background(.quaternary.opacity(0.5))
        }
    }

    @ViewBuilder private var pageContent: some View {
        if hasOpenedSelection {
            WebsiteSurfaceView(editor: editor, controller: editor.webView)
            .disabled(editor.publishing)
            .allowsHitTesting(!editor.loading && !catalogLoading)
            .overlay(alignment: .topTrailing) {
                if isFullscreen {
                    HStack(spacing: 10) {
                        Button(editor.editing ? "预览" : "编辑文字") { Task { await editor.toggleEditing() } }
                            .disabled(editor.publishing || editor.loading || catalogLoading)
                        if editor.editing {
                            Button("保存草稿") { Task { await editor.saveDraft() } }.keyboardShortcut("s")
                                .disabled(editor.publishing || editor.loading || catalogLoading)
                            if editor.savingDraft { ProgressView().controlSize(.mini) }
                            else { Text(editor.draftIsCurrent ? "已保存" : "未保存").foregroundStyle(.black) }
                        }
                        Divider().frame(height: 16)
                        Button(action: exitFullscreen) { Label("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") }
                            .keyboardShortcut("f", modifiers: [.command, .shift])
                            .disabled(fullscreenTransitioning)
                            .help("退出全屏，返回编辑器（Esc）")
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color(nsColor: .separatorColor).opacity(0.4)))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 3)
                    .padding(18)
                }
            }
            if !isFullscreen {
                HStack {
                    Image(systemName: editor.editing ? "pencil.tip.crop.circle" : "eye")
                    Text(editor.editing ? (editor.document?.isUniversal == true ? "双击文字编辑，点击图片替换；浮动栏可调整样式。" : "点击文字框编辑或点击图片替换；浮动栏可调整文字样式。") : "当前是浏览预览，点击“编辑文字”即可修改。")
                    Spacer()
                    if editor.savingDraft { ProgressView().controlSize(.mini) }
                    else if editor.draftIsCurrent { Text("本机草稿已保存") }
                    else if editor.hasChanges { Text("当前文字尚未保存") }
                }.font(.caption2).foregroundStyle(.black).padding(10).background(.bar)
            }
        } else if catalogLoading {
            WebsiteLoadStatusView(progress: browser.requestProgress ?? WebsiteLoadProgress(stage: .checkingAccount),
                startedAt: browser.requestStartedAt, timeout: browser.requestTimeout, cancel: browser.cancelLoadingSelection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if editor.loading {
            WebsiteLoadStatusView(progress: editor.loadProgress ?? WebsiteLoadProgress(stage: .readingContent),
                startedAt: editor.loadStartedAt, timeout: editor.loadTimeout, cancel: editor.cancelLoading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = editor.loadFailure {
            WebsiteLoadFailureView(title: "网站未能加载", message: message) { Task { await editor.retryLoading() } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if editor.sourceChoice == .github, let message = browser.repositoryError ?? browser.branchError ?? browser.bindingError {
            WebsiteLoadFailureView(title: "GitHub 未能加载", message: message) {
                Task {
                    if browser.identityMismatch { await browser.bindAccount() }
                    else if browser.branchError != nil, let repository = browser.selectedRepository { await browser.chooseRepository(repository) }
                    else { await browser.refreshRepositories() }
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var reviewSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(editor.submissionLabel).font(.title2.bold())
            Text(editor.location?.displayName ?? "").font(.subheadline).foregroundStyle(.black)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(editor.changes) { change in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(change.label).font(.headline)
                            Text(change.oldValue.isEmpty ? "（原文为空）" : change.oldValue).foregroundStyle(.black)
                            Text(change.newValue.isEmpty ? "（修改后为空）" : change.newValue).foregroundStyle(.primary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            if editor.location?.kind == .github {
                BlackPlaceholderTextField("提交说明", text: $commitMessage).textFieldStyle(.roundedBorder)
            }
            Text(editor.location?.kind == .github ? "提交成功后，将由仓库现有工作流处理网站发布。" : "会更新选中项目的网页内容及受管理文件；Git 提交和部署可由 Agent 继续处理。")
                .font(.caption).foregroundStyle(.black)
            HStack { Button("返回编辑") { editor.reviewing = false }; Spacer(); Button(editor.submissionLabel) { Task { await editor.submit(message: commitMessage) } }.buttonStyle(.borderedProminent) }
        }.padding(22).frame(width: 610, height: 560)
    }
}
