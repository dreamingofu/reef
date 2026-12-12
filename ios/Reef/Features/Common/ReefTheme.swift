import SwiftUI
import UIKit

/// Reef's look: a dark-only charcoal page, matte surfaces, white text and one red for action, selection and
/// progress. Colour belongs to the artwork. Every colour has a stronger Increase Contrast variant.
enum ReefTheme {
    /// Red glyphs, text and progress on the canvas or a surface.
    static let accent = dynamic(0xFF394F, contrast: 0xFF7384)
    /// Red behind white words: deeper than `accent`, so small text on it stays readable (4.7:1).
    static let accentFill = dynamic(0xE0253C, contrast: 0xC4142B)
    /// The page behind everything.
    static let canvas = dynamic(0x0B0B0D, contrast: 0x000000)
    /// Matte cards, search fields, chips and the mini player.
    static let surface = dynamic(0x1B1B1E, contrast: 0x242428)
    /// Quiet buttons and empty covers: a step above `surface`.
    static let fill = dynamic(0x2A2A2E, contrast: 0x3A3A3F)
    /// Hairlines: row separators, logo edges, the unplayed part of the mini player's progress.
    static let outline = dynamic(0x36363B, contrast: 0x8E8E93)

    /// Destinations the listener isn't on, and other quiet words that must not fade further: 9:1 on `canvas`.
    static let muted = dynamic(0xB3B3B8, contrast: 0xDCDCE0)
    /// Sheets over a page (the queue, a new playlist).
    static let sheet = dynamic(0x1F1F22, contrast: 0x161618)

    /// The edge of a chip that isn't selected.
    static let chipEdge = dynamic(0x4A4A50, contrast: 0x9A9AA0)

    /// Words in an empty text field, and quiet words in a list's headings: 8:1 on `surface`.
    static let prompt = dynamic(0xB8B8BE, contrast: 0xD8D8DE)

    /// Corner radii, from small badges to sheets.
    enum Radius {
        static let thumb: CGFloat = 4
        static let cover: CGFloat = 4
        static let control: CGFloat = 6
        static let card: CGFloat = 8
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

    private static func dynamic(_ standard: UInt32, contrast: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.accessibilityContrast == .high ? contrast : standard
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: 1)
        })
    }
}

extension View {
    /// The charcoal page behind a screen (lists and forms drop their own background for it).
    func reefCanvas() -> some View {
        scrollContentBackground(.hidden)
            .background(ReefTheme.canvas.ignoresSafeArea())
    }

    /// A rounded surface card.
    func reefSurface(_ color: Color = ReefTheme.surface, radius: CGFloat = ReefTheme.Radius.card) -> some View {
        background(color, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// A song or page list: full-width rows straight on the page under white headings. With a `tint` the top of the page
    /// takes that colour and fades to charcoal by `fade` points down, behind the page's header.
    func reefList(tint: ArtworkTint? = nil, fade: CGFloat = 0) -> some View {
        listStyle(.grouped)
            .listSectionSpacing(ReefTheme.Gap.sm)
            .environment(\.defaultMinListHeaderHeight, 0)
            .environment(\.defaultMinListRowHeight, 0)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background {
                GeometryReader { proxy in
                    ZStack(alignment: .top) {
                        ReefTheme.canvas
                        if let tint {
                            LinearGradient(colors: [tint.color, tint.shade.opacity(0.75), tint.shade.opacity(0)],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: fade + proxy.safeAreaInsets.top)
                                .transition(.opacity)
                        }
                    }
                    .ignoresSafeArea()
                }
            }
    }

    /// A `reefList` row. Opaque, so a row being dragged or swiped covers what is under it.
    func reefRow() -> some View {
        listRowBackground(ReefTheme.canvas)
            .listRowInsets(.vertical, ReefTheme.Gap.sm)
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
    }

    /// A page's header as its list's first row: see-through, over the page's colour.
    func reefHeaderRow() -> some View {
        listRowBackground(Color.clear)
            .listRowInsets(.vertical, 0)
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
    }
}

/// A section heading over the canvas, left-aligned like the rest of the page.
struct SectionTitle<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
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
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
    }
}

