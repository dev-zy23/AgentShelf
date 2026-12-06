import SwiftUI

/// Every studio page reserves its header before offering the remaining space
/// to content, including intrinsic-size empty states. Neither branch can move
/// the workspace controls when assets arrive or disappear.
struct StudioWorkspaceFrame<Header: View, Content: View>: View {
    let id: String
    private let header: Header
    private let content: Content
    init(id: String, @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.id = id; self.header = header(); self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) { header }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .studioLayoutRegion(id + ".header")
            content.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .studioLayoutRegion(id + ".page")
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .studioLayoutRegion(id + ".workspace")
    }
}

/// Test intrinsic width only when choosing a row. The chosen surface always
/// fills the workspace and keeps the same leading edge, including after wrap.
struct StudioAdaptiveToolbar<Leading: View, Trailing: View>: View {
    private let leading: Leading
    private let trailing: Trailing
    init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.leading = leading(); self.trailing = trailing()
    }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { leading; trailing }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { leading; Spacer(minLength: 0) }
                HStack(spacing: 8) { trailing; Spacer(minLength: 0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Semantic layout anchors are resolved by the containing view when needed.
/// Without an observer they add no native views or persistent state.
struct StudioLayoutRegionKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
extension View {
    func studioLayoutRegion(_ id: String) -> some View {
        transformAnchorPreference(key: StudioLayoutRegionKey.self, value: .bounds) { regions, anchor in regions[id] = anchor }
    }
}
