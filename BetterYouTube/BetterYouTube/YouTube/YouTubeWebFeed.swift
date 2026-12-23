import SwiftUI
import WebKit

/// Where you sign in to youtube.com, on the session `YouTubeWebSession` keeps.
///
/// It is YouTube's own sign-in, in a web view, exactly as a browser would show it — the app never
/// sees what you type and never reads a cookie back out of the store.
struct YouTubeSignInView: View {
    @EnvironmentObject private var session: YouTubeWebSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            YouTubeWebPage(interceptsVideoTaps: false)
                .onAppear { session.invalidateFeed() }
                .onDisappear {
                    session.invalidateFeed()
                    Task { await session.refresh() }
                }
                .ignoresSafeArea(edges: .bottom)
                // The page has no WebAuthn (see `withoutWebAuthn`), so Google never offers a
                // passkey here. Say so before someone goes looking for one.
                .safeAreaBar(edge: .top) {
                    Label("Passkeys don't work here. Sign in with your Google password.", systemImage: "key.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
                .navigationTitle("youtube.com")
                .inlineNavigationBar()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            Task {
                                await session.refresh()
                                dismiss()
                            }
                        }
                    }
                }
        }
        #if os(macOS)
        // A WKWebView has no useful intrinsic size in a Settings sheet. Give the sheet a
        // browser-sized viewport so the sign-in page can actually render and receive clicks.
        .frame(minWidth: 720, idealWidth: 900, minHeight: 560, idealHeight: 700)
        #endif
    }
}

/// YouTube's own home page, shown in place of the app's cards when Settings asks for it.
///
/// Taps on a video are caught and handed to the app's player, so the mini player, the history and
/// the landscape full screen all keep working. Everything else navigates as YouTube intends.
struct YouTubeWebFeedView: View {
    @ObservedObject var navigation: YouTubeWebNavigationModel

    var body: some View {
        YouTubeWebPage(interceptsVideoTaps: true, navigation: navigation)
    }
}

/// YouTube's page, as far as the app's player is concerned: something to quieten.
///
/// The page plays by itself — a preview under the pointer, a video started before the app's
/// player took the screen — and nothing of it can be seen once the player covers it, while all of
/// it can be heard. The page belongs to the view that made it, so it registers here for the
/// player to reach; the reference is weak, and both go away together.
@MainActor
enum YouTubePagePlayback {
    private static weak var webView: WKWebView?

    /// Called by the page as it is made: from then on, this is the page that has to fall silent.
    static func adopt(_ webView: WKWebView) {
        self.webView = webView
    }

    /// Pauses whatever the page is playing, and does nothing at all when it plays nothing.
    static func pause() {
        guard let webView else { return }
        webView.evaluateJavaScript(pauseScript, completionHandler: nil)
    }

    /// The media element rather than YouTube's own pause button: the page's controls are behind
    /// the app's player by then, and a video element paused is paused however it's controlled.
    /// `paused` is read first, so a page that is merely sitting there is left entirely alone.
    private static let pauseScript = """
    (function () {
      document.querySelectorAll('video,audio').forEach(function (media) {
        if (!media.paused) { media.pause(); }
      });
    })();
    """
}

@MainActor
final class YouTubeWebNavigationModel: ObservableObject {
    @Published private(set) var canGoBack = false
    weak var webView: WKWebView?

    func adopt(_ webView: WKWebView) {
        self.webView = webView
        canGoBack = webView.canGoBack
    }

    func update() { canGoBack = webView?.canGoBack == true }
    func goBack() { if webView?.canGoBack == true { webView?.goBack() } }
}

/// The web view behind both of the above.
@MainActor
private struct YouTubeWebPage {
    /// Whether a tap on a video should open the app's player instead of YouTube's.
    let interceptsVideoTaps: Bool
    var navigation: YouTubeWebNavigationModel? = nil

    /// Explicitly on the main actor: `makeUIView`/`makeNSView` are isolated by the representable
    /// protocol itself, and lifting the body out of them into a shared method left it nowhere.
    @MainActor
    fileprivate func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = YouTubeWebSession.shared.configuration()

        configuration.userContentController.addUserScript(
            WKUserScript(
                source: Coordinator.withoutWebAuthn,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )

        if interceptsVideoTaps {
            configuration.userContentController.add(coordinator, name: Coordinator.handler)
            for script in [Coordinator.tapScript, Coordinator.hideAdsScript] {
                configuration.userContentController.addUserScript(
                    WKUserScript(
                        source: script,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: false
                    )
                )
            }
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = YouTubeWebSession.userAgent
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        coordinator.attach(webView)
        webView.load(URLRequest(url: YouTubeWebSession.homeURL))
        return webView
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(interceptsVideoTaps: interceptsVideoTaps, navigation: navigation)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let handler = "youTubeVideoTap"
        private let interceptsVideoTaps: Bool
        private weak var navigation: YouTubeWebNavigationModel?
        private var backObservation: NSKeyValueObservation?

        init(interceptsVideoTaps: Bool, navigation: YouTubeWebNavigationModel?) {
            self.interceptsVideoTaps = interceptsVideoTaps
            self.navigation = navigation
        }

        @MainActor
        func attach(_ webView: WKWebView) {
            // Only the feed's page hands its videos to the player; the sign-in one is left out.
            if interceptsVideoTaps { YouTubePagePlayback.adopt(webView) }
            navigation?.adopt(webView)
            backObservation = webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.navigation?.update() }
            }
        }

