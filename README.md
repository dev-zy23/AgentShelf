<p align="center">
  <img src="assets/app-icon-v1.png" width="128" height="128" alt="AgentShelf 应用图标">
</p>

<h1 align="center">AgentShelf</h1>

<p align="center">编辑网页，整理媒体创作，把内容交给 Agent。</p>
<p align="center"><strong>0.2.4 · macOS 14+ · GPL-3.0-only</strong></p>
<p align="center">简体中文 · <a href="README.en.md">English</a></p>

AgentShelf 是一个原生 Mac 网页与媒体创作工具。连接 GitHub 仓库分支，或打开本地网站文件夹，在网页中修改文字并保存草稿；随后自行核对并写回来源，或让 Agent 接手提交和发布。创作项目把图片处理、视频制作与社交文案预览放在一起；菜单栏与问答记录也保留在同一个应用中。当前界面为简体中文。

**0.2.4**：Agent 可读取并修改完整图片精修配方、视频片段、字幕与音轨，生成 PNG / JPEG / MP4 和视频封面。成品标明来源修订，继续用于发布草稿与素材包；包含 0.2.3 的首次视频时间线关联和外部自动刷新修复。

## 功能

- **创作项目**：统一素材与项目选择，图片 / 视频 / 社交媒体三页共用原件和成品；按项目隔离配方与发布文案，支持保存重开和 Agent 交接。
- **Agent 协作**：28 个共享接口，本机 stdio MCP 与 JSON CLI；导入原件，创建和关联图片／视频配方、修改及渲染，导入导出 SRT，登记成品 / 封面，编辑平台草稿并导出素材包或可编辑项目。连接配置与接口使用统计位于创作项目顶部菜单。见[接口与使用记录](docs/agent-interfaces.md)。
- **视频制作**：多片段排序、截取、分割、变速、画幅裁切旋转；标题和定时字幕；原声、旁白、环境音、音乐的独立音量与淡入淡出，旁白期间压低配乐；麦克风录旁白、MP4 预览与导出、导出封面。
- **社交预览**：粘贴或导入外部生成的标题、正文、话题，同一项目保存抖音 / 视频号 / 小红书草稿，编排图片 / 视频 / 封面并模拟手机预览，复制文案或导出素材包。无需平台登录，不自动发布。

- **图片精修**：导入本机图片，调整曝光、亮度、白平衡、高光、阴影、饱和度与锐度；温和预设、原图对比、裁剪旋转、局部选区调整 / 模糊 / 取样修补和文字图层。编辑参数支持撤销与自动保存，导出 PNG / JPEG 不覆盖原件或已有文件。

- **在页面里编辑**：双击普通网页中的可见文字，或点击兼容模板的文字框编辑，保留原页面结构；可切换编辑和预览模式。
- **两种来源**：GitHub 账号、可访问仓库与分支选择，以及本地项目根目录、`public`、`dist`、`build` 或 `out` 静态目录。
- **文字样式**：浮动编辑栏可选系统、无衬线、衬线和等宽字体，调整 8–200px 字号、颜色、字重及对齐；作用于所选文字所在元素，支持撤销 / 重做。
- **替换图片**：点击普通网页图片后选择新文件；私有原件按摘要去重，草稿只保存引用。保留原网页已有的宽高与布局设置；未固定尺寸的图片替换后大小可能变化，可通过宽度控件调整。图片最大 5 MiB、8192 像素边长 / 1600 万像素，仅支持静态 PNG、JPEG、WebP；CSS 背景图、Canvas 和内嵌 SVG 图形待后续适配。
- **移动与宽度**：选中独立文字块，用手柄拖动或调整宽度；保留原 DOM 和正常文档流。宽屏位置在窄屏默认回到原排版，可单独记录窄屏位置；固定定位、已有位移和复杂变换会明确提示当前限制。
- **插入文字**：点击网页左上角的“插入文字”，再点击内容区域放置；输入纯文本并复用样式、移动和宽度控件。新文本框可删除和撤销，窄屏默认按文档流显示。插入会新增网页元素；依赖子元素顺序的特殊 CSS 可能需要项目适配。
- **本机草稿**：自动保存、手动保存、修改前后对比和版本冲突检查；保存草稿与写回正式内容分开进行。
- **网页全屏**：隐藏侧栏和应用工具栏，保留悬浮编辑、保存与退出操作。
- **Agent CLI**：读取同一份草稿、核对来源和差异、提交文案并检查发布状态。
- **问答收藏**：从目录粘贴收藏，默认阅读并可切换纯文本；搜索、复制、编辑、追加后续内容，导出 Markdown 上下文。CLI 另支持从文件或标准输入保存问答、查看最近 GitHub commits 和指定 SHA。

