# AgentShelf 0.2.11 架构

2026-12-11。沿用首个公开版本的 Swift、SwiftUI、AppKit、WKWebView 和系统 SQLite，最低支持 macOS 14。主流程是打开 GitHub 分支或本地网站文件夹，呈现网页、直接编辑文字、保存本机草稿，再由用户或 Agent 写回来源并检查发布。0.1.2 采用目录、默认阅读、显式编辑和连续追加，并整理标准快捷键与手动网站加载；现有数据格式、Markdown 上下文导出与网站草稿保持兼容。

## 设计依据与适用范围

- [Sveltia 内容模型](https://github.com/sveltia/sveltia-cms/blob/136881d39277b710a69028d1b772a8b2083c8bcf/src/lib/services/config/loader.js)与[预览模板](https://github.com/sveltia/sveltia-cms/blob/136881d39277b710a69028d1b772a8b2083c8bcf/src/lib/services/api/methods/register-preview-template.js)：可视编辑需要显式内容模型与渲染适配。本项目借鉴草稿和预览分离，不尝试从任意运行时 DOM 反推源码。
- [Decap 后端配置](https://github.com/decaporg/decap-cms/blob/4589962560fcff888596cce6ee9cf6bcfa339764/dev-test/backends/github/config.yml)：内容字段和后端来源可以分层。GitHub 与本地文件夹因此共享文档、预览、变更清单和草稿流程。上述项目仅作为设计参考，未复制其代码。
- [GitHub Contents API](https://docs.github.com/en/rest/repos/contents#create-or-update-file-contents)用于旧模板纯文案更新；通用整包采用 [createCommitOnBranch](https://docs.github.com/en/graphql/reference/mutations#createcommitonbranch) 的 expectedHeadOid。发生冲突保留草稿，不强推、不绕过受保护分支。

0.1.6 新增通用浏览器页面路径：从项目根、public、dist、build、out 读取现成 HTML/JS/CSS/JSON 产物，使用 `UniversalWebsiteDocument` 保存页面、精确 DOM 文本锚点和受控设计属性。只修改原 Text.nodeValue，不以 live DOM 序列化覆盖框架源码。需要构建的源码由项目自行处理，应用不执行仓库命令。现有 content.json schema 1 模板保留高精度字段映射，不再是通用功能的前提。

`UniversalWebsiteRuntime.js` 是自主实现的编辑/生产运行时；`UniversalWebsiteEditorBridge.js` 提供隔离世界中的选择、输入与撤销。通用页面使用 `agentshelf.design.json`，旧模板使用可选 `_agentshelf`；发布包包含受管理 bootstrap、runtime 和实际引用资产。原始 HTML 除该管理区块外保留字节，生产 CSP 不自动放宽。设计依据和扩展范围见 [可视编辑方案](visual-editor-plan.md)。

## 分层

箭头表示源码调用或依赖；会话接收符合来源协议的实现。

```mermaid
flowchart TD
  UI[SwiftUI / AppKit 界面] --> Session[WebsiteEditorModel]
  Session --> Source[WebsiteProjectSource 协议]
  GitHub[GitHubWebsiteSource] --> Source
  Folder[LocalFolderWebsiteSource] --> Source
  Session --> Document[WebsiteDocument 文案规则]
  Session --> Preview[WebsitePreviewBuilder / 编辑桥]
  Preview --> Document
  Session --> Drafts[WebsiteDraftStore]
  CLI[Agent CLI] --> Drafts
  CLI --> Source
  CLI --> Document
  GitHub --> Gh[gh API / gh 认证]
  Gh --> API[GitHub Contents / GraphQL / Actions API]
  UI --> Notes[共享问答业务层]
  CLI --> Notes
  Notes --> SQLite[(系统 SQLite)]
```

来源层负责读取、修订核对和保存；文档层统一判断可编辑字段及提交前校验；会话层协调当前文档、预览、草稿和取消。用户输入只更新内存与本机草稿，点击提交或明确要求 Agent 提交后才写回来源。GitHub 提交成功与网站发布完成分别显示。

## 预览与系统交互

预览使用所选修订的 HTML、CSS、JavaScript 和图片，注入当前草稿和页面标识。WKWebView 采用临时数据存储及自定义只读资源协议，禁止原生文件访问、外部资源请求和任意导航。编辑桥仅接收主框架、本次 nonce、已知字段 ID 和受限长度纯文本；网页没有账号、原生文件或提交接口。

原生全屏复用同一文档和 WKWebView，隐藏编辑区以外的分栏及工具栏，保留编辑、保存和退出操作。退出时恢复原分栏布局；若窗口原先已处于原生全屏 Space，退出网页呈现不强制退出该 Space。

菜单栏、应用内标准 ⌘C / ⌘V 和 macOS Services 提供主动保存文本的入口，不注册全局 ⌘V，也不持续监控剪贴板。问答原文、追加内容和可选来源链接保存在本机，界面与 CLI 共用规则及存储。

## 问答收藏阅读与编辑

中间目录顶部提供“粘贴收藏”和搜索，右侧默认阅读。原文与追加内容共享一个垂直滚动区，顶部集中复制内容、追加内容、编辑及更多操作；更多菜单只提供 Markdown 导出、删除和纯文本阅读切换；复制统一为原文与追加内容，不再另设“复制给 Agent”。目录和阅读区的“粘贴”子菜单区分新收藏与追加，编辑区保留原生选择、粘贴和删除行为。操作反馈占用目录搜索下的固定空间，4 秒后自动清除，不通过覆盖层遮挡正文。来源链接为折叠的可选信息，不要求 Agent 原会话链接，也不尝试自动定位会话。

`NoteReadingView` 仅负责展示，不持有存储或编辑状态，也不创建自己的垂直滚动容器。`NoteReadingDocument` 先将反引号或波浪号代码围栏与普通内容分离，识别语言标签、更短嵌套围栏和未闭合围栏；代码正文按原始换行、缩进及尾部换行保留，并通过等宽纯文本展示和复制。普通段落、标题和列表使用系统 `AttributedString` 行内 Markdown，通过不滚动的原生 `NSTextView` 排版；同窗左键事件清除其他阅读块及空白位置的选区。GitHub 链接使用本地官方图形附件标识，复制选区时剔除装饰附件，原文、缩进与换行仍不变。移除非 HTTP(S) 链接属性并在打开时再次校验。[Apple 的 Text 属性支持说明](https://developer.apple.com/documentation/swiftui/text/init(_:)-1a4oh)限定了系统渲染范围，因此不承诺完整 Markdown 渲染；纯文本模式直接呈现保存的原文。

`NoteClipboardPolicy` 将主收藏阅读窗口的 ⌘V 路由到新收藏；可编辑输入框、捕获面板及网站区域保留原生 responder 行为。有选区时 ⌘C 复制选区，否则复制整条收藏。`NoteTextEditor` 使用原生文本输入并在粘贴后滚到底部，阅读区在追加段数增加后滚到末尾。提示、日期、摘要及占位文字统一使用黑色。

保存成功且允许切换到新收藏，或更新当前追加目标时，`AppModel` 发出带独立 token 的目录定位请求。`MainView` 等待列表包含目标行后通过 `ScrollViewReader` 定位到顶部并消费请求；连续更新同一条记录使用新 token，普通刷新、检索和分页不主动改变滚动位置，未保存草稿及用户后续选择保持优先。

首页作品展示卡片是作品条目的另一处呈现。预览只额外授权卡片所引用的作品文字字段，桥按真实条目索引绑定复用的 DOM，切换时保留每项最新草稿。文字仍写入既有 schema 1 字段，首页与作品页共用内容，无需迁移已有草稿。

目录的标题与摘要由 `NoteTextPresentation` 简化 Markdown 标记和链接源码，长度由界面控制，结果不写回数据库。正文复制、编辑与 `MarkdownExporter` 导出始终读取 `NoteRecord` 原文；渲染结果不参与持久化。SQLite schema 与原文、后续内容、来源字段沿用现有设计，无需数据迁移。

`NoteDetailView` 在进入编辑时保存基准记录，继续通过更新时间核对并发修改。未保存修改时，“保存并追加”先执行保存，仅成功后打开追加面板。`CaptureSession` 管理输入、保存状态和固定追加目标；“保存/追加并继续”成功后清空输入，保留目标供下一段使用。再次按全局快捷键时，空正文可接收新剪贴板，已有正文则保留并提示；显式“粘贴到正文末尾”才把新剪贴板拼接到输入。保存失败保留完整输入及目标，关闭未保存内容仍需确认。

## 来源、加载与提交

GitHub 绑定复用 GitHub CLI 的认证，显式绑定或选择目录时验证账号并列出其可访问仓库与分支。启动及切换页面只恢复本机账号、仓库、分支和文件夹候选，不启动网络请求或读取网站文件。用户点击“开始加载”后才核对账号与选择并打开网站；本地文件夹也先选择，再手动开始。未加载时保留干净空白，不显示占位图案或说明；来源选择与唯一的“开始加载”按钮位于中间列，不挂载编辑工具栏。空目录说明避免强制纵向固有尺寸，以免分栏在窄列测量时被异常最小高度撑出窗口。换选择先保留草稿并清除旧预览。缺少 gh 时，用户确认后可从官方发布源下载、核验 SHA256，并安装到应用自己的工具目录，不使用管理员权限或修改全局 PATH。项目不随包分发 gh 二进制。

GitHub 来源固定分支 head，再按 Git Tree 和 Blob SHA 读取正式文案与静态资源，避免混合不同修订。目录被截断、文件缺失或资源超限时明确失败；不会把部分快照标记为完整。旧模板纯文案执行一次 Contents PUT，通用修改以一次 GraphQL mutation 提交完整包；请求写入私有临时 JSON 文件，不放入进程参数。写入结果不明确时保留草稿，先核对远端，不自动重试写请求。

本地来源由用户选择项目目录，使用目录描述符和不跟随符号链接的读取方式限制访问范围；保存前重新核对内容、资源摘要及目录身份。单文件更新原子替换；整包先写资源、最后切换 manifest，失败尝试回滚。该保存不代表 Git 提交或网站部署。Agent CLI 读取同一份草稿和基准，调用相同来源协议写回；并发新增修改通过修订和内容核对保留为新的待提交草稿。

`WebsiteLoadProgress` 报告账号、分支、目录、文案、资源和校验阶段。进度数量仅在实际完成读取或校验缓存后增加，不以时间推算完成百分比。仓库和分支目录请求各有 20 秒预算；网站读取默认共享 60 秒总截止时间，资源最多 3 个并行，常规 gh API 最多 4 个执行槽，排队计入请求预算。

0.1.1 的最小修复仅对 `gh api` 的显式 GET 请求，在已分类的网络错误或 HTTP 500–599 服务故障时最多重试一次；两次执行及短暂退避共用原请求截止时间，不延长目录或网站读取总预算。认证、权限、未知命令失败、预算耗尽及写请求不自动重试，取消立即停止重试。通用命令失败使用请求失败提示，不再把未分类原因推断为认证失效；认证与权限错误仍分别处理。

资源读取完成后进入独立的 WebKit 呈现阶段，默认上限 12 秒。DOM、样式、字体和编辑桥就绪后开放编辑。刷新保留旧页面并暂停输入；失败显示实际原因和重试入口，取消不作为错误弹出。过时任务的进度及结果由会话代次校验丢弃。

发布检查只关联对应 commit SHA 的部署或 Pages 运行，不把普通 CI、其他提交或单次 Contents PUT 当作上线证明。未发现相应部署、等待批准、运行中、成功和失败有独立状态；当前仍有未提交草稿时，不展示旧提交的成功状态冒充新文字已上线。

## 目录

```text
Sources/AgentShelfWebsite/    来源协议、文案、文件夹来源、草稿与预览
Sources/AgentShelfGitHub/     GitHub 来源、认证、安装及发布状态 API
Sources/AgentShelfApp/        原生窗口、来源选择、网页编辑和菜单入口
Sources/AgentShelfCore/       问答存储、Markdown 导出、产品配置与路径
Sources/AgentShelfCLI/        问答命令和网站草稿交接
Sources/CSQLite/              系统 SQLite 的模块声明
Tests/                       持久化、来源、并发、预览及原生生命周期回归
assets/                      当前应用图标源文件与设计说明
scripts/                     App、内置 helper 和外置 CLI 打包
docs/                        架构与验证记录
work/                        本机中间文件和隔离验收数据，不纳入版本库
outputs/                     本机构建产物，不纳入版本库
```

产品名、版本和 Bundle ID 统一由 `ProductInfo` 定义。内置 CLI 位于 `Contents/Helpers/agentshelf`，与主程序分目录，以兼容默认大小写不敏感的 Mac 卷。

## 数据与资源

| 数据 | 持久副本与限制 | 失败与生命周期 |
| --- | --- | --- |
| 正式文案 | GitHub 分支或所选目录；UTF-8 最多 1 MiB | 校验及修订检查通过后才保存；失败保留原件 |
| 本机草稿 | `Application Support/AgentShelf/WebsiteDrafts`；按来源与文档隔离 | 私有权限、原子写入、跨进程锁；不作为缓存淘汰 |
| 网站资源 | 单文件最多 5 MiB、总计 32 MiB、最多 128 项 | 只读允许的静态资源，不读 `.git`、`.env` 或隐藏路径 |
| GitHub 快照 | 最多 5 份且总计不超过 64 MiB | 可重建缓存；按账号、仓库、分支和 head 隔离 |
| 加载与网页消息 | 当前会话中的阶段、nonce、已知字段和纯文本 | 取消、超时或来源变化后丢弃过时回调 |
| 保存与提交回执 | 草稿关联的修订、commit SHA 和链接 | 本地保存、GitHub 提交和网站发布分别处理 |
| 问答记录 | `Application Support/AgentShelf/notes.sqlite3` | SQLite WAL、事务和 schema 迁移；支持 Markdown 导出 |
| GitHub 凭据 | 由 gh 管理；应用不复制 token | 账号变化须重新核对，不能跨账号复用缓存 |

诊断提示不主动记录正文、剪贴板或凭据。CLI 的显式读取、导出和 JSON 输出按用户命令返回相应内容。版本库及发布包不得包含本机数据库、草稿、缓存、凭据或隔离验收资料。

## 验证

验证包含问答阅读与代码保真、捕获面板连续保存和追加、共享文案规则、两来源修订冲突、跨进程草稿、账号变化、超时与取消、实际 WebKit 生命周期、原生全屏和 GUI—CLI 交接。真实站点仅用于获准的只读样本核对；网站写入使用替身或临时本地项目。已执行结果与未验证边界见 [validation.md](validation.md)。

版本按用户最新约定默认仅递增修订号；此前误分配的 0.2.0 已纠正为 0.1.2。GitHub 图形的出处与商标使用说明见应用资源中的 GitHubMarkNotice.txt，未纳入 GPL 代码授权范围。

通用文档预先建模受限字体、图片、位置和插入；0.1.6 开放文字，0.1.7 开放字体、字号、颜色、字重和对齐，0.1.8 开放图片替换，0.1.9 开放移动与宽度，0.1.10 开放插入文字。高级草稿使用 WebsiteDrafts/v2 独立命名空间，保留旧根目录草稿字节；旧 CLI 不会把高级草稿误判为纯文字。页面/资产注册表与持久投影分开，访问路由或导入后撤销不产生虚假修改。

0.1.5 的“重新读取仓库/文件夹”始终执行真实来源读取；保留草稿与当前页面，单独的本机预览动作不冒充来源刷新。显式刷新不采用旧快照 fallback；发生文案基准冲突时保留原页面和基准，明确暂停提交。

通用整包写回使用一次 GraphQL `createCommitOnBranch(expectedHeadOid)`，资源摘要也属于基准；精确核对旧 head、遵守分支保护。请求通过私有临时文件传入 gh，不放入进程参数；单次预算 8 MiB，超限保留草稿。旧模板纯文案保留 Contents PUT 路径。未知写入结果不重试，先核对对应提交。

本地整包保存先写不可变资产、runtime 和 HTML，最后切换 manifest，失败尝试回滚；普通文件系统多文件操作不宣称整体原子。私有图片库位于 `Application Support/AgentShelf/WebsiteAssets`，实际解码 PNG/JPEG/WebP，限制 5 MiB、单帧、8192 边长 / 16MP，SHA256 不可变去重，仅发布实际引用资产。

通用预览每次使用独立只读来源，支持同源 module、fetch 与根路径资源。桥消息限主框架、nonce 和已知字段；Swift 严格验证 manifest，拒绝未知字段、脚本、任意 CSS、越界路径和未批准资产。路由切换暂停旧页编辑，验证后重建；单纯发现页面不增加持久修改。

受控字体属性使用 inline important 以覆盖原站规则；恢复时保存原值和原 priority。针对 WebKit 同值切换 priority 的合并行为，仅在恢复 priority 不同时先删除并结算样式，再恢复，避免撤销后仍显示覆盖色。动态复用文字以 selector、节点索引和原文共同区分，已应用补丁的重选沿用原锚点。

网页资源通过 App、helper 实际可执行文件目录及模块所属 bundle 定位；独立 CLI 携带相邻资源 bundle，不依赖构建机路径。生产运行时附完整 GPL 许可。退出取消只读加载和状态查询，推进会话代次并保存草稿；真正写回仍等待回执保存完成。

图片锚点保存原 src、srcset 与直属 picture sources 的语义身份；运行时整组校验属性所有权，避免框架切图后恢复另一张图片的响应式来源。导入回执核对 nonce、选择及当前身份；只发布被实际引用的私有资产。预览重建仅提供持久引用的图片字节。浮动栏和网页焦点使用同一撤销 / 重做入口，原站输入框保持原生撤销。Native 收集使用完整文档读回，提交基准推进后仍能准确保存回到最初内容的撤销操作。

文字块移动保留原 DOM、position、transform 和流式占位，通过受限的归一化 position 与独立 CSS translate 呈现；宽度先布局再测量位置。容器尺寸观察只触发布局重算，不改草稿；窄屏无覆盖时回到原布局，无法安全换算的布局显示原因并拒绝移动。

插入文字使用独立 UUID 记录，与原网页元素补丁分开；文本、样式、位置和宽度始终更新同一条 insertion，不把输入解释为 HTML。编辑与生产共用 runtime，安全内容容器内以 absolute 叠放，窄屏回到普通文档流。原有绝对定位子项、裁切或特殊变换可能使容器不安全，此时向上查找安全区域或明确拒绝；长文在允许的区域可见溢出。空 body 可临时获得视口最小高度，删除最后一项时恢复原容器样式。节点按 UUID 复用，非活动缓存最多 100 个，源页面重绘后重新挂载。

插入入口仅在编辑模式显示；点选放置、Esc 取消、删除和撤销沿用同一文档及预算校验，取消不新增改动。面板按实际高度限制在视口内并可滚动。无可执行脚本的空白静态页可以就绪；存在脚本的空壳继续等待真实内容，保留既有有限呈现时限。

媒体功能的共享素材、参数化编辑与渲染职责见 [media-architecture.md](media-architecture.md)。0.2.0 接入共享创作项目及三页媒体工作区，沿用现有网页与问答存储。

创作界面统一采用 `StudioWorkspaceFrame`：头部按固有高度固定在顶部，内容区占据剩余可用空间；空状态和有素材状态使用相同容器。`StudioAdaptiveToolbar` 统一靠左与窄栏换行，不能依赖 `ViewThatFits` 的默认居中。布局回归解析实际几何锚点，同时校验顶部 / 左侧定位及内容填充，不能仅断言元素仍在窗口内。手机预览使用固定 393×852 逻辑画布，外壳和内部内容一起等比缩放，画布之外的标题与平台控件独立排版。

0.2.2 的 Agent 协作沿用本机业务与存储：`CreativeAgentService` 提供项目、素材、平台草稿与成品回接，`AgentExchangeService` 提供冻结快照导出及新副本导入；`AgentGateway` 同时供 GUI、CLI、stdio MCP 使用，统一错误与聚合使用统计。没有网络监听、自动平台发布或新的外部运行时依赖。旧 CreativeProject 文档缺少多草稿／成品／附件字段时按空列表读取，原有主草稿引用继续有效。接口及记录范围见 [agent-interfaces.md](agent-interfaces.md)。

0.2.3 让首次视频原件导入与初始时间线关联在同一次 CreativeProject CAS 中完成；已有剪辑配方不因新增原件而追加或覆盖。`videoProjectID` 继续作为既有单条时间线的关联字段，Agent 与旧 CLI 可显式创建并关联或关联独立文档，双方修订和素材范围均需校验。目录监听只观察元数据目录，原子文件替换事件合并后经统一探测读取；回前台和切换工作页也触发同一探测。有未保存内容、待关联的冲突副本或媒体任务时保留现有编辑并延后，只有发生变化的子文档重新加载。

0.2.4 的 `MediaEditingAgentService` 读写同一图片／视频完整配方，`MediaAgentValidation` 共用类型、数值、原件范围和真实时长校验；`MediaRenderAgentService` 冻结子文档、配方摘要与来源文件摘要，复用现有 ImageRenderer / VideoRenderer，登记带真实来源修订的成品。更新前核对父子修订，子 CAS 已成功后的关联变化返回可恢复回执；新工具共用持久幂等日志，锁只包围短元数据 IO。Agent 渲染通过非阻塞文件租约限制重型任务并发；旧修订产物和未确认关联不会冒充当前草稿已更新。没有新增第三方包、运行时或模型。

0.2.5 的视频播放位置由 AVPlayer 实际时间观察驱动，独立播放线视图只更新红线，不以墙上时钟外推视频位置，也不依赖 Canvas 重新评估同一个 player 引用。时间线跟随当前预览的冻结配方与时长；配方已修改时显示更新提示，避免把旧画面映射到新片段。视频与字幕工具共用一行头部，轨道及参数区紧凑排布，预览占用剩余高度，参数可收起；原生播放器继续等比显示画面。

0.2.6 在每个片段的 AVVideoComposition layer 上使用与原声相同的时间线包络控制透明度；无音轨时仍作用于画面，每段显式重置初始透明度。淡入、淡出重叠时补齐斜率交点，避免两端为零时整段成为零。背景为黑色，独立字幕层保留自己的显示时间，独立音轨保留声音包络。

0.2.7 的视频文字使用可选 fontName，nil 继续省略编码字段并采用原 Helvetica 路径，旧配方 canonical JSON 和摘要不变。显式字体交给 CoreText 本机解析，不分发字体；GUI 图片／视频共用系统字体选择器，Agent 完整配方通过既有严格往返校验。

0.2.8 的编辑预览改为只读、内存中的 AVComposition / AVVideoComposition / AVAudioMix；AVPlayer 不接收仅供离线导出的 CoreAnimationTool。`VideoCaptionRenderer` 共用 CoreText 字形、文字框和定时图层，原生 contentOverlayView 的 AVSynchronizedLayer 与播放器时钟同步；文字样式修改复用当前媒体资产，片段或混音变化短防抖准备新合成。预览任务独立于成品导出，代次校验丢弃过时结果；播放位置和状态按安装时的最新值恢复。暂时无效的输入保留最近有效预览并显示原因。准确离线成片及修订另行保留用于封面和登记，实时预览不产生素材库成品或新增项目修订。

0.2.9 按独立音轨 UUID 分行显示，重复素材或相同角色不会合并；时间线限高滚动，时长固定在底部。显示使用当前预览配方与原件时长，继续共用原生播放时钟；素材库的已添加数量使用当前编辑配方。纯显示改动不迁移配方，也不自动添加声音或改变原声音量。

0.2.10 对每段变速时长只量化一次，使用同一 CMTime 累加视频片段、合成指令和原声的时间边界；导出使用同一准确时间范围，避免分别累加浮点秒数形成无指令空隙。准备完成后校验内存合成的有效性，失败时返回明确错误，不把无效合成作为成功预览。已有配方及用户倍速值保持原样。

0.2.11 的画面透明度与音量渐变共用量化包络：保留准确 CMTime 首尾，合并同刻度端点，直接用相邻端点构造正时长区间，避免分别量化起点和时长造成重叠并触发 AVFoundation 异常。小于一个刻度的淡化视为零；剪切或变速后不足一个刻度的片段在调用系统合成前返回明确错误。原声时间边界保持 CMTime，不经浮点秒数往返；不改用户配方或数据格式。
