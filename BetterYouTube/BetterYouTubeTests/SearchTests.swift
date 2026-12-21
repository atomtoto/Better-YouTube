import Foundation
import Testing
@testable import BetterYouTube

/// The day's allowances, as they are counted here.
@MainActor
struct QuotaTrackerTests {
    private let scratch: ScratchDefaults
    private var defaults: UserDefaults { scratch.defaults }

    init() throws {
        scratch = try ScratchDefaults()
    }

    @Test("a search is counted on its own, and everything else in units")
    func twoAllowances() {
        let quota = QuotaTracker(defaults: defaults)
        #expect(quota.isUntouched)
        quota.record(units: QuotaTracker.cost(method: "GET"), endpoint: "search")
        quota.record(units: QuotaTracker.cost(method: "GET"), endpoint: "videos")
        quota.record(units: QuotaTracker.cost(method: "POST"), endpoint: "playlistItems")

        #expect(quota.searches == 1)
        #expect(quota.remainingSearches == 99)
        #expect(quota.used == 51)
        #expect(quota.remaining == 9_949)
        #expect(quota.breakdown.map(\.endpoint) == ["playlistItems", "videos"])

        let relaunched = QuotaTracker(defaults: defaults)
        #expect(relaunched.searches == 1)
        #expect(relaunched.used == 51)

        relaunched.reset()
        #expect(relaunched.isUntouched)
        #expect(QuotaTracker(defaults: defaults).isUntouched)
    }

    @Test("today's searches counted at the old price are counted again at the new one")
    func oldCount() {
        QuotaTracker(defaults: defaults).record(units: 7, endpoint: "videos")
        defaults.set(307, forKey: "quota_used")
        defaults.set(["videos": 7, "search": 300], forKey: "quota_spending")

        let quota = QuotaTracker(defaults: defaults)
        #expect(quota.searches == 3)
        #expect(quota.used == 7)
        #expect(QuotaTracker(defaults: defaults).searches == 3)
    }

    @Test("another day's count is not carried over")
    func anotherDay() {
        let quota = QuotaTracker(defaults: defaults)
        quota.record(units: 1, endpoint: "search")
        quota.record(units: 1, endpoint: "videos")
        defaults.set("2020-1-1", forKey: "quota_day")
        #expect(QuotaTracker(defaults: defaults).isUntouched)
    }

    @Test("the allowances come back within a day, at midnight in California")
    func resetDate() throws {
        let reset = QuotaTracker.resetDate
        #expect(reset > Date())
        #expect(reset < Date().addingTimeInterval(25 * 60 * 60))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(calendar.dateComponents([.hour, .minute, .second], from: reset) == DateComponents(hour: 0, minute: 0, second: 0))
    }
}

/// Defaults of a test's own, gone when it is over.
private final class ScratchDefaults {
    let defaults: UserDefaults
    private let name = "SearchTests.\(UUID().uuidString)"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: name))
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}
