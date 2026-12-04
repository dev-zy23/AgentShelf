# 可视网页编辑扩展方案

日期：2026-12-05。产品继续使用 `0.1.x`，默认按修订号更新；实际版本以 `ProductInfo` 为准。
2026-12-05 已获开发授权。下文区分现有功能与后续实施目标；应用代码按小功能逐次修订并同步 GitHub，正式网站写入仍由用户提交动作或明确的 Agent 指令触发。

## 已批准的通用方向

- 网站功能面向通用浏览器页面，不写死 home/works 等栏目。当前网站用作兼容验证，不新增其业务内容。
- 以普通 HTML/JS/CSS、已有构建产物和同源资源为首批通用输入；TSX/Vue SFC/服务端源码需要可运行构建产物，不自动执行仓库构建脚本。
- 通用 DOM 定位、文字、样式、图片、移动及插入采用同一 manifest/runtime；现有 schema1 作为高精度兼容路径保留，不能成为通用路径的前提。
- 保存通过受管理的 manifest、runtime、资产与 HTML 引用注入落到项目，不要求每个网站手工迁移成某一内容 schema；不能只在 App 预览中临时生效。
- 新增“重新读取来源并刷新”动作；代码更新与草稿组合，正文基准改变则保留草稿并提示冲突。
- 全程 main 普通 commit；不建分支、不打 tag、不建 GitHub Release。每个完成的小功能递增修订号。

## 本轮范围与技术选择

- **已采用**：原生 Swift / SwiftUI / AppKit 宿主、WKWebView 预览、共享 `AgentShelfWebsite`、GitHub 与本地来源、持久草稿和 Agent CLI。
- **已完成 0.1.4 / 0.1.5**：首页作品卡片文字绑定与重新读取来源；保持既有数据和旧草稿兼容。
- **0.1.6 通用基础**：DOM 文本锚点、manifest/runtime、版本化草稿、私有资产库和两来源整包写回；字体、图片、移动与插入按后续补丁开放。
- **0.1.7 文字样式**：浮动栏开放受控字体、字号、颜色、字重与对齐；同时验证生产运行时、动态复用文字和独立 CLI 的资源分发。
- **0.1.8 图片替换**：原生选择静态 PNG/JPEG/WebP、私有原件去重、动态图片身份、撤销 / 重做、重开与正式写回。
- 保留当前项目渲染器与原生宿主，不直接替换为整套网页构建器，也不从临时 DOM 反推任意站点源码。
- 新能力必须进入正式文档并由生产站点 renderer 消费；只在 App 的 DOM 或注入 CSS 中生效不算完成。

## 参考与取舍

