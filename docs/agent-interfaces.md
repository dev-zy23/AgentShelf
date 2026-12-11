# Agent 接口与本机使用记录

AgentShelf 0.2.12，2026-12-11。创作项目的 GUI、CLI 和 MCP 使用同一业务层及本机数据。原件复制入库，不覆盖来源文件；写入使用准确修订号。应用无需保持打开，但 Agent 与应用必须使用同一数据目录。

## 接入

应用内打开 **创作项目 → Agent 协作 → MCP 连接配置**，复制本机 helper 路径与配置。配置中的 `command` 是可执行文件，`args` 是 `["mcp"]`。按客户端要求填写；有些客户端采用 `mcpServers` JSON，有些使用其他配置格式。应用不会替用户修改其他软件的配置。

```json
{
  "mcpServers": {
    "AgentShelf": {
      "command": "/Applications/AgentShelf.app/Contents/Helpers/agentshelf",
      "args": ["mcp"]
    }
  }
}
```

目前提供本机 stdio MCP，支持协商 `2025-11-25` 与 `2025-03-26`。客户端完成 `initialize` / `notifications/initialized` 后调用 `tools/list`、`tools/call`；支持 `ping`、请求取消和起止阶段通知。stdout 仅包含 JSON-RPC。没有 HTTP 监听地址；云端 Agent 不能仅凭 Mac 文件路径读取文件，需由能在这台 Mac 执行命令的客户端接入，或显式传递导出的项目包。

应用更新后，在 Agent 客户端重新连接 MCP，以加载新 helper 与最新工具清单；已运行的旧 stdio 进程不会因 app 替换而自动更新代码。

CLI 的所有新接口都通过同一个入口调用，参数和返回值为 JSON：

```sh
agentshelf agent list-tools --json
agentshelf agent call list_projects --stdin --json <<'JSON'
{"query":"抖音 视频号 20261206"}
JSON
agentshelf agent call create_project --stdin --json <<'JSON'
{"title":"抖音 视频号 20261206","idempotency_key":"create-20261206-01"}
JSON
```

也可使用 `--file request.json`。未安装到 PATH 时，使用 app 内 `Contents/Helpers/agentshelf` 或构建产物 `outputs/agentshelf`。`AGENTSHELF_DATA_DIRECTORY` 与 `AGENTSHELF_CACHE_DIRECTORY` 用于显式隔离数据；同一会话中的 App、CLI 和 MCP 应保持一致。

## 工具清单

`agent list-tools` / MCP `tools/list` 返回实际 JSON Schema，是字段与限制的权威来源。工具名使用下划线，写入参数采用稳定 ID；标题搜索遇到重名返回列表，不自动选择写入对象。

