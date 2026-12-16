import SwiftUI
import UIKit

/// How subtitles look in the player. Edited in Settings → Subtitles, stored in
/// UserDefaults and read by `CustomPlayerViewController` when a player opens.
struct SubtitleStyle: Codable, Equatable {
    enum Design: String, Codable, CaseIterable, Identifiable {
        case standard, rounded, serif, monospaced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: return "Default"
            case .rounded: return "Rounded"
            case .serif: return "Serif"
            case .monospaced: return "Monospaced"
            }
        }
        var uiDesign: UIFontDescriptor.SystemDesign {
            switch self {
            case .standard: return .default
            case .rounded: return .rounded
            case .serif: return .serif
            case .monospaced: return .monospaced
            }
        }
        var swiftUIDesign: Font.Design {
            switch self {
            case .standard: return .default
            case .rounded: return .rounded
            case .serif: return .serif
            case .monospaced: return .monospaced
            }
        }
    }

    enum TextColor: String, Codable, CaseIterable, Identifiable {
        case white, yellow, green, cyan
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var uiColor: UIColor {
            switch self {
            case .white: return .white
            case .yellow: return UIColor(red: 1, green: 0.9, blue: 0.2, alpha: 1)
            case .green: return UIColor(red: 0.4, green: 1, blue: 0.4, alpha: 1)
            case .cyan: return UIColor(red: 0.4, green: 0.95, blue: 1, alpha: 1)
            }
        }
        var color: Color { Color(uiColor: uiColor) }
    }

    enum BackgroundColor: String, Codable, CaseIterable, Identifiable {
        case black, gray, white
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var uiColor: UIColor {
            switch self {
            case .black: return .black
            case .gray: return .darkGray
            case .white: return .white
            }
        }
        var color: Color { Color(uiColor: uiColor) }
    }

    var fontSize: Double = 18
    var design: Design = .standard
    var bold: Bool = true
    var textColor: TextColor = .white
    var outline: Bool = true
    var backgroundColor: BackgroundColor = .black
    var backgroundOpacity: Double = 0.6
    /// Distance from the bottom of the safe area, in points.
    var bottomOffset: Double = 90
    /// Turn subtitles on automatically when a stream has them.
    var enabledByDefault: Bool = true

    static let fontSizeRange: ClosedRange<Double> = 12...40
    static let bottomOffsetRange: ClosedRange<Double> = 20...240

    // MARK: Persistence

    private static let key = "player.subtitleStyle"

    static var current: SubtitleStyle {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let style = try? JSONDecoder().decode(SubtitleStyle.self, from: data) else { return SubtitleStyle() }
            return style
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    /// Missing keys fall back to defaults, so adding a setting later doesn't reset the rest.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SubtitleStyle()
        fontSize = (try? c.decode(Double.self, forKey: .fontSize)) ?? d.fontSize
        design = (try? c.decode(Design.self, forKey: .design)) ?? d.design
        bold = (try? c.decode(Bool.self, forKey: .bold)) ?? d.bold
        textColor = (try? c.decode(TextColor.self, forKey: .textColor)) ?? d.textColor
        outline = (try? c.decode(Bool.self, forKey: .outline)) ?? d.outline
        backgroundColor = (try? c.decode(BackgroundColor.self, forKey: .backgroundColor)) ?? d.backgroundColor
        backgroundOpacity = (try? c.decode(Double.self, forKey: .backgroundOpacity)) ?? d.backgroundOpacity
        bottomOffset = (try? c.decode(Double.self, forKey: .bottomOffset)) ?? d.bottomOffset
        enabledByDefault = (try? c.decode(Bool.self, forKey: .enabledByDefault)) ?? d.enabledByDefault
    }

    // MARK: Rendering

    var uiFont: UIFont {
        let base = UIFont.systemFont(ofSize: fontSize, weight: bold ? .semibold : .regular)
        guard let descriptor = base.fontDescriptor.withDesign(design.uiDesign) else { return base }
        return UIFont(descriptor: descriptor, size: fontSize)
    }

    var uiBackgroundColor: UIColor {
        backgroundColor.uiColor.withAlphaComponent(backgroundOpacity)
    }

    /// Subtitle text with the colour and optional dark outline applied.
    func attributed(_ text: String) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: uiFont,
            .foregroundColor: textColor.uiColor
        ]
        if outline {
            // Negative width = stroke *and* fill.
            attributes[.strokeColor] = UIColor.black
            attributes[.strokeWidth] = -3.0
        }
        return NSAttributedString(string: text, attributes: attributes)
    }
}
