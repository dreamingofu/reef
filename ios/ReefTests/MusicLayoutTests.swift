import Foundation
import Testing
import UIKit
@testable import Reef

/// The logic under the music-first layout: the colour a cover lends its page, Home's filters, Your Library's one list
/// and what the strip and Create do to each tab's pages.
@MainActor
struct MusicLayoutTests {
    // MARK: - Cover colours

    private func contrast(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @Test(arguments: [(1.0, 1.0, 1.0), (1.0, 0.95, 0.1), (0.1, 1.0, 0.3), (1.0, 0.1, 0.2), (0.0, 0.0, 0.0), (0.2, 0.3, 0.9)])
    func everyTintKeepsWhiteWordsReadable(red: Double, green: Double, blue: Double) {
        let tint = ArtworkTint(red: red, green: green, blue: blue)
        #expect(contrast(1, tint.luminance) >= 7)
        let lifted = tint.liftedComponents
        #expect(contrast(1, ArtworkTint.luminance(lifted.red, lifted.green, lifted.blue)) >= 4.5)
        #expect(tint.luminance >= ArtworkTint.minLuminance, "the player still stands off the page")
    }

    @Test func aTintKeepsItsHue() {
        let tint = ArtworkTint(red: 0.9, green: 0.2, blue: 0.3)
        #expect(tint.red > tint.green * 2 && tint.red > tint.blue * 2)
    }

    @Test func theLeadingColourIsTheVividOneNotTheAverage() throws {
        // Two thirds grey, a third deep green: the green leads.
        var pixels: [UInt8] = []
        for index in 0..<300 {
            pixels += index % 3 == 0 ? [20, 160, 60, 255] : [120, 120, 124, 255]
        }
        let tint = try #require(ArtworkTint.leading(in: pixels))
        #expect(tint.green > tint.red * 2 && tint.green > tint.blue)
        // Nothing vivid at all: a grey, not a made-up hue.
        let grey = try #require(ArtworkTint.leading(in: Array(repeating: [90, 92, 95, 255], count: 100).flatMap { $0 }))
        #expect(abs(grey.red - grey.blue) < 0.03)
        #expect(ArtworkTint.leading(in: []) == nil)
    }

    @Test func aDrawnImageGivesItsColour() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { context in
            UIColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let tint = try #require(ArtworkTint.leading(in: image))
        #expect(tint.blue > tint.red && tint.blue > tint.green)
    }

    // MARK: - Home's filters

    private func shelf(_ id: String, _ content: HomeShelf.Content) -> HomeShelf {
        HomeShelf(id: id, title: id, content: content)
    }

    @Test func homeOffersOnlyTheFiltersItHasShelvesFor() {
        #expect(HomeFilter.available(in: PersonalHome(feed: nil)) == [.all])
        let empty = [shelf("moods", .moods([])), shelf("quick", .tracks([])), shelf("new", .cards([]))]
        #expect(HomeFilter.available(in: PersonalHome(feed: HomeFeed(shelves: empty))) == [.all])
        let song = Track(id: "aaaaaaaaaa1", title: "Song", artist: "Mia")
        let feed = HomeFeed(shelves: [shelf("quick", .tracks([song])), shelf("charts", .tracks([song])),
                                      shelf("moods", .moods([])), shelf("new", .cards([]))])
        let home = PersonalHome(feed: feed)
        #expect(HomeFilter.available(in: home) == [.all, .songs])
        #expect(home.shelves.filter(HomeFilter.songs.holds).map(\.id) == [.started])
        #expect(home.shelves.filter(HomeFilter.all.holds).count == 1)
        #expect(!HomeFilter.artists.holds(home.shelves[0]))
    }

    // MARK: - Your Library

    private func content(sort: LibrarySort = .original, query: String = "",
                         playlists: LoadState<[PlaylistSummary]>? = nil) -> LibraryContent {
        let song = Track(id: "aaaaaaaaaa1", title: "Song", artist: "Mia", duration: 100)
        return LibraryContent(playlists: playlists ?? .loaded([PlaylistSummary(id: "p1", name: "Zebra", count: 2),
                                                               PlaylistSummary(id: "p2", name: "Alpha", count: 1)]),
                              liked: .loaded([song]), kept: .loaded([]), albums: .loaded([]), query: query, sort: sort)
    }

    @Test func everythingIsOneListWithTheTwoCollectionsPinned() {
        #expect(content().items(for: .all).map(\.name) == ["Liked Songs", "Kept Songs", "Zebra", "Alpha", "Mia"])
        #expect(content(sort: .name).items(for: .all).map(\.name) == ["Liked Songs", "Kept Songs", "Alpha", "Mia", "Zebra"])
        #expect(content().items(for: .playlists).map(\.name) == ["Zebra", "Alpha"])
        #expect(content().items(for: .artists).map(\.name) == ["Mia"])
        #expect(content().items(for: .songs).isEmpty, "songs are rows that play, not pages")
        #expect(content(query: "al").items(for: .all).map(\.name) == ["Alpha"], "a search narrows the pinned ones too")
        #expect(content(query: "liked").items(for: .all).map(\.name) == ["Liked Songs"])
    }

    @Test func oneListThatFailedOrIsOnItsWayLeavesTheOthers() {
        let failed = content(playlists: .failed("Offline"))
        #expect(failed.failure(of: .all) == "Offline")
        #expect(failed.failure(of: .songs) == nil)
        #expect(failed.items(for: .all).map(\.name) == ["Liked Songs", "Kept Songs", "Mia"])
        let loading = content(playlists: .loading)
        #expect(loading.isPending(.playlists))
        #expect(!loading.isPending(.all), "what has answered shows")
    }

    // MARK: - The strip and Create

    @Test func eachTabKeepsItsPagesUntilItIsTappedAgain() {
        let navigation = AppNavigation()
        navigation.open(.liked)
        navigation.select(.library)
        navigation.open(.kept)
        navigation.select(.home)
        #expect(navigation.homePath.routes == [.liked], "still where it was left")
        #expect(navigation.libraryPath.routes == [.kept])
        navigation.select(.home)
        #expect(navigation.homePath.routes.isEmpty, "a second tap goes back to the first page")
        #expect(navigation.libraryPath.routes == [.kept])
    }

    @Test func serverChangeClearsEvenAPushedHistoryQueue() {
        let navigation = AppNavigation()
        navigation.open(.recents([Track(id: "nd:9", title: "Old server", artist: "Band")]))
        #expect(navigation.homePath.routes.count == 1)
        navigation.reset()
        #expect(navigation.homePath.routes.isEmpty)
    }

    @Test func aNewPlaylistOpensInYourLibraryFromAnyTab() {
        let navigation = AppNavigation()
        navigation.openSearch()
        navigation.libraryPath.routes = [.kept]
        navigation.openPlaylist("f1")
        #expect(navigation.selection == .library)
        #expect(navigation.libraryPath.routes == [.localPlaylist("f1")])
        #expect(navigation.searchEntry.takeFocus() == false, "leaving Search puts its keyboard away")
        navigation.reset()
        #expect(navigation.libraryPath.routes.isEmpty, "another server starts over")
    }
}