| 工具 | 主要输入 | 结果与用途 |
| --- | --- | --- |
| `get_capabilities` | `{}` | 当前版本、全部工具、平台、容量限制、传输与统计启用状态 |
| `list_projects` | 可选 `query` | 标题搜索、项目 ID、修订与关联引用 |
| `create_project` | `title`，可选 `idempotency_key` | 新创作项目和初始文案草稿 |
| `get_project` | `project_id` | 完整创作项目、准确修订，以及已关联的 `video_project` 文档（没有时为 null） |
| `list_assets` | 可选 `project_id` | 原件记录及真实本机路径；项目内保留素材顺序 |
| `import_asset` | `path, project_id, expected_revision`，可选 `idempotency_key` | 复制、SHA256、真实媒体检查、去重、登记并挂到项目；首次视频导入还会准备并关联时间线，返回新项目修订 |
| `create_video_project` | `project_id, expected_revision`，可选 `title, idempotency_key` | 为已导入视频准备初始时间线；已有合法时间线原样返回，`created` 标识是否新建 |
| `attach_video_project` | `project_id, expected_revision, video_project_id, video_revision`，可选 `idempotency_key` | 关联已存在的视频剪辑文档，核对准确修订与素材范围；不替换已有关联的其他时间线 |
| `create_image_project` | `project_id, expected_revision, asset_id`，可选 `title, idempotency_key` | 创建并关联图片精修文档；已有合法映射原样返回 |
| `get_image_project` | `project_id, asset_id` | 只读获取完整图片配方；未准备时返回 `not_ready` |
| `update_image_project` | `project_id, expected_revision, asset_id, image_revision, recipe`，可选 `title, idempotency_key` | 校验并保存完整图片配方，返回新图片修订 |
| `get_video_project` | `project_id` | 只读获取已关联的视频时间线与完整配方 |
| `update_video_project` | `project_id, expected_revision, video_revision, recipe`，可选 `title, idempotency_key` | 修改片段、字幕、音轨和输出参数，返回新时间线修订 |
| `import_video_subtitles` | `project_id, expected_revision, video_revision, path`，可选 `idempotency_key` | 追加 UTF-8 SRT 为可编辑定时文字，保留已有标题及字幕 |
| `export_video_subtitles` | `project_id, video_revision` | 返回 SRT 内容与私有副本路径；包含全部定时文字（含标题），不改时间线 |
| `render_image` | `project_id, expected_revision, asset_id, image_revision, format`，可选 `idempotency_key` | 输出 `png` 或 `jpeg` 新成品并关联创作项目 |
| `render_video` | `project_id, expected_revision, video_revision`，可选 `idempotency_key` | 合成 MP4（含定时文字与混音），登记成品并关联项目 |
| `render_video_cover` | `project_id, expected_revision, video_revision, video_artifact_id`，可选 `time, idempotency_key` | 从该时间线准确修订的真实成片截出 PNG，记录帧时间与来源成品 |
| `list_drafts` | `project_id` | 项目全部平台草稿 |
| `create_draft` | `project_id, expected_revision, platform, format`，可选 `title, body, idempotency_key` | 新草稿及更新后的项目；保留其他平台草稿 |
| `get_draft` | `draft_id` | 当前文案、素材顺序、封面和草稿修订 |
| `update_draft` | `draft_id, expected_revision, patch` | 只更新 patch 中的字段，返回新的草稿修订 |
| `add_artifact` | `path, project_id, expected_revision, role`，可选 `idempotency_key` | 成片、封面、图片、音频或字幕副本入库并关联项目 |
| `list_artifacts` | `project_id` | 项目成品与字幕记录、角色和真实本机路径 |
| `export_package` | `project_id, draft_id, expected_revision, output` | 新文件夹中的所选平台文案、话题、素材及视频草稿的字幕副本；修订对应草稿 |
| `export_project` | `project_id, expected_revision, output` | 含原件、编辑配方、全部平台草稿、引用成品和字幕的可编辑项目包；修订对应创作项目 |
| `inspect_project` | `path` | 校验项目包并返回名称及数量，不修改用户库 |
| `import_project` | `path`，可选 `idempotency_key` | 校验全部文件后，以新 ID 导入完整副本 |

平台值：`douyin`（抖音）、`wechatChannels`（视频号）、`xiaohongshu`（小红书）。格式值：`imagePost` / `videoPost`。平台预览与素材包是本机模拟与导出，不代表平台接受或发布成功。

业务记录和可编辑包中的 `createdAt/updatedAt` 沿用本机文档格式，为自 `2001-01-01T00:00:00Z` 起的秒数；使用统计的日期为 ISO 8601。媒体 `duration` 及全部处理耗时使用秒，尺寸使用像素，大小使用字节。

## 典型交接

1. `list_projects` 找目标，使用返回的项目 ID 调用 `get_project`。
2. `import_asset` 传本机文件路径与项目当前 `revision`。成功后使用返回的**新项目修订**处理下一次导入。
3. `list_assets` 取得每项 `asset`（含 SHA256、byteCount、width、height、duration 等适用字段）与 `path`。读取这些原件；处理后生成新文件，通过 `add_artifact` 交回。
4. `list_drafts/get_draft` 读取目标平台草稿，或 `create_draft` 新建平台版本。
5. `update_draft` 设置文案以及成品 ID；素材字段引用的是 **artifact ID**，不是原件 asset ID 或文件路径。图片先后顺序由 `ordered_image_ids` 决定。
6. App 中点击 **读取 Agent 更新** 查看结果。刷新先保存手工修改；修订冲突不会静默丢弃手工内容。
7. `export_package` 固定草稿修订，导出发布用副本。`export_project` 用于交接继续编辑；两个动作均不向社交平台上传。