## 从源码构建

需要 macOS 14 或更新版本，以及包含 macOS SDK、Swift 和命令行工具的 Xcode。项目使用 Swift Package Manager，`Package.swift` 要求 Swift tools 5.10 或更新版本。

```sh
git clone https://github.com/dev-zy23/AgentShelf.git
cd AgentShelf
./scripts/build-app.sh --zip
open outputs/AgentShelf.app
```

脚本按当前 Mac 的架构构建，并在 `outputs/` 生成：

| 产物 | 用途 |
| --- | --- |
| `AgentShelf.app` | 原生图形应用，含 `Contents/Helpers/agentshelf` |
| `agentshelf` | 独立 CLI，供终端、脚本与 Agent 调用 |
| `AgentShelf_AgentShelfWebsite.bundle` | 独立 CLI 的网页资源；移动 CLI 时应一并保留 |
| `AgentShelf-0.2.4-macOS-<架构>.zip` | 使用 `--zip` 时生成的应用归档 |

本地构建产物采用 ad-hoc 签名；脚本不执行 Developer ID 签名或 Apple 公证。

## 使用

1. 打开 **网站编辑**，选择 **GitHub 仓库** 或 **本地文件夹**。
2. GitHub 来源先绑定账号，再从实际可访问的仓库和分支中选择；本地来源选择网站项目根目录或其 `public` 文件夹。
3. 点击 **开始加载**，读取完成后再选择网站页面。应用启动或切换功能页时只恢复上次的来源候选，不自动发起加载；选择仓库、分支或本地目录也不会自动打开网站；未开始时右侧保持空白，没有占位图案或提示。
4. 普通网站双击文字打开编辑框；兼容模板点击虚线框内文字编辑。点 **预览模式** 查看页面，点 **保存草稿** 保存到本机。
5. 通过 **下一步 → 核对修改并提交** 查看文字差异并写回，或选择 **保存并复制给 Agent**，把交接信息粘贴给 Agent。
6. 对已加载的网站，点 **重新读取仓库 / 文件夹** 获取最新代码和资源；草稿会保留，基准冲突时暂停提交。

GitHub 写回会在所选分支创建一次提交；通用编辑包含设计文件、运行时和 HTML 引用，本地写回同样更新这些受管理文件。网站部署由项目已有流程处理，应用分别显示提交与发布状态。

按 **⇧⌘F** 进入网页全屏预览，可通过悬浮操作继续编辑和保存。按 **Esc** 或点击 **退出全屏** 恢复分栏；若窗口进入前已处于 macOS 原生全屏，则保留该全屏 Space。

### GitHub 连接

