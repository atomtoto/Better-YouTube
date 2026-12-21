import Foundation
import Testing
@testable import BetterYouTube

/// What a search says of the reader and of the text typed, and what comes back in return.
struct SearchTextTests {
    @Test("a plus sign that was typed is a plus sign for YouTube")
    func plusSigns() throws {
        var components = try #require(URLComponents(string: "https://example.com/search"))
        components.setQuery([
            URLQueryItem(name: "q", value: "canal+ c++ & co=50%"),
            URLQueryItem(name: "hl", value: "fr")
        ])
        #expect(components.percentEncodedQuery == "q=canal%2B%20c%2B%2B%20%26%20co%3D50%25&hl=fr")
        #expect(components.queryItems?.first?.value == "canal+ c++ & co=50%")
    }

    @Test("a search in a link reads as a web page writes one")
    func searchesInLinks() {
        func term(_ link: String) -> String? { URLComponents(string: link)?.formValue("q") }
        #expect(term("betteryoutube://search?q=lofi+beats") == "lofi beats")
        #expect(term("betteryoutube://search?q=lofi%20beats") == "lofi beats")
        #expect(term("betteryoutube://search?q=canal%2B&x=1") == "canal+")
        #expect(term("betteryoutube://search?x=1") == nil)
    }

    @Test("only a country is given as the reader's")
    func country() {
        #expect(Locale(identifier: "fr_FR").youTubeRegionCode == "FR")
        #expect(Locale(identifier: "es_419").youTubeRegionCode == nil)
        #expect(Locale(identifier: "en_001").youTubeRegionCode == nil)
    }

    @Test("one of Google's messages loses its markup")
    func markup() {
        #expect(HTMLText.plain("The <code><a href=\"/x#y\">videoId</a></code> parameter isn&#39;t valid.")
            == "The videoId parameter isn't valid.")
    }
}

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