`update_draft.patch` 支持 `title, body, topics, platform, format, ordered_image_ids, video_artifact_id, cover_artifact_id`。省略字段保持原值；文字和列表传 `null` 可清空，视频／封面引用传 `null` 可移除。平台与格式必须是支持的枚举值。

```json
{
  "draft_id": "从 get_draft 取得的 ID",
  "expected_revision": 3,
  "patch": {
    "title": "今日自然光",
    "body": "处理后的视频配文。",
    "topics": ["日常", "创作"],
    "platform": "wechatChannels",
    "format": "videoPost",
    "video_artifact_id": "从 add_artifact 取得的 artifact.id",
    "cover_artifact_id": "封面 artifact.id"
  }
}
```

`add_artifact.role` 支持 `image, video, audio, cover, subtitle`。图片／视频／音频先真实解码，字幕单独校验 UTF-8 SRT 并存为附件。保存字幕附件不会自动把字幕烧录进视频；现有视频页可导入 SRT，`media` CLI 可读写完整时间线配方。

## 视频原件与剪辑文档

创作项目的 `assetIDs` 是原件；`videoProjectID` 是当前剪辑文档的关联，剪辑文档中的 recipe 保存片段、字幕、音轨和输出参数。视频进了原件库，不等同于一个独立剪辑文档已经关联。

`import_asset` 在项目尚无视频时间线时，按项目视频原件的顺序准备默认 1080×1920、30fps 时间线，与素材引用一次保存到创作项目。已有时间线时只添加可选原件，保留既有截取、字幕与配乐，不自动把新视频拼到成片末尾。`add_artifact(role:video)` 是交回成品，不修改已有时间线。

旧数据已导入视频但缺少关联时，可调用 `create_video_project`；已有剪辑文档则优先调用 `attach_video_project`，保留其原配方。创建和关联均支持幂等键及准确项目修订。`get_project.video_project` 便于 Agent 直接核对最终链接和配方。

```json
{
  "project_id": "创作项目 ID",
  "expected_revision": 5,
  "video_project_id": "已由 media create 创建的剪辑文档 ID",
  "video_revision": 1,
  "idempotency_key": "attach-existing-video-01"
}
```

独立 `media create --asset ID` 保留创建库内剪辑文档的用途，不隐式猜测所属创作项目。若需同时关联，指定 `--project 项目ID --project-revision N`；这两个参数必须成对提供。高级配方可继续使用 `media show/update` 核对后修改；不要绕过修订检查直接写 JSON 存储文件。

应用在目录改变、回到前台或切换工作页时检查外部保存。安全时自动重新读取，保留当前项目、页签和素材选择；有未保存输入、录音、渲染或字幕处理时先提示存在更新，待保存和处理完成后再读取，也可使用“读取 Agent 更新”。

## 图片与视频编辑流程

图片：`import_asset` → `create_image_project`（若已有配方会复用）→ `get_image_project` → 修改返回的完整 `image_project.recipe` → `update_image_project` → `render_image`。

视频：`import_asset` → `get_video_project` → 修改完整 `video_project.recipe` → `update_video_project` → 按需 `import_video_subtitles` → `render_video` → `render_video_cover`。历史未关联项目先调用创建／关联工具。

更新配方时提交整个 recipe 对象，保留本次没有修改的字段；缺少必需字段、未知字段、越界数值、包外素材或不匹配修订都会被拒绝。不要从零手写一个只含亮度或截取时间的简化配方，也不要根据应用版本猜字段。图片和视频子文档分别维护修订，`expected_revision` 仍指创作项目；返回值的 `image_project.revision` / `video_project.revision` 用于下一次修改和渲染。

