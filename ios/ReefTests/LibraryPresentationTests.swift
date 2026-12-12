import Testing
@testable import Reef

/// What the Library page derives from the stores' lists: its artists and what it says while lists load or fail.
@MainActor
struct LibraryPresentationTests {
    private static let channel = "UCabcdefghijklmnopqrstuv"
    private static let otherChannel = "UCzyxwvutsrqponmlkjihgfe"

    private static func song(_ id: String, _ credits: [ArtistCredit], artist: String = "") -> Track {
        Track(id: "yt:\(id)", title: id, artist: artist, artists: credits)
    }

    private static func content(liked: LoadState<[Track]>, kept: LoadState<[Track]>,
                                query: String = "") -> LibraryContent {
        LibraryContent(playlists: .loaded([]), liked: liked, kept: kept, albums: .loaded([]), query: query,
                       sort: .original)
    }

    @Test func creditsWithOnePageIDAreOneArtistWhateverTheyAreCalled() {
        let tracks = [
            Self.song("aaaaaaaaaa1", [ArtistCredit(name: "Artist A", id: Self.channel)]),
            Self.song("aaaaaaaaaa2", [ArtistCredit(name: "Artist Alias", id: Self.channel)]),
        ]
        let artists = LibraryArtist.collect(from: tracks)
        #expect(artists.count == 1)
        #expect(artists.first?.name == "Artist A")
        #expect(artists.first?.songs == 2)
        #expect(artists.first?.route == .artist(Self.channel))
    }

    @Test func artistIDsAreUniqueForSameNamesAndAliases() {
        let tracks = [
            Self.song("aaaaaaaaaa1", [ArtistCredit(name: "Shared", id: Self.channel)]),
            Self.song("aaaaaaaaaa2", [ArtistCredit(name: "Shared", id: Self.otherChannel)]),
            Self.song("aaaaaaaaaa3", [ArtistCredit(name: "shared")]),
            Self.song("aaaaaaaaaa4", [ArtistCredit(name: "Alias", id: Self.channel)]),
            Self.song("aaaaaaaaaa5", [], artist: "Plain Name"),
            Self.song("aaaaaaaaaa6", [], artist: "plain name"),
        ]
        let artists = LibraryArtist.collect(from: tracks)
        #expect(Set(artists.map(\.id)).count == artists.count)
        #expect(artists.map(\.name) == ["Shared", "Shared", "Plain Name"])
        #expect(artists.map(\.songs) == [3, 1, 2])
        #expect(artists.last?.route == .search("Plain Name"))
    }

    @Test func aNameWithoutAnIDJoinsTheArtistWhoseIDComesLater() {
        let tracks = [
            Self.song("aaaaaaaaaa1", [ArtistCredit(name: "Band")]),
            Self.song("aaaaaaaaaa2", [ArtistCredit(name: "Band", id: Self.channel)]),
        ]
        let artists = LibraryArtist.collect(from: tracks)
        #expect(artists.count == 1)
        #expect(artists.first?.route == .artist(Self.channel))
        #expect(artists.first?.songs == 2)
    }

    @Test func failedListsSayTheyDidntLoadInsteadOfLoading() {
        let failed = Self.content(liked: .failed("Offline"), kept: .failed("Offline"))
        #expect(failed.songsPending == false)
        #expect(failed.songsFailure == "Offline")
        #expect(failed.summary(for: .songs) == "Songs didn't load")
        #expect(failed.summary(for: .artists) == "Songs didn't load")

        let loading = Self.content(liked: .loading, kept: .idle)
        #expect(loading.songsPending)
        #expect(loading.summary(for: .songs) == "Loading")
    }

    @Test func collectionTilesSayLoadingOnlyWhileTheirListIsOnItsWay() {
        #expect(LibraryContent.collectionCaption(.idle) == "Loading")
        #expect(LibraryContent.collectionCaption(.loading) == "Loading")
        #expect(LibraryContent.collectionCaption(.failed("Offline")) == "Couldn't load")
        #expect(LibraryContent.collectionCaption(.loaded([])) == "0 songs")
        #expect(LibraryContent.collectionCaption(.loaded([Self.song("aaaaaaaaaa1", [])])) == "1 song")
        let many = [Self.song("aaaaaaaaaa1", []), Self.song("aaaaaaaaaa2", []), Self.song("aaaaaaaaaa3", [])]
        #expect(LibraryContent.collectionCaption(.loaded(many)) == "3 songs")
    }

    @Test func oneFailedListKeepsTheOthersSongsAndArtists() {
        let liked = [Self.song("aaaaaaaaaa1", [ArtistCredit(name: "Band", id: Self.channel)])]
        let partial = Self.content(liked: .loaded(liked), kept: .failed("Offline"))
        #expect(partial.songsPending == false)
        #expect(partial.songsFailure == "Offline")
        #expect(partial.filteredSongs.map(\.id) == ["yt:aaaaaaaaaa1"])
        #expect(partial.filteredArtists.map(\.name) == ["Band"])
        #expect(partial.summary(for: .songs) == "1 song")
    }
}