extension SectionTitle where Accessory == EmptyView {
    init(_ title: String) {
        self.init(title: title, accessory: { EmptyView() })
    }
}

/// A `reefList` section's heading.
struct ListHeading: View {
    let title: String
    /// Said quietly at the row's end: how much the section holds.
    var detail: String?

    init(_ title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Spacer(minLength: ReefTheme.Gap.sm)
                // A fixed grey: a list header dims the system's secondary once more (to about 2.4:1).
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(ReefTheme.prompt)
            }
        }
        .textCase(nil)
        .listRowInsets(.vertical, ReefTheme.Gap.xs)
    }
}

extension Section where Parent == ListHeading, Content: View, Footer == EmptyView {
    @MainActor init(heading: String, @ViewBuilder content: () -> Content) {
        self.init(content: content, header: { ListHeading(heading) })
    }
}

/// A selectable chip (Home's and Library's filters, kinds of results): filled red when selected, outlined when not. The
/// visible chip is 32 pt tall; its tap target is at least 44.
struct ChipButton: View {
    let title: String
    var systemImage: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .imageScale(.small)
                        .foregroundStyle(isSelected ? .primary : .secondary)
                }
                Text(title)
            }
            .font(.footnote.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 14)
            .frame(minHeight: 32)
            .background(isSelected ? ReefTheme.accentFill : ReefTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? .clear : ReefTheme.chipEdge, lineWidth: 1))
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension Text {
    /// A text field's prompt: the system's own is too faint on Reef's dark surfaces (about 2.4:1).
    static func reefPrompt(_ prompt: String) -> Text {
        Text(prompt).foregroundStyle(ReefTheme.prompt)
    }
}

/// A matte search field (Library's own filter).
struct SearchPillField: View {
    let prompt: String
    @Binding var text: String
    var identifier: String?
    /// Brings up the keyboard as it appears.
    var takesFocus = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: .reefPrompt(prompt))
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
        .padding(.leading, ReefTheme.Gap.md)
        .padding(.trailing, text.isEmpty ? ReefTheme.Gap.lg : 0)
        .frame(minHeight: ReefTheme.minTap)
        .reefSurface(ReefTheme.fill, radius: ReefTheme.Radius.control)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear {
            if takesFocus { focused = true }
        }
    }
}

/// A filled button with white words: red for the main action, matte for the one beside it.
struct FilledButtonStyle: ButtonStyle {
    let color: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let small = controlSize == .small || controlSize == .mini
        configuration.label
            .font(small ? .footnote.bold() : .body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, small ? ReefTheme.Gap.lg : ReefTheme.Gap.xl)
            .padding(.vertical, small ? 6 : ReefTheme.Gap.md)
            .frame(minHeight: small ? 32 : ReefTheme.minTap)
            .background(color.opacity(isEnabled ? 1 : 0.4), in: Capsule())
            // A small one keeps a 44 pt target around it.
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

extension ButtonStyle where Self == FilledButtonStyle {
    /// Filled red: Play, Retry.
    static var reefProminent: FilledButtonStyle { FilledButtonStyle(color: ReefTheme.accentFill) }
    /// Filled matte grey, for every other filled button.
    static var reefQuiet: FilledButtonStyle { FilledButtonStyle(color: ReefTheme.fill) }
}

/// An icon button whose whole frame is its tap target (at least 44 pt): the size is set inside the button, not
/// around it, so taps off the glyph still land.
struct IconButtonStyle: ButtonStyle {
    var width: CGFloat = ReefTheme.minTap
    var height: CGFloat = ReefTheme.minTap
    var fadesWhenDisabled = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: max(width, ReefTheme.minTap), minHeight: max(height, ReefTheme.minTap))
            .contentShape(Rectangle())
            .opacity(isEnabled || !fadesWhenDisabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
    }
}

extension ButtonStyle where Self == IconButtonStyle {
    static var reefIcon: IconButtonStyle { IconButtonStyle() }

    static func reefIcon(width: CGFloat, height: CGFloat) -> IconButtonStyle {
        IconButtonStyle(width: width, height: height)
    }
}