| 需求 | 完整配方中的主要字段与单位 |
| --- | --- |
| 图片光感与颜色 | `adjustments` 中曝光、亮度、高光、阴影、白平衡、饱和度等；`autoEnhance` 可选自动增强 |
| 图片构图 | `crop` 使用 0–1 归一化矩形；`quarterTurns` 为 90° 转数，`flipHorizontal/flipVertical` 为翻转 |
| 图片局部调整 | `localEdits` 的椭圆／多边形蒙版、羽化、局部调整、模糊、仿制取样；复用系统渲染器及原件坐标 |
| 图片文字 | `textLayers` 的内容、字体、颜色、对齐和归一化位置；`fontSize` 是画布宽度的比例，区别于视频文字像素字号 |
| 视频片段 | `clips` 数组顺序决定播放顺序；`trimStart/trimEnd` 为源视频秒数，`speed` 为速度倍率；可增删、复制新元素 ID、分割和重排 |
| 视频画面 | 片段的 `rotation`、归一化 `crop`、`contentMode`；全局 `width/height/frameRate` 为输出像素和帧率 |
| 视频声音 | 片段的 `originalVolume/fadeIn/fadeOut`；`audioClips` 可添加旁白、环境音、音乐，指定时间、截取、音量和淡化；全局 duck 字段控制旁白期间压低配乐／原声 |
| 视频文字与字幕 | `texts` 的显示起止秒数、内容、字号、颜色、背景、对齐和归一化位置；SRT 追加工具不会清掉手工标题 |

`render_*` 使用私有新临时目录，成功后登记不可变成品，不接受任意输出路径。返回 `artifact`、可读取的 `path`、`attached`、`source_revision`、`source_snapshot`（配方摘要及来源文件摘要）和 `source_is_current`。渲染期间配方变更时，旧修订成品仍可保留，但明确标为不是当前修订；不要把它当作新修改已经导出。新 Agent 渲染接口跨进程只运行一个重型任务，忙时明确返回 `operation_in_progress`。

成品不会自动替换发布草稿里的视频、图片顺序或封面。确认渲染结果后，用 `update_draft` 选择返回的 artifact ID，再 `export_package`。精修图片可直接作为视频草稿封面；`export_video_subtitles` 的 SRT 可通过 `add_artifact(role:subtitle)` 保存为项目附件，随后随视频素材包一起导出。

当前 Agent 入口覆盖系统渲染器已有的图片处理、视频时间线和混音；麦克风录音及可选本机识别引擎的配置仍在 App 中操作。SRT 导出不保留字体、颜色和位置，也不能从已经烧录进画面的文字反推字幕。

## 修订、重试与失败

创作项目、图片配方、视频配方、文案草稿各有独立修订。关联素材、新建平台草稿改变创作项目修订；更新文案改变草稿修订。使用读取返回的准确值，冲突后重新读取并比较，不能把新修订号硬套在旧内容上。

创建、导入、登记结果可携带 `idempotency_key`；同键、同内容返回首次回执，同键不同请求拒绝。媒体文件操作将输入摘要纳入身份；项目包导入依据已核验的清单和文件摘要。未完成且无法确认的操作不盲目重放；先读项目并核对返回的 ID。幂等回执属于私有协作数据，与不含内容的使用统计分开保存。

`--json` 模式失败在 stderr 输出结构化 `code/message/result?`，并返回非零退出码。MCP 工具执行错误通过 `isError: true` 返回；2025-11-25 同时提供 `structuredContent` 和文本 JSON，2025-03-26 使用文本块中的 JSON；协议错误使用 JSON-RPC error。常见错误包括 `invalid_arguments, not_found, conflict, idempotency_conflict, operation_in_progress, partial_failure, cancelled`。

`partial_failure` 表示部分完整素材／草稿已登记，后续项目关联等步骤未全部完成；可恢复 `result` 列出已保存对象和 `attached` 状态。保留回执并读取核对，不能把失败当成完全没有写入。取消也不能撤回已经完成的保存。

大文件使用流式 I/O，MCP 客户端传 `_meta.progressToken` 时发送起止阶段；目前不提供精确剩余时间或后台持久任务队列。JSON 上限 4 MiB，媒体单文件上限 20 GiB，项目包总量上限 64 GiB；实际图片像素、媒体时长和引用数量另行校验。超过限制明确失败。

## 项目包

`export_project` 生成新目录，建议使用 `.agentshelf` 后缀；内部为 `manifest.json` 和 `files/`。接收方可选择文件夹或清单文件。清单包含版本、原始项目快照、子配方、平台草稿和相对文件映射、SHA256、大小。包中不携带私有库绝对路径、账号、凭据、缓存和可执行交接脚本。

