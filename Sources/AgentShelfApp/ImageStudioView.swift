import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AgentShelfMedia
import AgentShelfCore

struct ImageStudioView: View {
    @StateObject private var model: ImageStudioModel
    @State private var dragPoints: [CGPoint] = []
    private let embedded: Bool
    init(library: MediaLibrary, embedded: Bool = false) { _model = StateObject(wrappedValue: ImageStudioModel(library: library)); self.embedded = embedded }
    init(model: ImageStudioModel, embedded: Bool = false) { _model = StateObject(wrappedValue: model); self.embedded = embedded }
    var body: some View {
        Group {
            if embedded { workspace }
            else {
                HSplitView {
                    projectList.frame(minWidth: 155, idealWidth: 185, maxWidth: 240)
                    workspace
                }
            }
        }
        .task { await model.reload(selectFirst: !embedded) }
        .onDisappear { model.leave() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await model.reload(selectFirst: !embedded) } }
    }
    private var workspace: some View {
        VStack(spacing: 0) {
                toolbar
                if let error = model.error { message(error, error: true) }
                else if let notice = model.notice { message(notice, error: false) }
                HSplitView {
                    preview.frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
                    inspector.frame(minWidth: 225, idealWidth: 250, maxWidth: 300)
                }
        }.frame(minWidth: 470, maxWidth: .infinity, maxHeight: .infinity)
    }
    private var projectList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text("图片精修").font(.headline); Spacer(); Button(action: model.chooseImport) { Image(systemName: "plus") }.help("导入原图") }
                .padding(.horizontal, 12).padding(.top, 12)
            Text("原图保留，修改自动保存为项目").font(.caption).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12)
            List(selection: Binding(get: { model.project?.id }, set: { id in if let id { Task { await model.select(id) } } })) {
                ForEach(model.projects) { project in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(project.title).lineLimit(2)
                        Text(project.updatedAt, style: .date).font(.caption)
                    }.tag(project.id)
                }
            }
            Button("从素材库新建…", action: model.showAssetPicker).padding(.horizontal, 12).padding(.bottom, 12)
        }
        .sheet(isPresented: $model.pickingAsset) {
            VStack(alignment: .leading, spacing: 12) {
                Text("选择图片原件").font(.headline)
                List(model.assets.filter { $0.kind == .image }) { asset in
                    Button(asset.displayName) { Task { await model.newProject(asset: asset); model.pickingAsset = false } }.buttonStyle(.bordered)
                }.frame(minWidth: 420, minHeight: 280)
                Button("关闭") { model.pickingAsset = false }
            }.padding()
        }
    }
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                historyControls
                Spacer(minLength: 8)
                progressControls
                projectActions
            }.fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 8) {
                HStack(spacing: 8) { historyControls; Spacer(minLength: 0); progressControls }
                HStack(spacing: 8) { Spacer(minLength: 0); projectActions }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.bar)
    }
    @ViewBuilder private var historyControls: some View {
            if !embedded { Button("导入图片…", action: model.chooseImport) }
            Button(action: model.undo) { Image(systemName: "arrow.uturn.backward") }.disabled(!model.canUndo).help("撤销")
            Button(action: model.redo) { Image(systemName: "arrow.uturn.forward") }.disabled(!model.canRedo).help("重做")
            Toggle("看原图", isOn: Binding(get: { model.showOriginal }, set: { model.compare($0) })).toggleStyle(.button).disabled(model.project == nil)
    }
    @ViewBuilder private var progressControls: some View {
            if model.previewing { ProgressView().controlSize(.small); Text("预览中").font(.caption) }
            if model.saving { Text("正在保存").font(.caption) }
    }
    @ViewBuilder private var projectActions: some View {
            Button("保存项目") { Task { _ = await model.save() } }.disabled(model.project == nil || model.saving)
            Button("交给 Agent") { Task { await model.copyHandoff() } }.disabled(model.project == nil)
            if model.exporting { Button("取消导出", action: model.cancelExport) }
            else { Button("导出成品…", action: model.chooseExport).disabled(model.project == nil) }
    }
    private func message(_ text: String, error: Bool) -> some View {
        HStack {
            Image(systemName: error ? "exclamationmark.triangle" : "checkmark.circle")
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if error { Button("重试预览", action: model.refreshPreview) }
            Button { model.error = nil; model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }.padding(10).background(error ? Color.orange.opacity(0.12) : Color.green.opacity(0.08))
    }
    private var preview: some View {
        VStack(spacing: 8) {
            if model.exporting { HStack { ProgressView().controlSize(.small); Text(model.exportStage) }.padding(8) }
            GeometryReader { geometry in
                if let result = model.preview {
                    let size = fitted(CGSize(width: result.width, height: result.height), in: geometry.size)
                    ZStack {
                        Image(decorative: result.cgImage, scale: 1).resizable().interpolation(.high)
                        selectionPath(size: size).stroke(.orange, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    }
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard model.tool != .none, !model.showOriginal, !model.previewing else { return }
                            if model.tool == .polygon {
                                if dragPoints.isEmpty { dragPoints = [value.startLocation] }
                                if let last = dragPoints.last, hypot(last.x - value.location.x, last.y - value.location.y) > 3, dragPoints.count < 512 { dragPoints.append(value.location) }
                            } else { dragPoints = [value.startLocation, value.location] }
                        }
                        .onEnded { _ in
                            guard model.tool != .none, !model.showOriginal, !model.previewing else { dragPoints = []; return }
                            model.applySelection(dragPoints.map { ImagePoint(x: min(1, max(0, $0.x / size.width)), y: min(1, max(0, $0.y / size.height))) })
                            dragPoints = []
                        }, including: model.tool == .none || model.showOriginal || model.previewing ? .none : .all)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                } else {
                    ContentUnavailableView {
                        Label("导入图片开始精修", systemImage: "photo")
                    } description: {
                        Text("选择外部生成的图片或自己的照片，再调整光感、局部细节与文字。").fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.padding(18).background(Color(nsColor: .underPageBackgroundColor))
            if let project = model.project {
                HStack { Text(project.title).lineLimit(1).truncationMode(.middle); Spacer(minLength: 4); Text(model.tool.help).lineLimit(1); if let value = model.preview { Text("预览 \(value.width) × \(value.height)").lineLimit(1) } }.font(.caption).padding([.horizontal, .bottom], 12)
            }
        }
    }
    private func fitted(_ source: CGSize, in canvas: CGSize) -> CGSize {
        let scale = min(canvas.width / max(1, source.width), canvas.height / max(1, source.height))
        return CGSize(width: source.width * max(0.01, scale), height: source.height * max(0.01, scale))
    }
    private func selectionPath(size: CGSize) -> Path {
        Path { path in
            guard let first = dragPoints.first else { return }
            if model.tool == .polygon { path.addLines(dragPoints); if dragPoints.count > 2 { path.closeSubpath() } }
            else if let last = dragPoints.last {
                let rect = CGRect(x: min(first.x, last.x), y: min(first.y, last.y), width: abs(first.x - last.x), height: abs(first.y - last.y))
                if model.tool == .crop { path.addRect(rect) } else if model.tool == .sample { path.move(to: CGPoint(x: last.x - 8, y: last.y)); path.addLine(to: CGPoint(x: last.x + 8, y: last.y)); path.move(to: CGPoint(x: last.x, y: last.y - 8)); path.addLine(to: CGPoint(x: last.x, y: last.y + 8)) }
                else { path.addEllipse(in: rect) }
            }
        }
    }
    private var inspector: some View {
        VStack(spacing: 10) {
            Picker("调整区域", selection: $model.inspector) {
                Text("整体").tag(ImageStudioModel.Inspector.global)
                Text("局部").tag(ImageStudioModel.Inspector.local)
                Text("文字").tag(ImageStudioModel.Inspector.text)
            }.pickerStyle(.segmented).padding([.horizontal, .top], 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if model.inspector == .global { globalControls }
                    if model.inspector == .local { localControls }
                    if model.inspector == .text { textControls }
                }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).padding(12)
            }.frame(minWidth: 0, maxWidth: .infinity)
        }.disabled(model.project == nil || model.exporting)
    }
    private var globalControls: some View {
        VStack(alignment: .leading, spacing: 13) {
            Toggle("自动增强", isOn: Binding(get: { model.recipe.autoEnhance }, set: { value in model.change("自动增强") { $0.autoEnhance = value } }))
            Text("温和预设").font(.headline)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
                ForEach(ImagePreset.allCases, id: \.self) { preset in Button(preset.title) { model.change("预设") { $0.adjustments = preset.adjustments } } }
            }
            adjustment("曝光 EV", \.exposure, -4...4)
            adjustment("亮度", \.brightness, -0.5...0.5)
            adjustment("高光恢复", \.highlights, 0...1)
            adjustment("提亮阴影", \.shadows, 0...1)
            adjustment("自然饱和", \.vibrance, -1...1)
            adjustment("对比度", \.contrast, 0.5...1.8)
            adjustment("饱和度", \.saturation, 0...2)
            adjustment("色温（冷 → 暖）", \.temperature, -1...1)
            adjustment("色调（绿 → 洋红）", \.tint, -1...1)
            adjustment("锐化", \.sharpness, 0...1)
            Divider()
            Text("构图").font(.headline)
            HStack { Button("框选裁剪") { model.tool = model.tool == .crop ? .none : .crop }; Button("清除裁剪") { model.change("裁剪") { $0.crop = nil } } }
            HStack { Button("旋转 90°") { model.change("旋转") { $0.quarterTurns = ($0.quarterTurns + 1) % 4 } }; Button("水平翻转") { model.change("翻转") { $0.flipHorizontal.toggle() } } }
            Button("垂直翻转") { model.change("翻转") { $0.flipVertical.toggle() } }
        }
    }
    private func adjustment(_ title: String, _ key: WritableKeyPath<ImageAdjustments, Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(title); Spacer(); Text(model.recipe.adjustments[keyPath: key], format: .number.precision(.fractionLength(2))).monospacedDigit() }
            Slider(value: Binding(get: { model.recipe.adjustments[keyPath: key] }, set: { value in model.change(title) { $0.adjustments[keyPath: key] = value } }), in: range)
        }
    }
    private var localControls: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("圈出区域后处理").font(.headline)
            Picker("处理", selection: $model.localKind) { Text("提亮 / 压暗").tag(ImageLocalEdit.Kind.adjustment); Text("模糊").tag(ImageLocalEdit.Kind.blur); Text("柔边仿制修补").tag(ImageLocalEdit.Kind.clone) }
            if model.localKind == .adjustment { Text("局部曝光 EV"); Slider(value: $model.localExposure, in: -3...3); Text(model.localExposure, format: .number.precision(.fractionLength(2))) }
            if model.localKind == .blur { Text("模糊强度"); Slider(value: $model.localBlur, in: 0.001...0.05) }
            Text("边缘羽化"); Slider(value: $model.localFeather, in: 0...0.08)
            if model.localKind == .clone {
                Button(model.cloneSource == nil ? "先点选取样位置" : "重新选择取样位置") { model.tool = .sample }
                Text(model.cloneSource == nil ? "先选择要复制的干净区域，再圈出修补区域。" : "已设置取样点，可圈出目标区域。").font(.caption)
            }
            HStack { Button("椭圆圈选") { model.tool = .ellipse }; Button("手绘圈选") { model.tool = .polygon } }
            Button("结束圈选") { model.tool = .none }
            Divider()
            ForEach(model.recipe.localEdits) { edit in
                HStack { Text(edit.kind == .blur ? "局部模糊" : edit.kind == .clone ? "仿制修补" : "局部曝光"); Spacer(); Button("移除") { model.change("移除局部调整") { $0.localEdits.removeAll { $0.id == edit.id } } } }
            }
        }
    }
    private var textControls: some View {
        VStack(alignment: .leading, spacing: 13) {
            Button("添加文字") { model.addText() }
            if !model.recipe.textLayers.isEmpty {
                Picker("文字图层", selection: $model.selectedTextID) {
                    ForEach(model.recipe.textLayers) { layer in Text(String(layer.text.prefix(18))).tag(Optional(layer.id)) }
                }
            }
            if let layer = model.selectedText {
                TextEditor(text: Binding(get: { model.selectedText?.text ?? "" }, set: { value in model.updateText { $0.text = value } })).frame(minWidth: 0, maxWidth: .infinity, minHeight: 90, maxHeight: 90).border(.quaternary)
                Picker("字体", selection: Binding(get: { model.selectedText?.fontName ?? "PingFang SC" }, set: { value in model.updateText { $0.fontName = value } })) {
                    ForEach(["PingFang SC", "Helvetica", "Georgia", "Menlo"], id: \.self) { Text($0).tag($0) }
                }
                Text("字号（画布宽度比例）")
                Slider(value: Binding(get: { model.selectedText?.fontSize ?? 0.04 }, set: { value in model.updateText { $0.fontSize = value } }), in: 0.01...0.15)
                Toggle("粗体", isOn: Binding(get: { model.selectedText?.bold ?? false }, set: { value in model.updateText { $0.bold = value } }))
                ColorPicker("颜色", selection: Binding(get: { Color(nsColor: model.textColor) }, set: { model.setTextColor($0) }))
                Picker("对齐", selection: Binding(get: { model.selectedText?.alignment ?? .left }, set: { value in model.updateText { $0.alignment = value } })) { Text("左").tag(ImageTextLayer.Alignment.left); Text("中").tag(ImageTextLayer.Alignment.center); Text("右").tag(ImageTextLayer.Alignment.right) }
                textFrameControl("横向位置", \.x, 0...max(0.001, 1 - layer.frame.width))
                textFrameControl("纵向位置", \.y, 0...max(0.001, 1 - layer.frame.height))
                textFrameControl("文字框宽度", \.width, 0.05...max(0.05, 1 - layer.frame.x))
                textFrameControl("文字框高度", \.height, 0.05...max(0.05, 1 - layer.frame.y))
                Button("删除这层文字", role: .destructive) { model.change("删除文字") { $0.textLayers.removeAll { $0.id == layer.id } }; model.selectedTextID = model.recipe.textLayers.first?.id }
            }
        }
    }
    private func textFrameControl(_ title: String, _ key: WritableKeyPath<MediaRect, Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) { Text(title); Slider(value: Binding(get: { model.selectedText?.frame[keyPath: key] ?? range.lowerBound }, set: { value in model.updateText { $0.frame[keyPath: key] = value } }), in: range) }
    }
}

