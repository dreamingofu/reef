import SwiftUI

/// The cover of a collection that has none of its own (liked and kept songs, Home's shortcuts): its mark on a deep
/// gradient.
struct CollectionArt: View {
    enum Kind {
        case liked, kept, shuffle, server

        var systemImage: String {
            switch self {
            case .liked: "heart.fill"
            case .kept: "arrow.down"
            case .shuffle: "shuffle"
            case .server: "server.rack"
            }
        }

        var colors: [Color] {
            switch self {
            case .liked: [Color(red: 1, green: 0.22, blue: 0.31), Color(red: 0.44, green: 0.05, blue: 0.25)]
            case .kept: [Color(red: 0.16, green: 0.47, blue: 0.5), Color(red: 0.07, green: 0.17, blue: 0.27)]
            case .shuffle: [Color(red: 0.55, green: 0.2, blue: 0.48), Color(red: 0.22, green: 0.09, blue: 0.3)]
            case .server: [Color(red: 0.36, green: 0.37, blue: 0.42), Color(red: 0.17, green: 0.17, blue: 0.2)]
            }
        }

        /// The colour its page starts in.
        var tint: ArtworkTint {
            switch self {
            case .liked: ArtworkTint(red: 0.6, green: 0.1, blue: 0.2)
            case .kept: ArtworkTint(red: 0.12, green: 0.36, blue: 0.4)
            case .shuffle: ArtworkTint(red: 0.4, green: 0.15, blue: 0.4)
            case .server: ArtworkTint(red: 0.25, green: 0.25, blue: 0.3)
            }
        }
    }

    let kind: Kind
    var cornerRadius = ReefTheme.Radius.cover

    var body: some View {
        LinearGradient(colors: kind.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    Image(systemName: kind.systemImage)
                        .font(.system(size: proxy.size.width * 0.36, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}
