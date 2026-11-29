# AgentShelf 图标

公开首版选用 [app-icon-v1.png](app-icon-v1.png)。主图为 1254 × 1254 像素 PNG，使用内置 ImageGen 生成：蓝青渐变的立体圆角背景、白色网页窗口、红黄绿窗口按钮和蓝色钢笔，表达 Mac 网页文字编辑工具。

构建直接读取已保存的主图，不需要调用图片生成服务。`scripts/make-icon.swift` 保留完整画布、原有透明边缘和构图，使用源 RGB 色彩空间及高质量采样生成 16、32、128、256、512 点各自的 1× / 2× 共 10 张标准 iconset 图片，最大输出为 1024 × 1024 像素，再由系统 `iconutil` 打包为 ICNS。

```sh
swift scripts/make-icon.swift work/AppIcon.iconset
iconutil -c icns work/AppIcon.iconset -o work/AppIcon.icns
```

`scripts/build-app.sh` 使用相同默认主图，将 ICNS 放入应用资源目录，并导出 `outputs/AppIcon.png` 和 `outputs/AppIcon.icns`。