导出复制文件后复核项目及全部子文档修订，再无覆盖地发布目标目录。导入拒绝路径穿越、符号链接、缺失文件、摘要不符、不支持版本及不完整引用，先在私有暂存区校验所有依赖，再建立新副本。原件按摘要复用；图片／视频项目、草稿与附件改用新 ID，引用按类型重映射。

存储由多个独立文件库组成，不宣称跨库事务。失败可能留下完整但未关联的素材；完整创作项目仅在最后一步出现在目录中。项目包中的文案／配方可编辑后重新导入；修改媒体字节时也需更新对应文件摘要和大小，或通过 `add_artifact` 直接回接本机结果。

## 使用统计与优化依据

打开 **Agent 协作 → 接口使用情况**，或运行：

```sh
agentshelf agent usage --json
agentshelf agent usage --output 使用统计.json
agentshelf agent usage --disable
agentshelf agent usage --enable
agentshelf agent usage --reset
```

统计保存在本机 `Application Support/AgentShelf/AgentUsage/usage.json`。按工具名与来源 `cli/mcp/gui` 聚合调用次数、成功／失败／取消次数、累计／最短／最长耗时（秒）、最近使用时间和错误码次数。`startedAt` 是本机统计首次建立的时间，`resetAt` 是最近清空时间；界面计算成功率与平均耗时，也列出从未调用的工具。查看统计、导出统计、开启／停用和清空本身不计入业务调用，避免统计自我放大。CLI 的 `--output` 使用尚不存在的文件名。

不保存工具参数、正文、素材、文件路径、项目名称、错误原文、凭据；不上传。停用后保留旧计数并停止新增，清空后重新观察。只统计经 AgentGateway 调用的这些接口，原有 `media/content/project` 命令及普通界面操作不伪装成 Agent 接口调用。

建议先保留一段实际使用数据，导出快照比较频率、失败率与耗时，再人工决定合并／弃用接口。零次调用仅代表观察期内没使用；不会自动删除接口或项目数据。

视频 `clips[].fadeIn` / `fadeOut` 使用剪切、变速后的时间线秒，同时控制该片段画面和原声；`audioClips[]` 的同名字段只控制对应独立音轨的音量。独立文字层仍按自己的开始和结束时间显示。图形界面会自动更新编辑预览；需要文件时再渲染新成品，已有 MP4 不被改写。

视频文字 `texts[].fontName` 为可选的本机字体名称；省略时保持旧版默认字体和既有配方摘要。读取完整配方后，可设置字体家族名或 PostScript 名，再更新并重新渲染。应用不附带字体文件；其他 Mac 缺少同名字体时由系统替代。图片和视频界面共用本机字体选择器。

视频文字可设置可选 `texts[].animation`，例如：

```json
{"enter":"pop","exit":"pop","enterDuration":0.3,"exitDuration":0.3}
```

`enter/exit` 为 `none` 或 `pop`，分别在文字开始后、结束前播放缩放弹入／弹出；选用动画的时长须大于 0 且不超过 10 秒。两段之和超过文字显示区间时按比例压缩，文字开始前和结束后仍不可见。省略 `animation` 保持原来定时显示；预览暂停、跳转和倒回也使用播放器的同一时间。

图片可进入 `clips`：显式设置 `sourceKind:"image"`，并用 `trimEnd` 指定虚拟源终点，例如 `trimStart:0, trimEnd:3, speed:1` 表示三秒。视频省略 `sourceKind` 或指定 `video`。`motion` 可选 `zoomIn/zoomOut/panLeft/panRight/pop`，同样适用于视频；省略即无动效。图片原件不产生声音，可另配 `audioClips`。独立字幕可叠在动态图片之上；写在图片像素里的文字随整张图片运动。

导入图片本身不自动创建视频。主动调用 `create_video_project` 时，按项目素材顺序建立图片和视频片段，图片默认三秒；已有时间线原样返回。通过 `update_video_project` 修改上述完整配方，再用 `render_video` 生成新的 MP4。`get_video_project`、项目包导出／导入和原件摘要继续使用原合同；新增字段不能通过旧版本 App 继续编辑。`export_video_cover` 输出的是选中时刻的一张 PNG，动画效果在 MP4 中呈现，不把静态图片文件冒充动态平台封面。