@MainActor
final class ImageStudioModel: ObservableObject {
    enum Inspector { case global, local, text }
    enum Tool { case none, crop, ellipse, polygon, sample
        var help: String { switch self { case .none: return "缩略预览 · 导出保留全尺寸"; case .crop: return "拖动框选裁剪区域"; case .ellipse: return "拖动圈出局部区域"; case .polygon: return "按住并画出闭合选区"; case .sample: return "点击仿制取样位置" } }
    }
    @Published var projects: [MediaProject] = []
    @Published var assets: [MediaAsset] = []
    @Published var project: MediaProject?
    @Published var recipe = ImageRecipe()
    @Published var preview: ImageRenderResult?
    @Published var previewing = false
    @Published var saving = false
    @Published var exporting = false
    @Published var showOriginal = false
    @Published var pickingAsset = false
    @Published var error: String?
    @Published var notice: String?
    @Published var inspector = Inspector.global
    @Published var tool = Tool.none
    @Published var localKind = ImageLocalEdit.Kind.adjustment
    @Published var localExposure = 0.4
    @Published var localBlur = 0.012
    @Published var localFeather = 0.015
    @Published var cloneSource: ImagePoint?
    @Published var selectedTextID: String?
    @Published var exportStage = "正在全尺寸渲染和编码…"
    private let library: MediaLibrary
    private let renderer = ImageRenderer()
    private var sourceURL: URL?, previewTask: Task<Void, Never>?, saveTask: Task<Void, Never>?, exportTask: Task<Void, Never>?
    private var saveOperation: Task<Bool, Never>?
    private var flushing = false
    private var generation = 0, selectionGeneration = 0
    private var history: [ImageRecipe] = [], future: [ImageRecipe] = []
    private var lastGroup = "", lastChange = Date.distantPast, dirty = false
    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    var selectedText: ImageTextLayer? { recipe.textLayers.first { $0.id == selectedTextID } }
    init(library: MediaLibrary) { self.library = library }
    func reload(selectFirst: Bool = true) async {
        do {
            projects = try await library.listProjects(kind: .image); assets = try await library.listAssets()
            if selectFirst, project == nil, let first = projects.first { await select(first.id) }
            else if !dirty, !saving, let current = project, let latest = projects.first(where: { $0.id == current.id }), latest.revision != current.revision { await select(latest.id, force: true) }
            else if project != nil { refreshPreview() }
        } catch { self.error = error.localizedDescription }
    }
    func chooseImport() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = false; panel.message = "导入一份原图副本，精修不会覆盖原文件。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            do { let asset = try await library.importAsset(from: url); await newProject(asset: asset) }
            catch { self.error = error.localizedDescription }
        }
    }
    func showAssetPicker() { pickingAsset = true; Task { assets = (try? await library.listAssets()) ?? assets } }
    func newProject(asset: MediaAsset) async {
        guard asset.kind == .image else { error = "请选择图片素材。"; return }
        guard await save() else { return }
        do {
            let value = try await library.createProject(title: (asset.displayName as NSString).deletingPathExtension, kind: .image, assetIDs: [asset.id], recipe: ImageRecipe())
            projects.insert(value, at: 0); await select(value.id)
        } catch { self.error = error.localizedDescription }
    }
    func select(_ id: String, force: Bool = false) async {
        guard force || project?.id != id else { return }
        guard await save() else { return }
        selectionGeneration += 1; let request = selectionGeneration
        do {
            let value = try await library.project(id: id)
            let recipe = try value.decodeRecipe(ImageRecipe.self); try recipe.validate()
            guard let asset = value.assetIDs.first else { throw MediaError.notFound }
            let url = try await library.assetURL(id: asset)
            guard request == selectionGeneration else { return }
            project = value; self.recipe = recipe; sourceURL = url; dirty = false; history = []; future = []; showOriginal = false
            selectedTextID = recipe.textLayers.first?.id; tool = .none; cloneSource = nil; error = nil; refreshPreview()
        } catch { self.error = error.localizedDescription }
    }
    func change(_ group: String, _ mutation: (inout ImageRecipe) -> Void) {
        guard project != nil, !exporting, !flushing else { return }
        var value = recipe; mutation(&value)
        guard value != recipe else { return }
        do { try value.validate() } catch { self.error = error.localizedDescription; return }
        if group != lastGroup || Date().timeIntervalSince(lastChange) > 0.6 { history.append(recipe); if history.count > 50 { history.removeFirst() } }
        lastGroup = group; lastChange = Date(); future = []; recipe = value; dirty = true; showOriginal = false; error = nil
        refreshPreview(); scheduleSave()
    }
    func undo() { guard let value = history.popLast(), !exporting else { return }; future.append(recipe); recipe = value; dirty = true; lastGroup = ""; showOriginal = false; refreshPreview(); scheduleSave() }
    func redo() { guard let value = future.popLast(), !exporting else { return }; history.append(recipe); recipe = value; dirty = true; lastGroup = ""; showOriginal = false; refreshPreview(); scheduleSave() }
    func compare(_ value: Bool) { showOriginal = value; tool = .none; refreshPreview() }
    func refreshPreview() {
        previewTask?.cancel(); generation += 1; let request = generation
        guard let url = sourceURL else { return }
        let value = showOriginal ? ImageRecipe() : recipe
        previewing = true
        previewTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(90))
                let result = try await renderer.preview(sourceURL: url, recipe: value)
                guard request == generation, !Task.isCancelled else { return }
                preview = result; previewing = false
            } catch is CancellationError { if request == generation { previewing = false } }
            catch { if request == generation { previewing = false; self.error = error.localizedDescription } }
        }
    }
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(550))
                // Debounce cancellation must not cancel a save already begun.
                Task { _ = await save() }
            } catch {}
        }
    }
    @discardableResult func save() async -> Bool {
        if let saveOperation {
            let result = await saveOperation.value
            return result && dirty ? await save() : result
        }
        guard project != nil, dirty else { return true }
        let operation = Task {
            let result = await writePendingChanges()
            saveOperation = nil
            return result
        }
        saveOperation = operation
        let result = await operation.value
        return result && dirty ? await save() : result
    }
    private func writePendingChanges() async -> Bool {
        saving = true; defer { saving = false }
        while dirty, let current = project {
            let value = recipe
            do {
                var updated = current; try updated.setRecipe(value)
                let result: MediaProject
                do { result = try await library.saveProject(updated, expectedRevision: current.revision) }
                catch MediaError.conflict {
                    result = try await library.createProject(title: current.title + " · 冲突副本", kind: .image, assetIDs: current.assetIDs, recipe: value)
                    notice = "项目已被 Agent 或其他窗口更新；当前精修已另存副本，两份修改都保留。"
                }
                guard project?.id == current.id else { return true }
                project = result; dirty = recipe != value
                projects = try await library.listProjects(kind: .image)
            } catch { self.error = error.localizedDescription; return false }
        }
        return true
    }
    func prepareForTermination() async throws {
        flushing = true
        defer { flushing = false }
        generation += 1; previewTask?.cancel(); previewing = false
        saveTask?.cancel(); saveTask = nil
        guard await save() else {
            throw MediaError.invalid(error ?? "图片项目未能保存，请重试后再关闭。")
        }
    }
    func leave() {
        generation += 1; previewTask?.cancel(); previewing = false
        saveTask?.cancel(); saveTask = nil
        Task { _ = await save() }
    }
    func clearSelection() async throws {
        guard await save() else { throw MediaError.invalid(error ?? "图片项目尚未保存。") }
        selectionGeneration += 1; generation += 1
        previewTask?.cancel(); saveTask?.cancel()
        project = nil; sourceURL = nil; preview = nil; previewing = false
        recipe = ImageRecipe(); dirty = false; history = []; future = []
        selectedTextID = nil; cloneSource = nil; tool = .none; error = nil; notice = nil
    }
    func handoffContext() async throws -> String {
        guard await save(), let project else { throw MediaError.invalid(error ?? "请先保存图片项目。") }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agentshelf")
        let helper = FileManager.default.isExecutableFile(atPath: bundled.path) ? quote(bundled.path) : "agentshelf"
        let prefix = ProcessInfo.processInfo.environment["AGENTSHELF_DATA_DIRECTORY"].map { "AGENTSHELF_DATA_DIRECTORY=" + quote($0) + " " } ?? ""
        return """
        请接手这份图片精修项目，先读取配方和原图引用，再继续修改或导出新成品；保留原件。
        项目：\(project.title)
        项目 ID：\(project.id)
        当前修订：\(project.revision)

        读取项目：
        \(prefix)\(helper) media show \(project.id) --json
        更新配方（核对修订号后）：
        \(prefix)\(helper) media update \(project.id) --revision \(project.revision) --file 配方.json --json
        导出到新文件：
        \(prefix)\(helper) media render \(project.id) --output 新成品.png --json

        冲突时保留两份修改，重新读取后核对，不覆盖新的手工编辑。
        """
    }
    func copyHandoff() async {
        do {
            let context = try await handoffContext()
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(context, forType: .string)
            notice = "已保存项目并复制交接信息，可粘贴给外部 Agent。"
        } catch { self.error = error.localizedDescription }
    }
    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    func applySelection(_ output: [ImagePoint]) {
        guard !output.isEmpty else { return }
        if tool == .sample { cloneSource = recipe.sourcePoint(fromOutput: output.last!); tool = .ellipse; notice = "已设置取样点，请圈选要修补的区域。"; return }
        let points = output.map(recipe.sourcePoint(fromOutput:))
        let minX = points.map(\.x).min()!, minY = points.map(\.y).min()!, maxX = points.map(\.x).max()!, maxY = points.map(\.y).max()!
        guard maxX - minX > 0.005, maxY - minY > 0.005 else { error = "选区过小，请重新圈选。"; return }
        let bounds = MediaRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        if tool == .crop { change("裁剪") { $0.crop = bounds }; tool = .none; return }
        guard tool != .polygon || points.count >= 3 else { error = "请画出一个闭合区域。"; return }
        if localKind == .clone, cloneSource == nil { error = "请先点选仿制取样位置。"; return }
        var adjustments = ImageAdjustments(); adjustments.exposure = localExposure
        let mask = ImageMask(shape: tool == .polygon ? .polygon : .ellipse, bounds: bounds, points: tool == .polygon ? points : [], feather: localFeather)
        let edit = ImageLocalEdit(kind: localKind, mask: mask, adjustments: adjustments, blurRadius: localBlur, cloneSource: cloneSource)
        change(UUID().uuidString) { $0.localEdits.append(edit) }
    }
    func addText() { let layer = ImageTextLayer(); change("新增文字") { $0.textLayers.append(layer) }; selectedTextID = layer.id; tool = .none }
    func updateText(_ mutation: (inout ImageTextLayer) -> Void) {
        guard let id = selectedTextID else { return }
        change("文字-" + id) { value in if let index = value.textLayers.firstIndex(where: { $0.id == id }) { mutation(&value.textLayers[index]) } }
    }
    var textColor: NSColor {
        let hex = selectedText?.color ?? "#FFFFFF", value = UInt64(hex.dropFirst(), radix: 16) ?? 0xFFFFFF
        let rgb = hex.count == 9 ? value >> 8 : value
        return NSColor(srgbRed: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255, alpha: hex.count == 9 ? Double(value & 255) / 255 : 1)
    }
    func setTextColor(_ color: Color) {
        guard let value = NSColor(color).usingColorSpace(.sRGB) else { return }
        let hex = String(format: "#%02X%02X%02X%02X", Int((value.redComponent * 255).rounded()), Int((value.greenComponent * 255).rounded()), Int((value.blueComponent * 255).rounded()), Int((value.alphaComponent * 255).rounded()))
        updateText { $0.color = hex }
    }
    func chooseExport() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png, .jpeg]; panel.nameFieldStringValue = (project?.title ?? "精修图片") + ".png"; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportTask = Task { await export(to: url) }
    }
    func cancelExport() { exportTask?.cancel(); exportStage = "正在取消；已完成的文件会明确保留…" }
    private func export(to url: URL) async {
        guard !exporting, await save(), let current = project, let sourceURL else { return }
        exporting = true; error = nil; exportStage = "正在全尺寸渲染和编码…"
        defer { exporting = false }
        var completed: ImageExportResult?
        do {
            let result = try await renderer.export(sourceURL: sourceURL, recipe: recipe, to: url, format: ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) ? .jpeg : .png)
            completed = result; exportStage = "正在登记成品，供视频与内容草稿选择…"
            let artifact = try await library.registerArtifact(file: result.url, project: current, kind: .image)
            notice = "已导出 \(result.width) × \(result.height)，并保存成品 \(artifact.displayName)。"
        } catch is CancellationError { notice = completed == nil ? "已取消导出，原图与项目仍保留。" : "图片已导出到 \(url.path)，成品登记已取消。" }
        catch { self.error = completed == nil ? error.localizedDescription : "图片已导出到 \(url.path)，但成品登记失败：\(error.localizedDescription)" }
    }
}
