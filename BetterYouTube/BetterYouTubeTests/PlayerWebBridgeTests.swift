import Foundation
import Testing
import WebKit
@testable import BetterYouTube

@Suite(.serialized)
@MainActor
struct PlayerWebBridgeTests {
    @Test("WebKit events and navigation failures reach their owning player")
    func owningPlayer() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil })
        let other = PlayerManager(downloadedMediaURL: { _ in nil })
        defer { owner.close(); other.close() }
        #expect(!owner.hasWebView)
        #expect(!other.hasWebView)
        let sharedIssue = PlayerManager.shared.issue
        let script = PlayerScriptBridge(owner: owner)
        owner.play(video())
        let playbackID = try #require(owner.playbackID)
        script.handleMessage(["type": "error", "state": 100,
                              "videoID": owner.currentVideo!.id, "playbackID": playbackID])
        try await waitUntil { owner.issue == .playerError(100) }
        #expect(other.issue == nil)
        #expect(PlayerManager.shared.issue == sharedIssue)
        #expect(!owner.hasWebView)

        let webView = owner.webView
        let navigation = try #require(webView.navigationDelegate as? PlayerNavigationBridge)
        let error = NSError(domain: "PlayerWebBridgeTests", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Fixture load failed"])
        navigation.webView(webView, didFailProvisionalNavigation: nil, withError: error)
        try await waitUntil { owner.issue == .loadFailed("Fixture load failed") }
        #expect(other.issue == nil)
        #expect(PlayerManager.shared.issue == sharedIssue)
    }

    @Test("Late events from an earlier playback of the same video are ignored")
    func reopenedVideo() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil })
        defer { owner.close() }
        let script = PlayerScriptBridge(owner: owner)
        let video = video()
        owner.play(video)
        let previousID = try #require(owner.playbackID)
        owner.play(video)
        let currentID = try #require(owner.playbackID)
        #expect(previousID != currentID)
        script.handleMessage(["type": "error", "state": 100,
                              "videoID": video.id, "playbackID": previousID])
        script.handleMessage(["type": "time", "time": 99.0, "duration": 300.0,
                              "videoID": video.id, "playbackID": previousID])
        script.handleMessage(["type": "time", "time": 12.0, "duration": 300.0,
                              "videoID": video.id, "playbackID": currentID])
        try await waitUntil { owner.progress.currentTime == 12 }
        #expect(owner.issue == nil)
        #expect(owner.progress.duration == 300)
        #expect(!owner.hasWebView)
    }

    @Test("A page that never answers is given up on, and so is the next video's")
    func pageNeverAnswers() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil }, handshakeTimeout: .milliseconds(200))
        defer { owner.close() }
        // Nothing can report back without its handler.
        owner.webView.configuration.userContentController.removeScriptMessageHandler(forName: "player")
        owner.play(video())
        owner.surfaceDidAppear()
        try await waitUntil { owner.issue == .noResponse }

        owner.play(video())
        #expect(owner.issue == nil)
        try await waitUntil { owner.issue == .noResponse }
    }

    @Test("What went wrong with a page isn't replaced by its silence, and a load cut short isn't a failure")
    func loadFailureStays() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil }, handshakeTimeout: .milliseconds(300))
        defer { owner.close() }
        let webView = owner.webView
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "player")
        let navigation = try #require(webView.navigationDelegate as? PlayerNavigationBridge)
        owner.play(video())
        owner.surfaceDidAppear()
        navigation.webView(webView, didFail: nil, withError: URLError(.cancelled))
        try await Task.sleep(for: .milliseconds(50))
        #expect(owner.issue == nil)

        owner.handleLoadFailure("offline")
        try await Task.sleep(for: .milliseconds(500))
        #expect(owner.issue == .loadFailed("offline"))
    }

    @Test("Waiting for more of the video isn't a pause")
    func bufferingKeepsPlaying() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil })
        defer { owner.close() }
        let script = PlayerScriptBridge(owner: owner)
        let video = video()
        owner.play(video)
        let playbackID = try #require(owner.playbackID)
        func report(state: Int) {
            script.handleMessage(["type": "state", "state": state, "videoID": video.id, "playbackID": playbackID])
        }
        report(state: 1)
        try await waitUntil { owner.isPlaying && !owner.isBuffering }
        report(state: 3)
        try await waitUntil { owner.isBuffering }
        #expect(owner.isPlaying)

        // Paused, a skip loads too, and leaves the video paused.
        report(state: 2)
        try await waitUntil { !owner.isPlaying && !owner.isBuffering }
        report(state: 3)
        try await waitUntil { owner.isBuffering }
        #expect(!owner.isPlaying)
    }

    @Test("A page WebKit lost is loaded again where the video was, but not over and over")
    func lostPage() async throws {
        let owner = PlayerManager(downloadedMediaURL: { _ in nil })
        defer { owner.close() }
        let webView = owner.webView
        let navigation = try #require(webView.navigationDelegate as? PlayerNavigationBridge)
        let script = PlayerScriptBridge(owner: owner)
        let video = video()
        owner.play(video)
        let playbackID = try #require(owner.playbackID)
        func report(_ event: [String: Any]) {
            script.handleMessage(event.merging(["videoID": video.id, "playbackID": playbackID]) { $1 })
        }
        report(["type": "ready"])
        report(["type": "state", "state": 1])
        report(["type": "time", "time": 42.0, "duration": 300.0])
        try await waitUntil { owner.isPlaying && owner.progress.currentTime == 42 }

        navigation.webViewWebContentProcessDidTerminate(webView)
        #expect(!owner.isPlaying)
        #expect(owner.isBuffering)
        #expect(owner.issue == nil)
        #expect(owner.progress.currentTime == 42)

        navigation.webViewWebContentProcessDidTerminate(webView)
        #expect(!owner.isBuffering)
        guard case .loadFailed = owner.issue else {
            Issue.record("A page lost twice in a row was loaded again")
            return
        }
        // Asking for it is another matter.
        owner.resume()
        #expect(owner.issue == nil)
    }

    private func video() -> Video {
        Video(id: UUID().uuidString, title: "Fixture", channelId: "fixture", channelTitle: "Fixture",
              description: "", thumbnailURL: nil, publishedAt: nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}
