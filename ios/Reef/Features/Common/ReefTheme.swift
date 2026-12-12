import SwiftUI
import UIKit

/// Reef's look: Mornye's layout (rounded surfaces, pills, chips, a filled main control) in Apple Music's colours.
/// Every colour follows the system appearance and Increase Contrast; nothing forces light or dark. See DESIGN.md.
enum ReefTheme {
    /// Apple Music red: active controls, the main play button, progress.
    static let accent = dynamic(light: 0xFA2D48, dark: 0xFF375F, lightContrast: 0xC8102E, darkContrast: 0xFF6A85)
    /// The page behind everything: soft grey, never OLED black.
    static let canvas = dynamic(light: 0xF7F7FA, dark: 0x1C1C1E, lightContrast: 0xF2F2F7, darkContrast: 0x1C1C1E)
    /// Cards, rows and sheets' grouped content over the canvas.
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x2C2C2E, lightContrast: 0xFFFFFF, darkContrast: 0x3A3A3C)
    /// Pills (search fields) and quiet buttons.
    static let fill = dynamic(light: 0xEBEBF0, dark: 0x2C2C2E, lightContrast: 0xDCDCE2, darkContrast: 0x48484A)
    /// Muted rose: selected chips, the current-track card, the first shortcut.
    static let accentSoft = dynamic(light: 0xFDE6EA, dark: 0x3D2329, lightContrast: 0xF8C9D2, darkContrast: 0x5A2A34)
    /// Text and glyphs on `accentSoft`.
    static let onAccentSoft = dynamic(light: 0xB0122B, dark: 0xFF8EA3, lightContrast: 0x8A0A1F, darkContrast: 0xFFB3C1)
    /// Hairline borders (unselected chips, artwork edges).
    static let outline = dynamic(light: 0xD8D8DE, dark: 0x3F3F43, lightContrast: 0x8E8E93, darkContrast: 0x8E8E93)

    /// Corner radii, from small badges to sheets.
    enum Radius {
        static let thumb: CGFloat = 8
        static let cover: CGFloat = 12
        static let control: CGFloat = 16
        static let card: CGFloat = 20
        static let sheet: CGFloat = 28
    }

    /// Spacing steps.
    enum Gap {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// The smallest tap target.
    static let minTap: CGFloat = 44

    private static func dynamic(light: UInt32, dark: UInt32, lightContrast: UInt32, darkContrast: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let high = traits.accessibilityContrast == .high
            let hex = traits.userInterfaceStyle == .dark ? (high ? darkContrast : dark) : (high ? lightContrast : light)
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: 1)
        })
    }
}

extension View {
    /// The grey page behind a screen (lists and forms drop their own background for it).
    func reefCanvas() -> some View {
        scrollContentBackground(.hidden)
            .background(ReefTheme.canvas.ignoresSafeArea())
    }

    /// A rounded surface card.
    func reefSurface(_ color: Color = ReefTheme.surface, radius: CGFloat = ReefTheme.Radius.card) -> some View {
        background(color, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// A List row on a surface (lists over the canvas).
    func reefRow() -> some View {
        listRowBackground(ReefTheme.surface)
    }
}

/// A section heading over the canvas, left-aligned like the rest of the page.
struct SectionTitle<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                heading
                Spacer()
                accessory()
            }
            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                heading
                accessory()
            }
        }
    }

    private var heading: some View {
        Text(title)
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
    }
}

extension SectionTitle where Accessory == EmptyView {
    init(_ title: String) {
        self.init(title: title, accessory: { EmptyView() })
    }
}

/// A selectable chip (Library categories, search filters): rose when selected, outlined when not. The visible
/// chip is compact; its tap target is at least 44 pt tall.
struct ChipButton: View {
    let title: String
    var systemImage: String?
    var count: Int?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .imageScale(.small)
                }
                Text(title)
                if let count {
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? ReefTheme.onAccentSoft : .secondary)
                }
            }
            .font(.subheadline.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? ReefTheme.onAccentSoft : .primary)
            .padding(.horizontal, ReefTheme.Gap.md)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: ReefTheme.Radius.thumb, style: .continuous)
                    .fill(isSelected ? ReefTheme.accentSoft : Color.clear)
            }
            .overlay {
                RoundedRectangle(cornerRadius: ReefTheme.Radius.thumb, style: .continuous)
                    .strokeBorder(isSelected ? Color.clear : ReefTheme.outline)
            }
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A rounded search pill that opens somewhere else (Home's opens Search).
struct SearchPillButton: View {
    let prompt: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: ReefTheme.Gap.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Text(prompt)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, ReefTheme.Gap.lg)
            .padding(.vertical, ReefTheme.Gap.md)
            .frame(minHeight: ReefTheme.minTap + 4)
            .reefSurface(ReefTheme.fill, radius: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A rounded search pill with a text field in it (Library's own filter).
struct SearchPillField: View {
    let prompt: String
    @Binding var text: String
    var identifier: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .accessibilityIdentifier(identifier ?? "")
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    text = ""
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .buttonStyle(.reefIcon)
            }
        }
        .padding(.leading, ReefTheme.Gap.lg)
        .padding(.trailing, text.isEmpty ? ReefTheme.Gap.lg : ReefTheme.Gap.xs)
        .frame(minHeight: ReefTheme.minTap + 4)
        .reefSurface(ReefTheme.fill, radius: 26)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

/// The filled red main button (Play on pages and in the player).
struct ProminentButtonStyle: ButtonStyle {
    var color: Color = ReefTheme.accent
    var foreground: Color = .white
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let small = controlSize == .small || controlSize == .mini
        configuration.label
            .font(small ? .subheadline.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, small ? ReefTheme.Gap.md : ReefTheme.Gap.xl)
            .padding(.vertical, small ? 6 : ReefTheme.Gap.md)
            .frame(minHeight: ReefTheme.minTap)
            .background(color.opacity(isEnabled ? 1 : 0.4),
                        in: RoundedRectangle(cornerRadius: ReefTheme.Radius.control, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

extension ButtonStyle where Self == ProminentButtonStyle {
    /// Filled red.
    static var reefProminent: ProminentButtonStyle { ProminentButtonStyle() }
    /// Filled muted rose, for the second button next to a red one.
    static var reefSoft: ProminentButtonStyle {
        ProminentButtonStyle(color: ReefTheme.accentSoft, foreground: ReefTheme.onAccentSoft)
    }
}

/// An icon button whose whole frame is its tap target (at least 44 pt): the size is set inside the button, not
/// around it, so taps off the glyph still land.
struct IconButtonStyle: ButtonStyle {
    var width: CGFloat = ReefTheme.minTap
    var height: CGFloat = ReefTheme.minTap
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: max(width, ReefTheme.minTap), minHeight: max(height, ReefTheme.minTap))
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
    }
}

extension ButtonStyle where Self == IconButtonStyle {
    static var reefIcon: IconButtonStyle { IconButtonStyle() }

    static func reefIcon(width: CGFloat, height: CGFloat) -> IconButtonStyle {
        IconButtonStyle(width: width, height: height)
    }
}
