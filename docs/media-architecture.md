# 本机媒体与内容工作台

2026-12-06。沿用 Swift / SwiftUI、AppKit 和 macOS 14。图片采用 ImageIO、Core Image / Core Text，视频采用 AVFoundation；基础编辑离线执行。图片按参数、选区和文字层保存；视频以片段、字幕和音轨保存；发布草稿只引用固定成品版本。已有网站和问答格式、Bundle ID、安装位置不变。

## 证据与取舍

[Brightroom](https://github.com/FluidGroup/Brightroom) 的编辑文档/渲染分离适用于非破坏图片编辑；其当前完整编辑 UI 主要面向 iOS，且新工具链要求不同，因此借鉴职责，不直接移植。[Cabbage](https://github.com/VideoFlint/Cabbage) 的资源/时间线/CompositionGenerator 支持共享播放和导出语义；本项目采用系统 AVFoundation 构造受限时间线，不引入旧 iOS 工程。

自然光感采用曝光、亮度、高光、阴影、白平衡和自然饱和度的组合，依据 [Adobe 光线控制](https://www.adobe.com/uk/learn/lightroom-cc/web/adjust-photo-brightness) 与 [VSCO 白平衡说明](https://support.vsco.co/en/articles/12698580-using-the-white-balance-tool)。这些是编辑控制的依据，不是特定社交作者的配方或已验证使用软件。预设是可调起点，不声称重建拍摄时不存在的光线。

## 依赖与职责

箭头统一表示源码依赖/调用；App 与 CLI 注入同一私有库目录。

```mermaid
flowchart TD
  App[原生图片/视频/内容界面] --> Library[MediaLibrary / PublicationStore]
  CLI[Agent CLI] --> Library
  App --> Render[ImageRenderer / VideoRenderer]
  CLI --> Render
  Render --> Models[受限编辑参数与时间线]
  Library --> Models
  Library --> Disk[私有文件、项目与成品索引]
```

界面选择本机文件，MediaLibrary 流式复制及摘要去重后登记原件。只保存参数，不覆盖原文件。导出固定项目快照，成功后登记独立成品；晚到结果不替换新草稿。Agent 更新带 expectedRevision，冲突保留当前输入，可另存副本。平台预览是本机模拟；导出与实际平台发布分开，不自动登录或发布。

```text
Sources/AgentShelfMedia/       文件库、修订校验、图片/视频渲染、发布草稿
Sources/AgentShelfApp/         原生画布、时间线、手机预览与状态
Sources/AgentShelfCLI/         同一素材/项目/成品协议
Tests/AgentShelfMediaTests/    像素、音视频、持久化与冲突验证
```

## 资源

| 数据 | 唯一副本与位置 | 内存、清理与失败 |
| --- | --- | --- |
| 原件 | Application Support/AgentShelf/MediaLibrary/originals，摘要去重的私有文件 | URL 按需读取；不随缓存清理，不写回来源 |
| 参数项目/发布草稿 | CreativeProjects、MediaLibrary/projects 与 PublicationDrafts；原子 JSON、跨进程锁、修订 CAS | 保存只写参数；损坏或冲突保留已有文件 |
| 已确认成品 | MediaLibrary/renders 与 artifacts 索引；固定项目修订 | 文件先落盘再登记；失败输出不成为可选成品 |
| 预览与转写中间音频 | 图片缩略、视频编辑合成及字幕位图在内存；准确成片／封面准备和转写使用私有临时文件 | 视频编辑预览不重复编码 MP4；切换时取消准备任务并释放媒体及字幕图层。准确成片缓存替换时删除旧临时文件，退出残留由系统临时目录清理。转写完成/取消后清理私有目录，未实现持久任务队列或代理磁盘缓存 |
| 导入与导出临时文件 | 私有临时目录，随机名 | 流式 I/O，取消清理；不把整段视频放入 Data 或内存帧数组 |

JSON 索引适合本机规模、独立原子文档和 CAS 更新；不扩展问答 SQLite。应用支持数据目录环境变量，App/CLI 和隔离验收一致。资源路径由库生成并检查普通文件身份；日志不写正文、作品或凭据。原件与已引用成品不自动淘汰，当前界面每个渲染器只运行一个重型任务；不承诺未经测量的内存数字。

## 启用和验证

0.2.0 统一为左侧一个“创作项目”入口，内部图片处理、视频处理、社交媒体预览三页。CreativeProjectStore 保存有序素材及独立图片项目、视频时间线、文案草稿的引用；跨模块 UUID 保留原始大小写。多个图片逐张编辑，多个视频按导入顺序进入时间线。未来自动识别、降噪、声源分离另有模型和进程适配；评估权重许可与本机负载后接入，不把声音提取当声源分离。

验证原件摘要不变、EXIF 方向、缩放前后选区、中文文字、透明图、保存重开、Agent CAS 冲突、旧导出回执、不支持格式、取消和磁盘失败。视频另测多段变速/旋转、无音轨、字幕随剪辑、音量淡化、成品时长与音画同步。代表性负载包括大照片反复预览/全尺寸导出、多个短视频/长视频取消、清缓存后重新打开；测实际峰值与任务结束后的内存，不将未经测量的数字当性能基线。

第三方开源依赖、系统框架及模型权重分发规则见 [dependencies.md](dependencies.md)。本次代码自行实现，没有新增外部 Swift 包。

0.2.1 界面约束：各工作页共享固定头部与填满剩余区域的布局，未导入素材时也不能改变操作栏位置。手机画布按 iPhone 15 显示比例 393×852 一次等比缩放，依据 [Apple 规格](https://support.apple.com/en-us/111831) 的 1179×2556 像素比例；这不是设备物理机身尺寸。

编辑预览与导出共用片段几何、透明度和音量包络；字幕共用 CoreText 布局而非用另一套 UI 文字重排。[Apple 将 CoreAnimationTool 限于离线处理](https://developer.apple.com/documentation/avfoundation/avvideocomposition/animationtool)，故实时合成不包含该工具；字幕通过 [AVSynchronizedLayer](https://developer.apple.com/documentation/avfoundation/avsynchronizedlayer) 与播放器媒体时间同步。预览不保存配方或登记成品，持久化继续经过原有修订核对。

0.2.12 将文字动画保存在可选 `VideoTextAnimation`，由共享字幕图层使用 `transform.scale` 关键帧呈现。图片视频片段显式声明 `sourceKind:image` 及虚拟结束时间；短恒定图像源经 AVComposition 拉伸，不按整段时长反复编码，片段动效复用输出画布上的几何变换。私有源文件随合成存活，失败、取消及最终释放后清理；不修改图片原件、既有 MP4 或项目包媒体。图片和视频可混排，独立标题仍可定时弹入弹出；PNG 封面保留静态单帧的语义。
