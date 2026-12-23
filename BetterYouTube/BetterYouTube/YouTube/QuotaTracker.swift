import Foundation

/// One endpoint's share of a day's quota.
struct QuotaSpend: Identifiable {
    let endpoint: String
    let units: Int

    var id: String { endpoint }

    /// The endpoint under a name that means something outside the API client.
    var title: String {
        switch endpoint {
        case "videos": return String(localized: "Videos")
        case "channels": return String(localized: "Channels")
        case "playlists": return String(localized: "Playlists")
        case "playlistItems": return String(localized: "Playlist Items")
        case "subscriptions": return String(localized: "Subscriptions")
        case "commentThreads": return String(localized: "Comments")
        case "rate": return String(localized: "Likes")
        case "getRating": return String(localized: "Like Status")
        default: return endpoint.capitalized
        }
    }
}

/// What the day's API calls have cost, counted here on the device.
///
/// The Data API gives a new Cloud project two daily allowances: 100 searches, which are counted
/// on their own, and 10,000 units for everything else. It offers no endpoint that reports what is
/// left of either, so the only way to show a number is to price the calls as they go out. Every
/// request in `YouTubeAPIService` passes through one place, which is where the counting happens.
///
/// Two things follow from that, and Settings says both: the total covers what *this device*
/// spent, while the allowance belongs to the Cloud project behind the API key and anything else
/// using that key spends from the same pot; and the count is Google's published price list
/// applied locally, not a reading taken from Google.
///
/// The day rolls over at midnight in Google's own time zone — Pacific, not local — so that is
/// the calendar the boundary is computed in.
@MainActor
final class QuotaTracker: ObservableObject {
    static let shared = QuotaTracker()

    /// The daily allowance every Cloud project starts with, searches aside.
    static let dailyLimit = 10_000
    /// The searches a day every Cloud project starts with, further pages included.
    static let dailySearchLimit = 100
    /// The endpoint those are counted by.
    private static let searchEndpoint = "search"

    /// Searches made since the last reset.
    @Published private(set) var searches: Int = 0
    /// Units spent since the last reset, on everything but searches.
    @Published private(set) var used: Int = 0
    /// Units per endpoint, so Settings can say where the day went.
    @Published private(set) var spending: [String: Int] = [:]

    /// The Pacific day the totals above belong to.
    private var day: String
    private let defaults: UserDefaults

    private enum Key {
        static let day = "quota_day"
        static let used = "quota_used"
        static let spending = "quota_spending"
        static let searches = "quota_searches"
    }

    /// The defaults are the app's own unless handed in, which is what the tests do.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.day = Self.currentDay()
        // Yesterday's total is Google's to forget, not ours to carry over.
        guard defaults.string(forKey: Key.day) == day else {
            persist()
            return
        }
        used = defaults.integer(forKey: Key.used)
        spending = defaults.dictionary(forKey: Key.spending) as? [String: Int] ?? [:]
        searches = defaults.integer(forKey: Key.searches)
        // Searches made today before an update: they were counted as 100 units each, out of the
        // allowance everything else shares.
        if let units = spending.removeValue(forKey: Self.searchEndpoint) {
            used = max(0, used - units)
            searches += units / 100
            persist()
        }
    }

    // MARK: - Counting

    /// Charges one call. Called for every request that reaches the API, whatever it answers:
    /// a rejected call is billed like an accepted one.
    func record(units: Int, endpoint: String) {
        guard units > 0, !endpoint.isEmpty else { return }
        rollOverIfNeeded()
        if endpoint == Self.searchEndpoint {
            searches += units
        } else {
            used += units
            spending[endpoint, default: 0] += units
        }
        persist()
    }

    /// Google's price list, in units per call:
    /// https://developers.google.com/youtube/v3/determine_quota_cost
    ///
    /// Reads are 1 unit, and anything that writes is 50, the price of every change to the Watch
    /// Later playlist. A search is 1 too, but out of the hundred a day it has to itself — which
    /// is why the app reads a channel's uploads through its uploads playlist rather than
    /// searching for them.
    nonisolated static func cost(method: String) -> Int {
        method.uppercased() == "GET" ? 1 : 50
    }

    /// Rolls the counter over once the Pacific day has turned. Also called from Settings, so a
    /// screen left open overnight doesn't keep showing yesterday's total.
    func refresh() {
        rollOverIfNeeded()
    }

    /// Starts the day over by hand — for when the count has drifted from what the Cloud Console
    /// shows because the same key was spent somewhere else.
    func reset() {
        startDay(Self.currentDay())
    }

    private func rollOverIfNeeded() {
        let today = Self.currentDay()
        guard today != day else { return }
        startDay(today)
    }

    private func startDay(_ today: String) {
        day = today
        used = 0
        spending = [:]
        searches = 0
        persist()
    }

    private func persist() {
        defaults.set(day, forKey: Key.day)
        defaults.set(used, forKey: Key.used)
        defaults.set(spending, forKey: Key.spending)
        defaults.set(searches, forKey: Key.searches)
    }

    // MARK: - What Settings shows

    var remaining: Int { max(0, Self.dailyLimit - used) }

    var remainingSearches: Int { max(0, Self.dailySearchLimit - searches) }

    /// Whether anything has been counted today.
    var isUntouched: Bool { used == 0 && searches == 0 }

    /// The share of the allowance spent, 0...1.
    var fraction: Double {
        min(1, max(0, Double(used) / Double(Self.dailyLimit)))
    }

    /// When the allowances come back: the next midnight in Google's time zone, as a date the UI
    /// can show in the reader's own.
    nonisolated static var resetDate: Date {
        let startOfDay = quotaCalendar.startOfDay(for: Date())
        return quotaCalendar.date(byAdding: .day, value: 1, to: startOfDay) ?? startOfDay
    }

    /// Where the day's units went, biggest first.
    var breakdown: [QuotaSpend] {
        spending
            .map { QuotaSpend(endpoint: $0.key, units: $0.value) }
            .sorted { first, second in
                first.units == second.units
                    ? first.endpoint < second.endpoint
                    : first.units > second.units
            }
    }

    // MARK: - Google's day

    private nonisolated static let quotaCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        if let pacific = TimeZone(identifier: "America/Los_Angeles") {
            calendar.timeZone = pacific
        }
        return calendar
    }()

    /// Today in Pacific time, as a key stable enough to compare two launches by.
    private static func currentDay() -> String {
        let components = quotaCalendar.dateComponents([.year, .month, .day], from: Date())
        return "\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)"
    }
}
