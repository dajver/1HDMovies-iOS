import SwiftUI

/// Settings → Subtitles: size, font, colours, background and position, with a live
/// preview. Saved immediately; applies to the next player that opens.
struct SubtitleSettingsView: View {
    @State private var style = SubtitleStyle.current

    var body: some View {
        List {
            Section {
                preview
                    .listRowInsets(EdgeInsets())
            }

            Section("Behaviour") {
                Toggle("Show subtitles automatically", isOn: $style.enabledByDefault)
            }
            .listRowBackground(Color.gray.opacity(0.15))

            Section("Text") {
                sliderRow(title: "Size", value: $style.fontSize, range: SubtitleStyle.fontSizeRange, step: 1,
                          label: "\(Int(style.fontSize)) pt")
                Picker("Font", selection: $style.design) {
                    ForEach(SubtitleStyle.Design.allCases) { design in
                        Text(design.title).tag(design)
                    }
                }
                Toggle("Bold", isOn: $style.bold)
                Picker("Color", selection: $style.textColor) {
                    ForEach(SubtitleStyle.TextColor.allCases) { color in
                        Text(color.title).tag(color)
                    }
                }
                Toggle("Outline", isOn: $style.outline)
            }
            .listRowBackground(Color.gray.opacity(0.15))

            Section("Background") {
                Picker("Color", selection: $style.backgroundColor) {
                    ForEach(SubtitleStyle.BackgroundColor.allCases) { color in
                        Text(color.title).tag(color)
                    }
                }
                sliderRow(title: "Opacity", value: $style.backgroundOpacity, range: 0...1, step: 0.05,
                          label: style.backgroundOpacity == 0 ? "None" : "\(Int(style.backgroundOpacity * 100))%")
            }
            .listRowBackground(Color.gray.opacity(0.15))

            Section {
                sliderRow(title: "Distance from bottom", value: $style.bottomOffset,
                          range: SubtitleStyle.bottomOffsetRange, step: 5, label: "\(Int(style.bottomOffset)) pt")
            } header: {
                Text("Position")
            }
            .listRowBackground(Color.gray.opacity(0.15))

            Section {
                Button("Reset to Defaults", role: .destructive) {
                    style = SubtitleStyle()
                }
                .disabled(style == SubtitleStyle())
            }
            .listRowBackground(Color.gray.opacity(0.15))
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .navigationTitle("Subtitles")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: style) { _, newValue in
            SubtitleStyle.current = newValue
        }
    }

    /// A dark "video frame" with a sample cue, drawn exactly as the player draws it.
    private var preview: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(white: 0.25), Color(white: 0.08)],
                           startPoint: .top, endPoint: .bottom)
            Image(systemName: "film")
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.12))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            SubtitlePreviewLabel(style: style, text: "  The quick brown fox\njumps over the lazy dog  ")
                .fixedSize()
                // The real offset is measured on a full-screen player; scale it down
                // to the preview's height so the slider still shows the effect.
                .padding(.bottom, max(8, style.bottomOffset * 0.35))
        }
        .frame(height: 200)
        .clipped()
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(label)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
        }
    }
}

/// The player's subtitle `UILabel`, configured identically, so the preview can't drift
/// from what's shown on screen.
private struct SubtitlePreviewLabel: UIViewRepresentable {
    let style: SubtitleStyle
    let text: String

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.layer.cornerRadius = 4
        label.clipsToBounds = true
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        label.attributedText = style.attributed(text)
        label.backgroundColor = style.uiBackgroundColor
    }
}
