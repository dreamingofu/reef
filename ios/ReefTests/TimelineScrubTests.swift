import Foundation
import Testing
@testable import Reef

/// A drag on the timeline belongs to the queue entry it started on.
struct TimelineScrubTests {
    private let first = UUID()
    private let second = UUID()

    @Test func aDragPointsIntoTheEntryItStartedOn() {
        var scrub = TimelineScrub(entry: first, seconds: 10)
        scrub.move(to: 42)
        #expect(scrub.target(in: first) == 42)
    }

    @Test func anotherEntryIsNeverMovedByIt() {
        // The same song queued twice is two entries.
        var scrub = TimelineScrub(entry: first, seconds: 10)
        #expect(scrub.target(in: second) == nil, "even before the view has heard of the change")
        scrub.entryDidChange(to: second)
        scrub.move(to: 42)
        #expect(scrub.target(in: second) == nil)
        scrub.entryDidChange(to: first)
        #expect(scrub.target(in: first) == nil, "nor does it come back to life with the first one")
    }

    @Test func nothingPlayingHasNoTarget() {
        #expect(TimelineScrub(entry: nil, seconds: 10).target(in: nil) == nil)
    }
}
