import SwiftUI

extension EnvironmentValues {
    /// How much of a page's foot the mini player and the strip of destinations cover.
    @Entry var bottomBarsHeight: CGFloat = 0
}

extension View {
    /// Keeps a page's last rows clear of the mini player and the strip, which float over every tab.
    func clearsBottomBars() -> some View {
        modifier(ClearsBottomBars())
    }
}

private struct ClearsBottomBars: ViewModifier {
    @Environment(\.bottomBarsHeight) private var height

    func body(content: Content) -> some View {
        content.safeAreaPadding(.bottom, height)
    }
}

/// The foot of the app: the mini player while something is queued, right above the flat strip of destinations.
struct BottomBars: View {
    let navigation: AppNavigation
    let openNowPlaying: () -> Void
    let create: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            MiniPlayerView(openNowPlaying: openNowPlaying)
            DestinationStrip(navigation: navigation, create: create)
        }
    }
}

/// Home, Search, Your Library and Create, evenly spaced over the whole width: an icon over its name, white where the
/// listener is. Create is no page: it opens the sheet that names a new playlist.
private struct DestinationStrip: View {
    let navigation: AppNavigation
    let create: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            destination(.home, "Home", systemImage: "house", selectedImage: "house.fill", id: "home")
            destination(.search, "Search", systemImage: "magnifyingglass", selectedImage: "magnifyingglass", id: "search")
            destination(.library, "Your Library", systemImage: "books.vertical", selectedImage: "books.vertical.fill",
                        id: "library")
            item("Create", systemImage: "plus", isSelected: false, action: create)
                .accessibilityHint("Makes a new playlist")
                .accessibilityIdentifier("tab.create")
        }
        .background(ReefTheme.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Destinations")
    }

    private func destination(_ tab: AppTab, _ title: String, systemImage: String, selectedImage: String,
                             id: String) -> some View {
        let isSelected = navigation.selection == tab
        return item(title, systemImage: isSelected ? selectedImage : systemImage, isSelected: isSelected) {
            navigation.select(tab)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("tab.\(id)")
    }

    private func item(_ title: String, systemImage: String, isSelected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 21, weight: isSelected ? .bold : .regular))
                    .frame(height: 25)
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? .white : ReefTheme.muted)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        // Fixed like the system's own bar, which names its items in a large preview instead.
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: systemImage)
        }
    }
}

/// The round red Reef initial at the top left of Home, Search and Your Library: Settings.
struct ReefInitialButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(action: openSettings) {
            Text("R")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(ReefTheme.accent, in: Circle())
                .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The circle, not its 44 pt frame, sits on the page's margin.
        .padding(.leading, -6)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settings.open")
    }
}

/// The top of Search and Your Library: the initial, the page's bold name, then its buttons.
struct RootHeader<Actions: View>: View {
    let title: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: ReefTheme.Gap.xs) {
            ReefInitialButton()
            Text(title)
                .font(.title2.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: ReefTheme.Gap.sm)
            actions()
        }
        .frame(minHeight: 52)
    }
}
