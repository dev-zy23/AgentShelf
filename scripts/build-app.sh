#!/bin/bash
set -euo pipefail

# Build a local, ad-hoc signed .app and standalone CLI. No installation occurs.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ "$(uname -s)" != Darwin ]]; then
  echo "AgentShelf requires macOS 14 or later." >&2
  exit 1
fi
for command in swift codesign ditto plutil iconutil; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Missing build tool: $command. Install Xcode or its Command Line Tools." >&2
    exit 1
  fi
done
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --zip ) ]]; then
  echo "Usage: scripts/build-app.sh [--zip]" >&2
  exit 1
fi

PRODUCT_INFO="$ROOT/Sources/AgentShelfCore/ProductInfo.swift"
if [[ ! -f "$PRODUCT_INFO" ]]; then
  echo "Missing shared product configuration: $PRODUCT_INFO" >&2
  exit 1
fi
read_product_value() {
  sed -nE "s/^[[:space:]]*(public[[:space:]]+)?static[[:space:]]+let[[:space:]]+$1([[:space:]]*:[^=]+)?[[:space:]]*=[[:space:]]*\"([^\"]+)\".*$/\3/p" "$PRODUCT_INFO"
}
PRODUCT_NAME="$(read_product_value name)"
PRODUCT_VERSION="$(read_product_value version)"
PRODUCT_ID="$(read_product_value bundleIdentifier)"
if [[ ! "$PRODUCT_NAME" =~ ^[A-Za-z][A-Za-z0-9]+$ || ! "$PRODUCT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$PRODUCT_ID" =~ ^[A-Za-z0-9.-]+$ ]]; then
  echo "Invalid or missing name/version/bundleIdentifier in ProductInfo.swift." >&2
  exit 1
fi

swift build -c release
BIN="$(swift build -c release --show-bin-path)"
OUTPUT="$ROOT/outputs"
APP="$OUTPUT/$PRODUCT_NAME.app"
mkdir -p "$OUTPUT"
# Only replace the generated bundle for this product.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN/AgentShelfApp" "$APP/Contents/MacOS/$PRODUCT_NAME"
cp "$BIN/agentshelf" "$OUTPUT/agentshelf"
cp "$BIN/agentshelf" "$APP/Contents/Helpers/agentshelf"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
chmod +x "$APP/Contents/MacOS/$PRODUCT_NAME" "$APP/Contents/Helpers/agentshelf" "$OUTPUT/agentshelf"

