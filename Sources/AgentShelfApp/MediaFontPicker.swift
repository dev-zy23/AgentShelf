// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Font files remain installed on this Mac; only the selected family name is saved.
@MainActor
enum MediaFontCatalog {
    private static let commonFamilies = [
        "PingFang SC", "PingFang TC", "PingFang HK", "Songti SC", "Songti TC",
        "Kaiti SC", "Kaiti TC", "Heiti SC", "Heiti TC", "Hiragino Sans GB",
        "Helvetica", "Arial", "Georgia", "Times New Roman", "Menlo"
    ]
    private static let friendlyNames: [String: String] = [
        "PingFang SC": "苹方（简体） · PingFang SC",
        "PingFang TC": "苹方（繁体） · PingFang TC",
        "PingFang HK": "苹方（香港） · PingFang HK",
        "Songti SC": "宋体（简体） · Songti SC", "Songti TC": "宋体（繁体） · Songti TC",
        "Kaiti SC": "楷体（简体） · Kaiti SC", "Kaiti TC": "楷体（繁体） · Kaiti TC",
        "Heiti SC": "黑体（简体） · Heiti SC", "Heiti TC": "黑体（繁体） · Heiti TC",
        "STSong": "华文宋体 · STSong", "STKaiti": "华文楷体 · STKaiti",
        "Hiragino Sans GB": "冬青黑体 · Hiragino Sans GB",
        "Menlo": "Menlo（等宽）", "Times New Roman": "Times New Roman（衬线）"
    ]
    // NSFontManager enumeration is performed once, instead of for every text layer/layout pass.
    static let families: [String] = {
        let ranks = Dictionary(uniqueKeysWithValues: commonFamilies.enumerated().map { ($0.element, $0.offset) })
        let names = Set(NSFontManager.shared.availableFontFamilies.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasPrefix("#") &&
            !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        })
        return names.sorted {
            let first = ranks[$0] ?? Int.max, second = ranks[$1] ?? Int.max
            return first == second ? $0.localizedStandardCompare($1) == .orderedAscending : first < second
        }
    }()
    private static let installed = Set(families)

    static func options(including storedName: String) -> [String] {
        // Keep exact stored names, including a PostScript name or a family from
        // another Mac. Merely opening the picker must never rewrite a recipe.
        guard !storedName.isEmpty, !installed.contains(storedName) else { return families }
        return [storedName] + families
    }
    static func displayName(_ name: String) -> String { friendlyNames[name] ?? name }
    static func isAvailable(_ name: String) -> Bool {
        installed.contains(name) || NSFont(name: name, size: 12) != nil
    }
    static func optionLabel(_ name: String) -> String {
        let label = displayName(name)
        guard !installed.contains(name) else { return label }
        return isAvailable(name) ? "已保存字体 · \(label)" : "已保存（本机未安装） · \(label)"
    }
}

/// A bounded label keeps long family names from enlarging the video/image panes.
/// Native menu picker items retain standard selection and keyboard interaction.
@MainActor
struct MediaFontPicker: View {
    let title: String
    @Binding private var selection: String
    let allowsDefault: Bool
    let defaultFontName: String
    init(_ title: String = "字体", selection: Binding<String>, allowsDefault: Bool = false, defaultFontName: String = "Helvetica") {
        self.title = title; _selection = selection; self.allowsDefault = allowsDefault; self.defaultFontName = defaultFontName
    }
    private var selectionLabel: String {
        selection.isEmpty ? "默认 · \(MediaFontCatalog.displayName(defaultFontName))" : MediaFontCatalog.optionLabel(selection)
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).fixedSize()
            Menu {
                Picker(title, selection: $selection) {
                    if allowsDefault || selection.isEmpty {
                        Text("默认 · \(MediaFontCatalog.displayName(defaultFontName))").tag("")
                    }
                    ForEach(MediaFontCatalog.options(including: selection), id: \.self) { name in
                        Text(MediaFontCatalog.optionLabel(name)).tag(name)
                    }
                }.pickerStyle(.inline)
            } label: {
                Text(selectionLabel).lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .accessibilityLabel(title)
            .accessibilityValue(selectionLabel)
            .help(selection.isEmpty || MediaFontCatalog.isAvailable(selection)
                ? "选择本机已安装的字体；配方保存字体名称，不会打包字体文件。"
                : "已保存的字体在这台 Mac 上不可用，名称仍保留；渲染可能使用系统替代字体。")
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.black)
    }
}
