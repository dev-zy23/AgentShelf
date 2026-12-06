# Dependencies and provenance / 依赖与来源

AgentShelf is GPL-3.0-only. Third-party packages, copied code and redistributable assets must have an explicit, compatible license. A public repository is not sufficient. Preserve notices when incorporating or distributing a dependency. Check model weights separately from inference code.

AgentShelf 按 GPL-3.0-only 分发。引入第三方包、代码、模型权重和可分发素材前，需确认明确的兼容许可证并保留必要声明；不能仅凭可公开下载判断许可。

| Component / 组件 | License and role / 许可与用途 | Distributed by this project / 分发情况 |
| --- | --- | --- |
| AgentShelf media code | GPL-3.0-only; original project implementation / 项目自行实现 | Included source and binary / 包含源码和二进制 |
| AgentShelf MCP / JSON-RPC stdio adapter | GPL-3.0-only; original implementation against the public protocol / 按公开协议自行实现 | Included; no third-party MCP SDK or server runtime / 不引入第三方 MCP SDK 或服务器运行时 |
| Swift / Apple system frameworks | Platform SDK/runtime: SwiftUI, AppKit, Core Image, Core Text, ImageIO, AVFoundation, WebKit / macOS 平台要求 | Linked system frameworks, not copied third-party packages / 链接系统框架，不重新打包框架 |
| SQLite | [Public domain dedication](https://sqlite.org/copyright.html) / 官方公有领域声明 | Uses the macOS system library / 使用系统库 |
| GitHub CLI | [MIT](https://github.com/cli/cli/blob/trunk/LICENSE); GitHub connection / GitHub 连接 | Not embedded; optional official download or existing installation / 不内嵌，可选安装官方版本 |
| whisper.cpp | [MIT](https://github.com/ggml-org/whisper.cpp/blob/master/LICENSE); optional local subtitle recognition / 可选本机字幕识别 | Not embedded or downloaded; explicit user configuration / 不打包、不下载，由用户明确配置 |
| Speech model weights | License is specific to the selected model / 按所选模型单独核查 | No weights distributed / 不分发权重 |
| GitHub mark | [Official logo policy](https://docs.github.com/en/site-policy/other-site-policies/github-logo-policy); trademark graphic, not software dependency / 官方商标图形，不是软件依赖 | Existing official asset; see bundled GitHubMarkNotice.txt / 保留原官方素材及声明 |

`Package.swift` has no external Swift package dependencies. Media editing does not embed FFmpeg, Brightroom, Cabbage, RNNoise, Demucs, cloud AI SDKs or their model files. Brightroom and Cabbage were architecture references only; no source was copied. Automatic subtitle support invokes a separately configured local executable with documented arguments. Recognition quality depends on that engine and model; testing with a process fixture does not establish model accuracy.

`Package.swift` 没有外部 Swift 包依赖。媒体功能未打包上述第三方工程、推理模型或云服务 SDK。参考实现仅用于调研职责划分，没有复制代码。自动字幕调用用户配置的本机引擎，模型识别质量需按实际配置验收。