        /// Takes WebAuthn off the page, so signing in offers a password rather than a passkey.
        ///
        /// `WKWebView` has no passkey support: only Safari and `ASWebAuthenticationSession` can
        /// complete one. But the interfaces a page tests for are present, so Google offers a
        /// passkey, the request goes nowhere, and sign-in dead-ends with no way back. Hiding
        /// them makes the page's own feature detection true, and Google falls straight through
        /// to the password it can actually accept.
        static let withoutWebAuthn = """
        (function () {
          try { delete window.PublicKeyCredential; } catch (e) {}
          try {
            Object.defineProperty(window, 'PublicKeyCredential', { value: undefined, configurable: true });
          } catch (e) {}
          try {
            Object.defineProperty(navigator, 'credentials', { value: undefined, configurable: true });
          } catch (e) {}
        })();
        """

        /// Takes the promoted cards out of the feed, so this rendering shows what the native one
        /// shows. The same slots the reader skips when it harvests ids, named rather than
        /// guessed: YouTube's ad renderers are custom elements, and a stylesheet can address
        /// them directly. A rule that matches nothing costs nothing, so retired names can stay.
        static let hideAdsScript = """
        (function () {
          var css = [
            'ytm-promoted-video-renderer',
            'ytm-compact-promoted-video-renderer',
            'ytm-promoted-sparkles-web-renderer',
            'ytm-promoted-sparkles-text-search-renderer',
            'ytm-companion-slot-renderer',
            'ytm-action-companion-ad-renderer',
            'ytm-ad-slot-renderer',
            'ytd-promoted-video-renderer',
            'ytd-promoted-sparkles-web-renderer',
            'ytd-ad-slot-renderer',
            'ytd-display-ad-renderer',
            'ytd-in-feed-ad-layout-renderer',
            '[data-is-ad]',
            '#player-ads',
            '#masthead-ad'
          ].join(',') + '{display:none !important;}';

          var style = document.createElement('style');
          style.textContent = css;
          (document.head || document.documentElement).appendChild(style);
        })();
        """

        /// The mobile site routes in JavaScript, so most taps never become a navigation the
        /// delegate below would see. This catches the click first — capture phase, before
        /// YouTube's own handlers — and hands the id over.
        static let tapScript = """
        document.addEventListener('click', function (event) {
          var target = event.target;
          var link = target && target.closest ? target.closest('a[href*="watch?v="]') : null;
          if (!link) { return; }
          var match = (link.getAttribute('href') || '').match(/[?&]v=([A-Za-z0-9_-]{11})/);
          if (!match) { return; }
          event.preventDefault();
          event.stopPropagation();
          try { window.webkit.messageHandlers.youTubeVideoTap.postMessage(match[1]); } catch (e) {}
        }, true);
        """

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let videoId = message.body as? String else { return }
            handOff(videoId)
        }

        /// Gives a tapped video to the app's player, with the page quietened first: the player
        /// only has the id at this point and waits on its lookup, and a video already playing on
        /// the page would be heard over it until the player's own starts.
        private func handOff(_ videoId: String) {
            YouTubePagePlayback.pause()
            Task { @MainActor in await PlayerManager.shared.open(videoId: videoId) }
        }

        /// Switching channel happens on this page, from YouTube's own account menu, and ends in a
        /// fresh load of it: each load says again which channel it is.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard interceptsVideoTaps else { return }
            Task { await YouTubeWebSession.shared.readActiveChannel(in: webView) }
        }

        // Account links can request a new window. A representable has no browser window to
        // create, so load that request in the visible web view instead of leaving it blank.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        /// The belt to the script's braces: a watch link that does become a real navigation —
        /// a long-press "open", a redirect — is turned into the app's player just the same.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            // Exactly the protocol's type: a handler typed any other way only *nearly* matches the
            // optional requirement, and WebKit never calls the method at all.
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard interceptsVideoTaps,
                  navigationAction.navigationType == .linkActivated,
                  let url = navigationAction.request.url,
                  let videoId = YouTubeWebSession.videoId(in: url) else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            handOff(videoId)
        }
    }
}

// The page above is the whole of it; all either platform adds is the protocol it is handed to
// SwiftUI through.
#if os(macOS)
extension YouTubeWebPage: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}
#else
extension YouTubeWebPage: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        makeWebView(coordinator: context.coordinator)
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
#endif