# Keep resources in the standard location; AppResources resolves this location
# explicitly, including on older SwiftPM accessor implementations.
# SwiftPM's native and Xcode build backends put DerivedSources in different
# locations. Packaging depends on the built bundles, not that intermediate path.
shopt -s nullglob
RESOURCE_BUNDLES=("$BIN"/*.bundle)
if [[ ${#RESOURCE_BUNDLES[@]} -eq 0 ]]; then
  echo "Missing SwiftPM resource bundle. The packaged app would have no localized strings." >&2
  exit 1
fi
for bundle in "${RESOURCE_BUNDLES[@]}"; do
  bundle_name="$(basename "$bundle")"
  ditto "$bundle" "$APP/Contents/Resources/$bundle_name"
done
WEBSITE_BUNDLE_NAME="AgentShelf_AgentShelfWebsite.bundle"
WEBSITE_BUNDLE="$BIN/$WEBSITE_BUNDLE_NAME"
if [[ ! -d "$WEBSITE_BUNDLE" ]]; then
  echo "Missing website resource bundle: $WEBSITE_BUNDLE" >&2
  exit 1
fi
for resource in WebsiteEditorBridge UniversalWebsiteRuntime UniversalWebsiteEditorBridge; do
  if [[ ! -f "$WEBSITE_BUNDLE/$resource.js" && ! -f "$WEBSITE_BUNDLE/Contents/Resources/$resource.js" ]]; then
    echo "Missing website runtime resource: $resource.js" >&2
    exit 1
  fi
done
if [[ ! -f "$WEBSITE_BUNDLE/AgentshelfRuntimeLicense.txt" && ! -f "$WEBSITE_BUNDLE/Contents/Resources/AgentshelfRuntimeLicense.txt" ]]; then
  echo "Missing website runtime license: AgentshelfRuntimeLicense.txt" >&2
  exit 1
fi
# The standalone CLI must travel with its website runtime bundle. A developer's
# SwiftPM build directory is never a resource location for distributed helpers.
rm -rf "$OUTPUT/$WEBSITE_BUNDLE_NAME"
ditto "$WEBSITE_BUNDLE" "$OUTPUT/$WEBSITE_BUNDLE_NAME"
echo "Packaged ${#RESOURCE_BUNDLES[@]} SwiftPM resource bundle(s)."

ICONSET="$ROOT/work/AppIcon.iconset"
swift "$ROOT/scripts/make-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$ICONSET/icon_512x512@2x.png" "$OUTPUT/AppIcon.png"
cp "$APP/Contents/Resources/AppIcon.icns" "$OUTPUT/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleDisplayName</key><string>$PRODUCT_NAME</string>
  <key>CFBundleExecutable</key><string>$PRODUCT_NAME</string>
  <key>CFBundleIdentifier</key><string>$PRODUCT_ID</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$PRODUCT_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>NSMicrophoneUsageDescription</key><string>录制视频项目的旁白，声音仅保存在本机素材库。</string>
  <key>CFBundleShortVersionString</key><string>$PRODUCT_VERSION</string>
  <key>CFBundleVersion</key><string>$PRODUCT_VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><false/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSServices</key><array><dict>
    <key>NSMenuItem</key><dict><key>default</key><string>${PRODUCT_NAME}：保存选中文字</string></dict>
    <key>NSMessage</key><string>saveSelection</string>
    <key>NSPortName</key><string>$PRODUCT_NAME</string>
    <key>NSRequiredContext</key><dict/>
    <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
  </dict></array>
</dict></plist>
EOF
plutil -lint "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
codesign --force --sign - "$OUTPUT/agentshelf"

cat > "$OUTPUT/使用说明.md" <<EOF
# $PRODUCT_NAME $PRODUCT_VERSION

需要 macOS 14 或更新版本。本包按当前 Mac 的 $(uname -m) 架构构建，已作本机 ad-hoc 签名；未作 Developer ID 签名或公证。

## 启动

双击 $PRODUCT_NAME.app，或在此目录运行：

\`\`\`sh
open $PRODUCT_NAME.app
./agentshelf --help
\`\`\`

打开“网站编辑”，选择 GitHub 仓库与分支，或选择电脑上的网站文件夹，再点“开始加载”。右侧将呈现原网页，在虚线框内直接点文字修改，布局和配图保持原样。点“保存草稿”只保存到本机，可以随后告诉 Agent“改好了，帮我提交”。

启动或切页只显示本机保存的来源候选，不自动读取网站。点击“开始加载”后才核对 GitHub 账号、可访问仓库和分支，或读取选定本地文件夹。加载时显示阶段、已等待时间及环节上限，资源进度按实际完成数量显示。网络耗时不可预知，不承诺准确剩余时间。目录读取预算 20 秒，网站来源读取共用 60 秒总预算，网页呈现上限 12 秒。

网页结构、样式、字体和编辑桥就绪后再开放编辑。刷新期间保留原页面并暂停输入；失败或超时会保留原因并弹窗提供重试，取消加载会结束等待，不作为错误弹窗。

网页加载后，点右侧工具栏的“全屏预览”图标，或按 ⇧⌘F，进入 macOS 原生全屏中的网页预览。进入时自动切到预览模式，隐藏两侧栏、应用工具栏及编辑区页眉/页脚。右上角浮动操作区可切换“编辑文字”，也可在全屏内保存草稿。

按 Esc 或点“退出全屏”恢复进入前的分栏布局。如果应用进入前已经在 macOS 原生全屏，则保留原有全屏 Space，只恢复应用界面。用系统绿色按钮或 ⌃⌘F 退出原生全屏时，也会结束网页全屏显示。GitHub 和本地网站文件夹使用同一套全屏操作。

在 GitHub 页面点击“绑定 GitHub 账号”。未安装 GitHub CLI 时会先询问，确认后从 [GitHub CLI 官方发布源](https://github.com/cli/cli/releases) 下载并校验安装；安装完成后提示绑定。工具保存在应用自己的 Tools 目录，不需要管理员权限，不修改全局 PATH。

可复用命令行已登录的 gh 账号；首次登录显示设备码并打开官方授权页。编辑后可用“下一步 → 保存并复制给 Agent”交接，或自己核对文字改动后提交。GitHub 创建文案提交，本地文件夹只保存正式内容，后续 Git 与部署按项目设置继续处理。提交成功和网站发布分开显示，“刷新网站”保留未提交草稿。

当前支持现成 HTML/CSS/JavaScript 静态网站的通用文案与设计编辑，并保留 schema 1 content.json 模板适配；GitHub 与本地目录共用编辑器。需要构建或服务器的网站先由项目生成静态产物。内置 Agent CLI 位于 app 的 Contents/Helpers/agentshelf；也可使用本目录 agentshelf，运行 \`website --help\` 查看草稿、提交和发布检查命令。

创作项目统一导入多张图片、多个视频和声音，内部提供图片处理、视频处理、社交媒体预览三页。图片调整曝光、白平衡、局部与文字；视频支持片段、字幕、多轨混音和 MP4/封面导出；社交文案可编辑并模拟手机预览，不自动发布。原件单独保留，配方与成品使用共享本机库，project/media/content CLI 支持 Agent 交接。可选自动字幕需自行配置本机 whisper-cli 和多语言模型，模型许可单独核查，应用不下载或打包引擎与模型。

创作项目顶部“Agent 协作”提供文案导入、项目包交接、读取 Agent 更新、MCP 连接配置和接口使用情况。本机 MCP 启动命令为 helper 加参数 \`mcp\`；CLI 使用 \`agent list-tools --json\` 查询 Schema，\`agent call TOOL --file request.json --json\` 调用，\`agent usage --json\` 查看本机聚合统计。统计不记录参数、路径或文案，不上传，可停用、清空和导出。完整合同见源码 docs/agent-interfaces.md。

本软件按 GNU GPL v3.0（GPL-3.0-only）分发，许可证全文见 app 内 Contents/Resources/LICENSE.txt。源代码及中英文说明见 https://github.com/dev-zy23/AgentShelf。

要使用支持应用中的“服务 → ${PRODUCT_NAME}：保存选中文字”，可手动将 app 拷贝至 /Applications 或 ~/Applications，再启动应用。服务是否显示取决于来源应用对 macOS 文本服务的支持及系统的服务设置。

问答记录使用目录与阅读视图，支持剪贴板收藏、文件导入、搜索、编辑、追加和 Markdown 导出；不自动采集剪贴板。在应用内按 ⌘V 新建收藏，在输入框内使用标准 ⌘C/⌘V；右键的粘贴子菜单可选择新收藏或追加。粘贴后自动滚到末尾，点击阅读空白可取消选中文字，来源链接可留空。网站草稿按来源隔离保存到 Application Support/AgentShelf/WebsiteDrafts；冲突或提交失败会保留草稿。完整命令以 \`./agentshelf --help\` 为准。
EOF

if [[ "${1:-}" == --zip ]]; then
  ARCHIVE="$OUTPUT/$PRODUCT_NAME-$PRODUCT_VERSION-macOS-$(uname -m).zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
  echo "Archive: $ARCHIVE"
fi
echo "App: $APP"
echo "CLI: $OUTPUT/agentshelf"
echo "Start: open \"$APP\""