AgentShelf 通过 [GitHub CLI](https://cli.github.com/) 访问 GitHub API。可复用已有 `gh` 登录；首次连接可在应用中显示设备码并打开 GitHub 官方授权页。

未安装 `gh` 时，应用会先询问是否安装。确认后从官方发布源下载、校验 SHA256 并安装到应用自己的工具目录，无需管理员权限，也不修改全局 `PATH`。凭据由 `gh` 管理；解除应用内绑定不会注销 `gh`。仅配置 Git SSH 密钥还不足以完成 API 登录。

包含 0.1.1 的网络修复：遇到短暂网络或 GitHub 服务故障时，只读 GET 请求最多重试一次，且不延长原有总截止时间；写入不自动重试，通用请求失败也不再被提示为认证失效。

### 问答收藏

1. 用标准 **⌘C** 复制 Agent 回答、代码或网页文字，进入 **问答记录**，点击中间目录顶部的 **粘贴收藏**。在应用主窗口的收藏阅读界面，未聚焦可编辑输入框时，也可按 **⌘V** 打开新收藏面板。目录支持搜索标题、原文和后续内容，目录菜单可新建空白收藏或从文件导入。
2. 选择收藏后，右侧默认进入阅读模式，原文与追加内容位于同一个滚动区。顶部的 **复制内容** 复制纯原文及全部追加内容，不添加标题、时间或 Agent 提示；**追加内容** 打开追加面板，**编辑** 进入原文编辑。
3. 阅读区的 **更多** 仅保留导出 Markdown、切换 **显示纯文本原文** 和删除收藏。目录记录和阅读正文的右键 **粘贴** 子菜单可明确选择 **新收藏…** 或 **追加到这条收藏…**，也可通过右键菜单复制、编辑或删除。
4. 编辑时可用 **⌘V** 或原生右键菜单粘贴；选择文字后可按 **Delete** 删除。有未保存修改时，追加按钮显示 **保存并追加…**，先保存成功再打开追加面板。
5. 保存面板可按 **⌘V** 原生粘贴，或点击 **粘贴到正文末尾**，粘贴后自动滚到正文底部。随后选择 **保存并关闭 / 保存并继续**；追加面板对应为 **追加并关闭 / 追加并继续**。继续后面板清空，可粘贴下一段，并保留当前追加目标；追加保存后，阅读区滚到新增内容。

应用不注册全局热键，也不会劫持其他应用的 **⌘V**。搜索框、标题、来源链接和捕获正文中的 **⌘C / ⌘V** 均保留原生文本操作；菜单栏与 macOS 服务入口仍可使用。阅读时可拖选文字并按 **⌘C** 复制选段，点击空白处取消选区。元数据、说明和输入占位使用黑字，错误与成功状态保留语义颜色。

标题和来源链接均可稍后补充，来源默认折叠且可留空。收藏只保存主动提供的文字，不会自动定位 Agent 中的原会话，也不要求对话链接。问答操作提示显示在目录搜索框下的固定空间，约 4 秒后自动消失，不覆盖正文。

阅读支持标题、列表、行内样式与 HTTP(S) 链接、反引号或波浪号代码围栏等 Markdown 子集，不保证完整 Markdown 排版。代码块保留换行与缩进并提供复制；需要逐字查看时可切换纯文本。阅读渲染不会改写保存的原文，编辑、复制和导出继续使用原始文本。

## 当前支持的网站

普通网站可读取项目根、`public`、`dist`、`build` 或 `out` 中的 `index.html`，加载同目录的 HTML、CSS、JavaScript/ES module、JSON、图片和字体。双击可见的 DOM 文字编辑，修改仍为纯文本；框架重绘后会重新匹配，找不到或存在歧义时不猜测目标。已渲染的下拉菜单中的普通文字也可编辑。

通用修改存入 `agentshelf.design.json`，提交时增加 `agentshelf-runtime.js` 及 HTML 中的受管理引用，不用页面序列化覆盖框架源码。现有 schema 1 `content.json` 模板保留精准字段映射；其通用设计使用可选 `_agentshelf` 字段。只访问路由、不实际编辑不会产生草稿变更。撤销 / 重做可用编辑框内的 **⌘Z / ⇧⌘Z**。

编辑浮层提供 **撤销 / 重做** 按钮。焦点在网页或编辑浮层时也可用 **⌘Z / ⇧⌘Z**，覆盖文字、样式、图片、位置和插入修改；原站输入框和兼容模板原文区继续使用各自的原生撤销。

TSX、Vue 单文件组件、SSR 或需要构建工具的源码必须先由项目生成可运行的静态产物；应用不会自动执行 npm、构建或服务器命令。预览只使用同源本地快照，外部 CDN、接口、iframe 和跨站跳转被拦截。严格生产 CSP 仍由项目决定，应用不会为发布放宽其安全策略。Shadow DOM、Canvas 内文字、跨域内容和复杂运行时结构不能保证识别，后续可增加适配器。

## 让 Agent 接手

应用生成的交接信息包含草稿 ID、来源和内置 CLI 路径。也可以直接使用构建后的独立 CLI：

```sh
./outputs/agentshelf website drafts --json
./outputs/agentshelf website show DRAFT_ID --json
./outputs/agentshelf website context DRAFT_ID
./outputs/agentshelf website submit DRAFT_ID --message 'docs: update website copy' --json
./outputs/agentshelf website status DRAFT_ID --json
```

`drafts` 默认只列待写回草稿；`--all` 包含已写回记录。`show` 可查看原文和差异，`context` 生成交接说明。`submit` 会核对基准版本，冲突或结果不确定时保留草稿；`status` 区分未提交草稿和对应提交的发布状态。请在核对来源、差异和提交意图后执行 `submit`。

问答与 commit 命令示例：

```sh
printf '%s\n' '保存这段问答内容' | ./outputs/agentshelf add --stdin --title '问答记录'
./outputs/agentshelf list --search '问答' --json
./outputs/agentshelf export RECORD_ID --output context.md
./outputs/agentshelf github list --repo OWNER/REPO --branch main --json
./outputs/agentshelf --help
```

### 创作项目与 Agent

打开 **创作项目 → 新建项目 → 添加图片 / 视频**，可一次选择多份混合素材。在 **图片处理** 页逐张选择图片，先调整整体光感，再按需选择局部区域或添加文字。点击 **保存项目** 保存参数，**导出成品** 生成新文件；**交给 Agent** 复制项目 ID、修订号和 CLI 路径。光感调整不能重建原片没有记录的光线和细节。

```sh
./outputs/agentshelf project list --json
./outputs/agentshelf content list --json
./outputs/agentshelf media import photo.png --json
./outputs/agentshelf media assets --json
./outputs/agentshelf media create --asset ASSET_ID --title Photo --json
./outputs/agentshelf media show PROJECT_ID --json
./outputs/agentshelf media update PROJECT_ID --revision 1 --file recipe.json --json
./outputs/agentshelf media render PROJECT_ID --revision 2 --output new-photo.png --json
```

`recipe.json` 使用 `show` 中完整的 `recipe` 对象；修订冲突需重新核对，不覆盖较新的手工编辑。

## 数据与账号

| 数据 | 默认位置 |
| --- | --- |
| 网站草稿与写回结果 | `~/Library/Application Support/AgentShelf/WebsiteDrafts/` |
| 网页导入资产 | `~/Library/Application Support/AgentShelf/WebsiteAssets/` |
| 创作项目和社交文案 | `~/Library/Application Support/AgentShelf/CreativeProjects/` 与 `PublicationDrafts/` |
| 媒体原件、项目与成品 | `~/Library/Application Support/AgentShelf/MediaLibrary/` |
| 问答数据库 | `~/Library/Application Support/AgentShelf/notes.sqlite3` |
| 应用安装的 GitHub CLI | `~/Library/Application Support/AgentShelf/Tools/gh/bin/gh` |
| 可重建缓存 | `~/Library/Caches/AgentShelf/` |

网站草稿按来源隔离，包含原文、当前文案和基准版本；保存在本机，写回前不会修改正式来源。应用主动读取用户提供的剪贴板或文本，不自动监控剪贴板。

备份时先关闭应用及 CLI，再复制 Application Support 下的 `AgentShelf` 数据目录。账号绑定等偏好由 macOS UserDefaults 管理，GitHub 凭据仍由 `gh` 管理。

开发时可用 `AGENTSHELF_DATA_DIRECTORY` 指定草稿和数据库目录，用 `AGENTSHELF_CACHE_DIRECTORY` 指定缓存目录；这些变量不替换 macOS 的偏好存储。

## 范围与限制

- 文案 JSON 最大 **1 MiB**；单个预览资源最大 **5 MiB**，合计最多 **32 MiB / 128 个资源**。
- 仓库和分支目录请求预算各 **20 秒**；网站整体读取预算 **60 秒**；随后网页呈现预算 **12 秒**。界面显示实际阶段和资源完成数量，不承诺网络剩余时间。
- 问答单次导入最大 **10 MiB**，输入为 UTF-8 文本。
- 本地文件夹保存后，Git 提交和部署仍需由 Agent 或项目工具继续完成；GitHub 提交成功也不等于网站已上线。

## 开发

```sh
swift build
swift test
```

应用、CLI 共用业务模块：`AgentShelfCore` 处理问答与 SQLite，`AgentShelfWebsite` 处理文案、草稿、本地来源和预览适配，`AgentShelfGitHub` 处理认证、GitHub 来源与发布查询，`AgentShelfMedia` 处理共享项目、素材、图片 / 视频配方与渲染、字幕和社交文案。界面使用 SwiftUI、AppKit 和 WKWebView。

应用图标主文件为 [`assets/app-icon-v1.png`](assets/app-icon-v1.png)，打包时由 `scripts/make-icon.swift` 生成标准尺寸和 ICNS。提交修改前请运行相关测试，避免将个人数据、凭据、缓存或构建产物加入版本库。

视频的 **字幕工具** 支持 SRT 导入导出。自动识别需自行配置本机 `whisper-cli` 和支持中文的多语言模型；本应用不分发或下载引擎、模型，不把进程夹具测试视为真实模型识别验收。录制旁白首次使用时需要麦克风授权；本次验收未采集真实麦克风输入。降噪、人声 / 伴奏分离尚未接入。

## 许可证

本项目代码按 **GNU General Public License v3.0 only（GPL-3.0-only）** 分发。详见 [LICENSE](LICENSE)。

指向 GitHub 的链接使用随应用打包的官方 GitHub 图形，无需在线加载图标。GitHub 图形与商标归 GitHub, Inc. 所有，不适用本项目代码的 GPL 许可证；适用 [GitHub 图形使用政策](https://docs.github.com/en/site-policy/other-site-policies/github-logo-policy)及[官方品牌指南](https://brand.github.com/foundations/logo)。来源与声明见 [GitHubMarkNotice.txt](Sources/AgentShelfApp/Resources/GitHubMarkNotice.txt)。

Copyright (C) 2026 dev-zy23。

第三方依赖、系统框架与模型许可边界见 [依赖与来源](docs/dependencies.md)。
