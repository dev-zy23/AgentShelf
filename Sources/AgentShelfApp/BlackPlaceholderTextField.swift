import SwiftUI

/// macOS may ignore a TextField prompt's foreground color. Keep the native
/// field and draw only its empty-state placeholder in a separate overlay.
struct BlackPlaceholderTextField: View {
    private let title: String
    @Binding private var text: String

    init(_ title: String, text: Binding<String>) {
        self.title = title
        _text = text
    }

    var body: some View {
        TextField(title, text: $text, prompt: Text(verbatim: ""))
            .accessibilityLabel(Text(verbatim: title))
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(verbatim: title)
                        .foregroundColor(.black)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