| 主要证据 | 借鉴与取舍 |
| --- | --- |
| [GrapesJS Storage](https://grapesjs.com/docs/modules/Storage.html)、[固定版本字体样式配置](https://github.com/GrapesJS/grapesjs/blob/dd08593b038da7d835bca396de99b77d82ad9edd/packages/core/src/style_manager/config/config.ts#L109-L119) | 借鉴结构化 Project JSON 与受控样式；不以导出的 HTML/CSS 自动替换现有站点。 |
| [Puck Data](https://github.com/puckeditor/puck/blob/6dc663014285b9b4995c068a6222c6299fd657f4/packages/core/types/Data.tsx#L28-L75)、[Render](https://puckeditor.com/docs/editor/api-reference/components/render) | 借鉴稳定组件、属性和受控块；其编辑/发布需匹配 Config 与 Data，整体引入意味着 React 适配，暂不采用。 |
| [Tiptap FAQ](https://tiptap.dev/docs/guides/faq)、[Persistence](https://tiptap.dev/docs/editor/core-concepts/persistence) | 可参考单块富文本建模与持久化；不把富文本编辑器等同于任意网页布局编辑器。 |

这些实现仅作设计参考，本提案不复制第三方代码；若后续引入依赖，单独核对所选版本许可证与商业扩展边界。

## 拟议交互

- 选中文字块，显示字体、字号、颜色和对齐工具；文字选择与移动手柄分开，拖动不会误当成选字。
- 点击图片可“替换图片”，保留原来的版面尺寸与适配方式，导入内容纳入同一份草稿和撤销历史。
- 顶部“插入 → 文本”后，在网页点击或拉框即可输入长文本；文本框可拖动、调整宽度，并随内容增高。
- 自由定位是明确支持的目标，不用“只能调整顺序”替代用户提出的 PPT 式移动；流式重排作为另一种可见的布局方式。
- 全屏网页预览继续保留；属性工具采用浮动条或可收起面板，不长期遮住网页。

## 共享文档、实体与操作

- `ContentEntity` 持有稳定 ID 与正文或图片引用；一个实体可以在首页卡片和作品详情等位置复用。
- `ElementInstance` 持有独立 ID、entityID、pageID、containerID、顺序和展示属性。内容修改默认同步引用实例，样式默认仅影响所选实例。
- “仅此处文字不同”须显式拆分实体，不能偶然覆盖其他引用；适配器负责说明当前字段是否共享。
- 新增/移动元素用持久 ID，不能继续用数组下标作为身份；schema1 的旧字段路径保留兼容映射。
- `WebsiteOperation` 使用类型化操作：`setText`、`setTypography`、`replaceImage`、`moveElement`、`insertText`、`removeElement`。
- 样式只接收受限字体 ID、字号、字重、规范颜色等值，不接收任意 CSS、脚本、外部 URL 或原生文件路径。
- 页面点击位置映射到适配器声明的区域；必要时创建受管理的自由区块，让用户在网页上插入，而不要求用户理解 DOM。任意 HTML/脚本不能直接进入正式文档。
- 共享文档层验证并应用操作、产生反向操作与差异；一次拖动合并为一个 undo 单元，连续输入合并规则明确。
- 原生控件与网页桥都提交同一操作，不各自维护第二份文档；网页几何只是输入，持久化由共享层裁定。
- 桥消息延续主框架、nonce、会话代次和长度检查，并增加元素 ID、操作类型与属性范围校验。

## 分层与职责

箭头表示调用/使用；来源实现由协议分派，界面与 CLI 不直接拼装远端写请求。

```mermaid
flowchart TD
  UI[SwiftUI 工具栏与 WKWebView] --> Session[WebsiteEditorModel]
  Session --> Doc[共享文档 / typed operations / undo]
  Doc --> Adapter[Adapter 能力与序列化]
  Adapter --> Preview[预览与生产 renderer 契约]
  Session --> Draft[DraftStore / 资产 / 提交意图]
  Session --> Source[WebsiteProjectSource]
  CLI[Agent CLI] --> Doc
  CLI --> Draft
  CLI --> Source
  Source --> GitHub[GitHub blobs / tree / commit / ref]
  Source --> Folder[本地不可变 assets / manifest 切换]
```

适配器声明每个元素允许的文字、字体、颜色、图片、移动与插入能力，以及合法容器、布局约束和 schema/renderer 版本。
旧模板保持文字能力；只有确认生产 renderer 支持新文档后才开放新能力，升级模板须单独展示文件差异并获明确提交。

## 桌面、手机与布局

- 分开保存内容、实例展示与布局；定义少量明确断点，基础值继承，手机覆盖值显式保存。
- 同时建模流式重排和自由定位；选中自由文本后可像 PPT 一样移动位置，不保存当前屏幕像素偏移。
- 只有声明为自由布局的容器才允许定位；坐标相对容器内容框，明确单位、宽高、边界与缩放换算。
- 桌面自由定位必须有手机策略：默认按合理顺序流式排列，允许明确的手机布局覆盖；断点继承/独立调整须可见，并在两种宽度预览验收。
- 字体使用跨平台可用的字体集合或已有站点字体；新增字体文件属于后续资产能力，须核对分发授权。

## 来源协议与提交包

以下为拟议接口形状，具体命名在实施时收敛；旧单文案保存入口可包装成单文件变更包。

```swift
struct WebsiteBaseVersion {
    let headRevision: String? // GitHub commit；本地为空
    let files: [RelativePath: FileVersion] // Git blob、SHA256 或明确 absent
}
struct WebsiteChangeSet {
    let id: UUID
    let base: WebsiteBaseVersion
    let changes: [WebsiteFileChange] // put / delete；payload 引用草稿不可变资产
    let digest: String
}
func save(changes: WebsiteChangeSet, message: String) async throws -> WebsiteSaveReceipt
func reconcile(_ intent: WebsiteWriteIntent) async throws -> WebsiteSubmissionState
```

路径统一相对选定项目根，明确 `resourceRoot` 映射；两来源共用路径、schema、引用完整性、容量与类型校验。
快照增加文件版本清单，回执增加提交包摘要、各文件结果版本与提交意图 ID；不能只用 content blob 代表整套修改。

## GitHub 与本地的准确事务边界

GitHub：固定基准 commit H/tree T，上传新 blob，以 `base_tree:T` 创建增量 tree，再以 `parents:[H]` 创建 commit C，最后仅发布一次分支更新。
必须提供 base_tree，以保留未修改文件；图片二进制用 Base64。见 [Blobs](https://docs.github.com/en/rest/git/blobs#create-a-blob)、[Trees](https://docs.github.com/en/rest/git/trees#create-a-tree)、[Commits](https://docs.github.com/en/rest/git/commits#create-a-commit)。
REST [Update reference](https://docs.github.com/en/rest/git/refs#update-a-reference) 的 `force:false` 是快进检查，没有精确旧 SHA 参数；先 GET 再 PATCH 不能宣称严格 CAS。
建议最终用 [GraphQL updateRefs](https://docs.github.com/en/graphql/reference/git#updaterefs)，传 `beforeOid:H, afterOid:C, force:false`；官方支持旧值条件及原子更新。小提交也可用 [createCommitOnBranch](https://docs.github.com/en/graphql/reference/commits#createcommitonbranch) 的 `expectedHeadOid`。
上传对象不等于分支已发布；只在最终更新成功后产生提交回执，继续遵守账号核对、分支保护与权限，不强推或自动改基准。
写前持久化 intent/阶段/C；最终更新超时或取消后保留不确定状态，通过读取已知 commit 与分支关系核对，不盲目重试。clientMutationId 不作为已保证的幂等键。

本地：新图片采用摘要命名的不可变路径，先完整落盘，再核对文档基准、目录身份和文件版本，最后原子替换唯一可变 manifest。
旧 manifest 始终引用完整旧资产；失败最多留下未引用新资产。替换图片默认改变引用，不原地覆盖旧图片，不随提交立即删除旧资产。
这保证引用一致性，不声称多个普通文件能整体原子 rename；任意 HTML/CSS/JS 多文件覆盖需要另设日志/恢复或受管理的生成目录方案。
沿用目录描述符、拒绝符号链接与越界、同项目跨进程锁；NSFileCoordinator 不代替多文件事务。

## 草稿与 Agent CLI 兼容

- 卡片文字小修沿用 schema1 与现有草稿，全部既有草稿保持原位、原字节、基准和回执，不自动迁移或覆盖。
- 新排版/媒体文档单独版本化；新草稿存 formatVersion、base manifest、资产引用、generation、变更摘要与 intent。
- 新格式使用独立存储命名空间，避免旧 CLI 忽略新增字段后误判“无修改”；旧格式始终可读，显式升级前保留原件。
- 升级后沿用草稿身份；成功写入并核验新格式后才切换索引，失败保留旧草稿，未知格式明确拒绝而非降级保存。
- `hasChanges` 比较完整包；`markSubmitted/rebasePendingAfterSubmission` 核对 generation/提交摘要，保留 Agent 提交期间新增的样式、文本与图片。
- `website show --json` 增加样式、位置、元素及资产路径/大小/摘要差异；不默认输出整张图片的 Base64。
- 保留 drafts/show/context/submit/status；submit 使用共享校验和来源协议，冲突核对整个包，status 仍关联确切 commit 的部署。

## 拟议目录与资源

```text
Sources/AgentShelfWebsite/Editor/    共享元素、实体、操作、undo 与校验
Sources/AgentShelfWebsite/Adapters/  schema1 兼容、v2 能力和序列化
Sources/AgentShelfWebsite/           来源协议、草稿/资产、预览与本地事务
Sources/AgentShelfGitHub/            多文件 Git 对象、CAS 发布与结果核对
Sources/AgentShelfApp/               原生属性控件、选中态与网页交互装配
Sources/AgentShelfCLI/               同一文档/草稿/变更包的 Agent 入口
Tests/                              模型、两来源、迁移、桥与生产渲染夹具
```

目录为拟议拆分，实施到对应职责时才创建；不为本次卡片小修搬动现有文件。

| 数据 | 可信副本与磁盘生命周期 | 内存与失败策略 |
| --- | --- | --- |
| 正式文档/资产 | GitHub 分支或所选本地目录 | 固定快照，校验与提交前不改来源 |
| 草稿/导入图片/intent | 私有草稿库，原子 manifest＋不可变文件，不作缓存淘汰 | 按需读取；磁盘不足保留旧稿，未被任何草稿/intent引用的孤儿才可清理 |
| 原图与预览图 | 原图保真，缩略图可重建 | 限字节和像素，按展示尺寸解码；不得把仅 5 MiB 视为低内存保证 |
| 快照与预览缓存 | 按账号/来源/修订隔离，沿用现有限额 | 可淘汰，不得连带删除唯一草稿资产 |

先沿用 1 MiB manifest、5 MiB/资源、32 MiB/128 资源边界；新增图片像素上限、上传总预算与磁盘峰值在代表性负载中测定。

## 实施顺序与验证

1. 独立完成首页卡片既有字段绑定：双向映射正确、同实体实例同步、草稿与正式内容保真，schema/草稿零迁移。
2. 落共享模型、能力声明、typed operations/undo、格式版本和两来源变更包，先通过旧文字与 CLI 全回归。
3. 实现字体/字号/颜色、图片导入与正式 renderer 适配，验证保存后重开及真实部署产物一致。
4. 实现容器内拖动、新文本与断点布局；两来源共用同一规则，桌面/手机及编辑/预览一致。
5. 验证旧草稿不变、格式升级失败可恢复、图片独立改动、并发 GUI/Agent 保存、undo/redo 和切页恢复。
6. 注入 GitHub head 变化/权限拒绝/发布超时、本地各写入阶段崩溃与低磁盘，确认无半套引用、无丢稿、无重复提交。
7. 新能力验收使用 fake GitHub 与临时目录；真实网站只读，远端与正式本地写入仍须明确授权或用户提交动作。
