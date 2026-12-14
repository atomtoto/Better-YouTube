import Testing
import WebKit
@testable import BetterYouTube

/// Serialized: the page the player reaches is one per app, so two tests adopting pages at once
/// would be testing each other.
@Suite(.serialized)
@MainActor
struct YouTubePagePlaybackTests {
    @Test("A video playing on the page is paused, and one already quiet is left alone")
    func pausesWhateverPlays() async throws {
        let page = try await loadedPage()
        YouTubePagePlayback.adopt(page)
        YouTubePagePlayback.pause()
        try await waitUntil { await self.paused(on: page) == "playing" }
    }

    @Test("The page the feed is showing is the one that gets quietened")
    func adoptsLatestPage() async throws {
        let old = try await loadedPage()
        let newest = try await loadedPage()
        YouTubePagePlayback.adopt(old)
        YouTubePagePlayback.adopt(newest)
        YouTubePagePlayback.pause()
        try await waitUntil { await self.paused(on: newest) == "playing" }
        let leftAlone = await paused(on: old)
        #expect(leftAlone.isEmpty)
    }

    /// A web view with no media of its own never really plays, so these elements stand in for
    /// YouTube's videos: what is being checked is which of them the script decides to pause.
    private func loadedPage() async throws -> WKWebView {
        let page = WKWebView()
        page.loadHTMLString("""
        <html><body>
          <video id="playing"></video>
          <video id="quiet"></video>
          <audio id="quietAudio"></audio>
          <script>
            window.paused = [];
            for (const id of ['playing', 'quiet', 'quietAudio']) {
              const element = document.getElementById(id);
              element.pause = () => window.paused.push(id);
            }
            const playing = document.getElementById('playing');
            Object.defineProperty(playing, 'paused', { get: () => false });
            document.body.id = 'loaded';
          </script>
        </body></html>
        """, baseURL: nil)
        try await waitUntil { (try? await page.evaluateJavaScript("document.body?.id")) as? String == "loaded" }
        return page
    }

    private func paused(on page: WKWebView) async -> String {
        (try? await page.evaluateJavaScript("window.paused.join(',')")) as? String ?? ""
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Condition never became true")
    }
}
