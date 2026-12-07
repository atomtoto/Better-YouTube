import Foundation
import Testing
@testable import BetterYouTube

struct SkipRunTests {
    private let duration: Double = 600
    private let now = Date(timeIntervalSince1970: 1_000)

    @Test("Skips made one after another add up")
    func addsUp() {
        let first = SkipRun(continuing: nil, skipping: 10, from: 100, at: now, duration: duration)
        #expect(first.seconds == 10)
        let second = SkipRun(continuing: first, skipping: 10, from: 110, at: now.addingTimeInterval(0.4), duration: duration)
        #expect(second.seconds == 20)
        let third = SkipRun(continuing: second, skipping: 10, from: 120, at: now.addingTimeInterval(0.8), duration: duration)
        #expect(third.seconds == 30)
        #expect(third.start == 100)
    }

    @Test("A skip long after the last one counts on its own, and so does one the other way")
    func restarts() {
        let first = SkipRun(continuing: nil, skipping: 10, from: 100, at: now, duration: duration)
        let later = SkipRun(
            continuing: first,
            skipping: 10,
            from: 120,
            at: now.addingTimeInterval(SkipRun.pause + 0.1),
            duration: duration
        )
        #expect(later.seconds == 10)
        let back = SkipRun(continuing: later, skipping: -10, from: 130, at: now.addingTimeInterval(SkipRun.pause + 0.2), duration: duration)
        #expect(back.seconds == -10)
        #expect(back.start == 130)
    }

    @Test("A run stops at the ends of the video")
    func staysWithinTheVideo() {
        let forward = SkipRun(continuing: nil, skipping: 10, from: 585, at: now, duration: duration)
        let further = SkipRun(continuing: forward, skipping: 10, from: 595, at: now.addingTimeInterval(0.4), duration: duration)
        #expect(further.seconds == 15)
        // Nothing left to skip towards: the run says so, and the pill stays away.
        let atTheEnd = SkipRun(continuing: nil, skipping: 10, from: 600, at: now, duration: duration)
        #expect(atTheEnd.seconds == 0)
        let backward = SkipRun(continuing: nil, skipping: -10, from: 4, at: now, duration: duration)
        #expect(backward.seconds == -4)
    }

    @Test("A shorter video swapped in for the last one starts a run of its own")
    func newVideo() {
        let first = SkipRun(continuing: nil, skipping: 10, from: 585, at: now, duration: duration)
        let shorter = SkipRun(continuing: first, skipping: 10, from: 20, at: now.addingTimeInterval(0.4), duration: 120)
        #expect(shorter.seconds == 10)
        #expect(shorter.start == 20)
    }
}
