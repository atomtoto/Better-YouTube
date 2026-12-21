import Foundation

// What the app and the Watch both need to talk to YouTube: how a question is written into a
// request, and how the text that comes back is read.

extension URLComponents {
    /// Sets the query so that the server reads every value exactly as it was typed.
    ///
    /// `queryItems` on its own leaves a `+` as it is, which a URL allows and which YouTube, like
    /// most servers, reads as a space: "canal+" was searched for as "canal", and "c++" as "c".
    mutating func setQuery(_ items: [URLQueryItem]) {
        queryItems = items
        // A space is already written `%20`, so any `+` left is one that was typed.
        percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    /// A query value as the web writes one, where a `+` stands for a space and `%2B` for a plus:
    /// `?q=lofi+beats`.
    func formValue(_ name: String) -> String? {
        percentEncodedQueryItems?.first { $0.name == name }?.value?
            .replacingOccurrences(of: "+", with: " ")
            .removingPercentEncoding
    }
}

extension Locale {
    /// The reader's country, for YouTube to answer as it would there: a request that doesn't say is
    /// taken for one from the United States. `nil` for a region that isn't one country, like Latin
    /// America's `419`.
    var youTubeRegionCode: String? {
        region.map(\.identifier).flatMap { $0.count == 2 ? $0 : nil }
    }
}

/// The API's daily allowances: one for searches, one for everything else.
enum YouTubeQuota {
    /// Whether a refusal is for a day's allowance used up. Two of them are, and only the message
    /// tells the second from asking too fast: "Quota exceeded for … per day".
    static func isUsedUp(status: Int, reasons: Set<String>, message: String?) -> Bool {
        if reasons.contains("quotaExceeded") { return true }
        return (status == 429 || reasons.contains("rateLimitExceeded"))
            && message?.localizedCaseInsensitiveContains("per day") == true
    }
}

/// Text the API wrote for a web page, for an app to show.
enum HTMLText {
    /// One of the API's messages, some of which come with links and code in them.
    static func plain(_ text: String) -> String {
        decoded(text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
    }

    /// `search.list` hands titles over escaped — `Tom &amp; Jerry`, `It&#39;s` — where every other
    /// endpoint gives them as they are.
    static func decoded(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = text[...]
        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[..<ampersand]
            rest = rest[ampersand...]
            // Read once only, so that a title really about `&amp;` keeps it. An ampersand with no
            // semicolon within reach is just an ampersand.
            if let semicolon = rest.prefix(10).firstIndex(of: ";"),
               let character = character(named: rest[..<semicolon].dropFirst()) {
                result.append(character)
                rest = rest[semicolon...].dropFirst()
            } else {
                result.append("&")
                rest = rest.dropFirst()
            }
        }
        return result + rest
    }

    private static func character(named name: Substring) -> Character? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{A0}"
        default:
            guard name.first == "#" else { return nil }
            let digits = name.dropFirst()
            let isHex = digits.first == "x" || digits.first == "X"
            let code = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            return code.flatMap(Unicode.Scalar.init).map(Character.init)
        }
    }
}
