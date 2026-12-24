# Development notes

What the code doesn't tell you: conventions, decisions, and what can only be checked on a device.
Setup is in the [README](README.md).

## Files

- The app's sources sit in one folder per area (`Playback`, `Downloads`, `Library`, `Sync`…), each
  with its services, view models and views; `Common` is for what several areas use. What the build
  settings name (Info.plists, entitlements) and the resources stay at the root.
- Every folder is synchronized with Xcode: a file added to one is in its target, and the project
  file doesn't change. It lists only the exceptions: Info.plists, the icon the Watch app borrows
  from the app, and folders copied whole (`Fixtures`, the extension's `_locales` and `icons`).

## iOS and macOS in one target

- Native SwiftUI on both (`SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx"`, `SDKROOT = auto`),
  not Catalyst.
- `Platform.swift` names what the two platforms spell differently (`PlatformImage`, the key window,
  colours, modifiers only one of them has). Use those names; keep an `#if os(macOS)` for a real
  difference (a phone turns on its side, a Mac app is never suspended), in the file that cares,
  with a comment.
- Settings is the same panes on both (`SettingsPane`); only the shell differs.
- The Mac build is sandboxed. That gives it a keychain access group of its own: tokens go to the
  data-protection keychain, not the login keychain, which would ask for the password.
- Every target uses the Swift 6 language mode.

## Signing

Before every build, both schemes run `scripts/detect-signing.sh`, which writes whether the team is
free to `Config/Detected.xcconfig`; `Config/Signing.xcconfig` then picks the entitlements
(`*-PersonalTeam`, `*-iCloud`, or the full iOS file with CarPlay). A runner has no Xcode preferences
to read, so there the answer is yes — Xcode Cloud runs the same script from
`BetterYouTube/ci_scripts/ci_pre_xcodebuild.sh`, and what a runner signs comes from an App Store Connect record,
a paid team — and `BY_SIGNING_ICLOUD=NO` in a workflow's environment turns it off for a build that
must not have iCloud. `ci_post_xcodebuild.sh`, next to it, refuses a TestFlight build that came back
without the container, without push for production, or signed for development. The Watch app and the tests follow `BY_BUNDLE_ID`;
on devices the iPhone and the Watch ship under the App Store record's identifier instead
(`BY_DEVICE_BUNDLE_ID`), and the Watch app's `WKCompanionAppBundleIdentifier` follows it, so the two
always agree. The CloudKit container is one for every platform — `BY_CLOUDKIT_CONTAINER`, which
follows that record's identifier too — so the Mac's App ID, and its Developer ID profile when the
Mac ships that way, has to be associated with the same container to be signed for it. At launch the
app hides iCloud sync when the build it runs can't use it: CloudKit stops the app at launch over a
container the build wasn't signed for. The Mac reads its code signature; an iPhone reads the
`BYICloudEntitled` flag its Info.plist was built with, written from the same setting that picks the
entitlements, and its provisioning profile when the build carries one — the stricter of the two
wins.

The entitlements use the development APNs environment: check the archive's distribution profile.
Every Mac variant keeps the App Sandbox entitlements.

## Mac updates

- Sparkle 2, through Swift Package Manager, linked for macOS only
  (`platformFilters = (macos, )` on the framework build file in the app target). One target builds
  both platforms and Sparkle has no iOS slice: without that filter its product is built for the
  simulator and the iOS build fails.
- The feed is `docs/appcast.xml`, served by GitHub Pages. `SUFeedURL` and `SUPublicEDKey` sit in
  `Info-macOS.plist`; the private key is in the login keychain (Sparkle's `generate_keys`), backed
  up outside the repo. Lose it and installed copies stop receiving updates.
- The Mac app is sandboxed. `SUEnableInstallerLauncherService` and the two `…-spks` / `…-spki`
  mach-lookup exceptions are what let Sparkle's Installer service replace the bundle.
- `scripts/build-macos.sh --version 1.6 --build 58` builds, signs, notarizes (with the ticket
  stapled) and signs `Better.YouTube-macOS.zip` with the EdDSA key; it publishes nothing, the Release
  workflow does. Notarization needs a Developer ID Application identity, the only signature Apple
  notarizes, and an App Store Connect key (`BY_ASC_*`) or a `betteryoutube-notary` notarytool
  profile; `--no-notarize` skips it. `scripts/appcast.py` writes the feed entry.
- Sparkle checks the new version against the **installed** app's designated requirement, so every
  release must carry the same certificate. The script uses the project team's Developer ID identity
  (`BY_MAC_SIGN_IDENTITY` overrides), which has to be in the profile, and refuses an ad-hoc signature. v1.3 was ad-hoc signed: the first Sparkle release has to be installed by hand once.
- The app embeds a Developer ID profile, which iCloud, push and the data-protection keychain (the
  Google sign-in, `Keychain.swift`) all need. `scripts/mac-profile.py` picks it, fills in the
  project's entitlements, and stops the release before the build when a right is missing: macOS
  refuses to launch an app signed for more than its profile allows. The profile comes from
  `BY_MAC_PROFILE`, `BY_MAC_PROFILE_PATH`, or the ones Xcode keeps on the Mac.
- Xcode makes that profile (*Mac Team Direct Provisioning Profile*) when it exports a Mac archive
  with *Direct Distribution*. Export once more after a change of certificate or of iCloud
  container, then update the secret: the profile lists both.
- Nested code is signed piece by piece, never with `--deep`: Sparkle's services as its sandboxing
  guide says, the Safari extension with its own entitlements, then the app.
- GitHub Pages doesn't build for a push made with `GITHUB_TOKEN`: `scripts/commit-to-main.sh` asks
  for the build after publishing either feed.

## AltStore PAL

- The iPhone and iPad app is published through [AltStore PAL](https://faq.altstore.io/developers/distribute-with-altstore-pal),
  the alternative marketplace Apple allows in the EU (Japan and Brazil too): the App Store is
  not involved, but Apple still notarizes every build, and AltStore still reviews it against its
  own guidelines. The Mac keeps its Sparkle releases.
- The route: the app is uploaded to App Store Connect, notarized, and App Store Connect turns it
  into an **Alternative Distribution Package (ADP)** — a folder with `manifest.json`, `signature`
  and `variant/<uuid>.ipa`. AltStore's REST API hands that package over once its marketplace
  notification arrives. Its files are uploaded to the same GitHub release as the Mac build, and
  the source lists them through `assetURLs`, because a release flattens the folder.
- The source is `docs/altstore-source.json`, served at
  `https://atomtoto.github.io/Better-YouTube/altstore-source.json`; users add it once in AltStore
  PAL → Sources. `scripts/publish-altstore.sh` writes it and `scripts/check-altstore-source.py`
  checks it (in `scripts/check-all.sh` too).
- **Entitlements and usage descriptions must match the IPA exactly**, or AltStore refuses to
  install. `scripts/altstore-entry.py` reads both from the notarized IPA, out of its code signature
  (no `codesign`, so it runs on Linux), minus the three keys every signature carries
  (`application-identifier`, the team identifier, `get-task-allow`). Enabling CarPlay adds two
  entitlements: the next version lists them by itself.
- One-time setup, outside the repo:
  1. An App Store Connect record for `atomtoto.BetterYouTube` (the device identifier), with iCloud
     and push on its App ID and the CloudKit schema deployed to production.
  2. Register the Developer ID with AltStore (`POST https://api.altstore.io/register`) and paste
     the token into App Store Connect → Users and Access → Integrations → Marketplace, with this
     app selected and notifications on.
- `scripts/capture-altstore-screenshots.sh` re-captures the store screenshots from the demo
  (English, no account) on a shut-down iPhone Pro Max and 13-inch iPad Pro, one at a time, and
  writes their sizes back into the source. Only what the app opens by itself can be captured —
  Home and Library: a `betteryoutube://` link waits for a tap on the system's "Open" alert, which
  no command line can give it. `docs/altstore-icon.png` is the app icon at 1024.
- AltStore's guidelines require the rights to the app's name and content; the app is unofficial
  and says so in its description.

## Releases

Xcode Cloud builds, signs and uploads the iPhone app; GitHub picks the version, starts Xcode Cloud,
builds the Mac app and does the rest through the App Store Connect API (`scripts/asc.py`). The tags
decide the version: CI stamps it on every build, and the one in the project file only shows in builds
made by hand. Xcode Cloud only runs `ci_scripts/` from next to the Xcode project
(`BetterYouTube/ci_scripts`): anywhere else the scripts are silently skipped, the build keeps the
project's version, and Apple refuses it once that version has been accepted.

- **TestFlight** (internal testers): Actions → TestFlight → Run workflow, from `main` or another
  branch (`gh workflow run testflight.yml`). The build carries the version `main` is heading for,
  the last tag with minor + 1 (`scripts/next-version.sh`): Apple takes no new build for a version
  it accepted. What to Test lists the commits since the last release, unless you write it.
- **Release**: Actions → Release → Run workflow, from `main`, with *minor* (default), *patch* or
  *major* (`scripts/release.sh [patch|major]` from a terminal). `release.yml`:
  1. `prepare` checks the secrets, App Store Connect and Xcode Cloud, runs the portable checks,
     picks the version and writes the notes: the optional text, then the commits since the last tag.
  2. `xcode-cloud` pushes a temporary tag, `ci/v1.6/<run>`, which starts the Xcode Cloud workflow,
     waits for the build and deletes the tag. The build is in App Store Connect, and its number is
     the Mac's build number too.
  3. `ad-hoc` downloads the build's Ad Hoc export from Xcode Cloud. `testflight` hands the build to
     the internal testers and makes it the iOS version to submit for notarization: it renames the
     version never submitted, or creates one with the *Notarization* review type. `mac`, on
     GitHub's `xcode-27` image, runs `scripts/build-macos.sh`.
  4. `publish` tags the built commit `v1.6`, publishes the release with `Better.YouTube.ipa` and
     `Better.YouTube-macOS.zip`, then adds the appcast entry on `main`.

  Nothing is tagged or published before `publish`, so a failed run leaves nothing behind:
  *Re-run failed jobs* picks up where it stopped (re-running `xcode-cloud` makes a new build), and
  a new run releases the same version. `testflight` doesn't hold the release back; re-run it alone
  if it failed.
- **AltStore PAL**: in App Store Connect, open the iOS version the release prepared, check What's
  New and submit it. `altstore.yml` checks every hour: once Apple has accepted it, it fetches the
  package (ADP) from AltStore, attaches its files to the release and lists the version in the
  source with the release's notes (edit them on GitHub before Apple answers). Run it by hand to skip
  the wait, or with the package ID from App Store Connect → Distribution → History if the lookup
  can't find it.
- Build numbers are Xcode Cloud's, which App Store Connect and TestFlight show; `ci_post_clone.sh`
  stamps them with the version the `ci/` tag names. `ITSAppUsesNonExemptEncryption` in `Info.plist`
  answers export compliance, so internal testers get every processed build with nothing to click.

**One-time setup**

- Xcode Cloud (Xcode → Report navigator → Cloud → Manage Workflows), one workflow on this
  repository:
  - *Start Conditions*: only *Tag Changes*, for custom tags beginning with `ci/`. Started by GitHub
    alone, it spends the included compute hours on these builds only. Delete or disable any other
    workflow that builds by itself.
  - *Actions*: *Archive - iOS* of the `BetterYouTube` scheme, deployment preparation *TestFlight and
    App Store*, which notarization needs. No post-action: GitHub hands the build to the testers.
  - If App Store Connect already has a build numbered past Xcode Cloud's next one, raise it in App
    Store Connect → Xcode Cloud → Settings → Build Number; the checks say so.
- TestFlight: an internal group you are in. Builds go to every internal group, or to those the
  repository variable `BY_TESTFLIGHT_GROUPS` names, comma-separated.
- The Ad Hoc IPA installs on the devices registered in the developer account (developer.apple.com
  → Devices); without one, Xcode Cloud makes no Ad Hoc export.
- GitHub, *Settings → Secrets and variables → Actions* (`gh secret set <name>`):
  1. `BY_ASC_KEY_ID`, `BY_ASC_ISSUER`, `BY_ASC_KEY_P8` — an App Store Connect team key, App Manager
     or Admin (`gh secret set BY_ASC_KEY_P8 < AuthKey_<id>.p8`). It follows Xcode Cloud, hands
     builds to TestFlight, prepares the notarization version, notarizes the Mac app and finds the
     notarized package.
  2. `BY_MAC_CERT_P12` — the Developer ID Application certificate **with its private key**, as a
     base64'd .p12 (`base64 -i DeveloperIDApplication.p12 | pbcopy`), and `BY_MAC_CERT_PASSWORD`.
     The same certificate at every release: Sparkle checks a new version against the installed
     app's designated requirement.
  3. `BY_MAC_PROFILE` — the Developer ID profile, base64'd (Mac updates, above, says how to get it):
     `base64 -i <profile>.provisionprofile | gh secret set BY_MAC_PROFILE`.
  4. `BY_SPARKLE_PRIVATE_KEY` — Sparkle's EdDSA private key (`generate_keys -x sparkle.key`). Lose
     it and installed copies stop receiving updates; `generate_keys -p` prints the public half
     `Info-macOS.plist` carries as `SUPublicEDKey`.
  5. The variable `BY_DEVELOPMENT_TEAM`: the team ID a runner has no `Config/Local.xcconfig` for.
- Each run checks the secrets, the key and the Xcode Cloud workflow before Xcode Cloud starts.

## iCloud sync

- `CKSyncEngine`, custom zone **`BetterYouTubeLibrary`** in the private database. Record type
  **`LibraryEntry`**: `schemaVersion` (Int64, `1`) and `payload` (a JSON-encoded entry).
  Deterministic record IDs; a removal keeps a tombstone so a device coming back online doesn't
  resurrect it.
- Synced: favorites, the app's Watch Later, history, playback positions, mini player style and
  size. The latest playback checkpoint wins, backward seeks included. Everything else stays on the
  device: downloads, credentials, sessions, recent searches, quota, notifications.
- The Watch never talks to CloudKit; it gets the library from its iPhone through Watch Connectivity.
- Development saves create the schema; deploy it to production before TestFlight or the App Store.

**To check on two signed devices** (same Apple Account): additions and removals both ways, history
clearing, resume positions (pause on one, open on the other; backward seek; finishing; streaming vs
downloaded copy), changes made offline then reconnected, Sync Now, iCloud sign-out, turning sync
off, *Reset App* on one device (the other and the cloud keep the library), and the paired Watch.

## CarPlay

- `CarPlaySceneDelegate` is declared in the scene manifest, with `carplay-audio` and `carplay-video`
  entitlements. Apple must grant them for the app ID; regenerate the profile afterwards.
- On iOS 27, cars that advertise video get it through `CPPlaybackConfiguration`, with an H.264/AAC
  stream or AAC audio as a fallback. The app doesn't guess whether the car is parked: CarPlay decides.
- Connecting hands online playback to the native player; disconnecting keeps it going.

**To test**: CarPlay Simulator in Device Hub for the interface, the one in *Additional Tools for
Xcode* for video. Check the four tabs, an empty library, Now Playing and Up Next, seeking, queue
advance, unavailable streams, offline downloads, video-capable and audio-only cars, video
disallowed then allowed again, connecting while playing and while paused. Then in a real car with
a provisioned iPhone (lock, interruptions, reconnection).

## Downloads

- [YouTubeKit](https://github.com/alexeichhorn/YouTubeKit) is pinned at **0.4.12** and always called
  with `methods: [.local]`: its remote fallback is never used. A local failure never falls back to
  the server either. Bump it whenever downloads stop resolving: extraction breaks with YouTube's
  player, and the fix lands in this library first. 0.4.12 brings the 8-digit signature timestamp,
  the `tv-player-ias` variant and the embed fallback; 0.4.11 brings `waitUntilAvailable()`, which
  `LocalDownloadResolver` awaits before it asks for a byte, since a preroll ad makes a stream URL
  answer 403 for the rest of its life.
- Media is fetched in 4 MiB ranges (YouTube refuses unbounded requests) in a background
  `URLSession`, two videos at a time. Each stage and byte offset is saved in the manifest, so
  transfers survive a relaunch. Tracks are joined with AVFoundation, without re-encoding.
- Extraction and assembly run in the app: they pause if iOS takes the background time away.
- **Server mode**: an address with `{id}`, `{videoId}` or `{url}` is fetched directly; anything else
  gets a `POST` of `{"url", "videoId", "quality", "maxHeight"}`, and the reply is read generously
  (`url`, `downloadUrl`, `link`, `urls`, `formats`…). Separate streams are refused. A token with its
  own scheme is sent as is; a bare one as `Bearer`.
- Setup links (`betteryoutube://`) are never applied without confirmation, and a shared QR code
  leaves the token out unless asked.

**Live download test** (off by default), from the macOS test command:

```sh
TEST_RUNNER_BETTERYOUTUBE_LIVE_DOWNLOAD=1 xcodebuild test … -only-testing:BetterYouTubeTests/LiveLocalDownloadTests
```

Keep the sandbox entitlements for it (don't pass `CODE_SIGN_ENTITLEMENTS=""`), or the system
download service fails with "Cannot create file". `TEST_RUNNER_BETTERYOUTUBE_LIVE_VIDEO` picks
another video. Background scheduling on a real iPhone is still unvalidated.

## youtube.com session

- Its cookies stay in a WebKit data store of its own: never read into Swift, logged or sent
  elsewhere. Watch Later and the home feed go through YouTube's internal website endpoints, inside
  that WebKit context.
- The home feed only takes the **order** of the `watch?v=` links from the page; everything shown
  comes from the Data API (about one unit a refresh).
- Ads are skipped by their custom element names (`ytm-promoted-video-renderer`,
  `ytd-ad-slot-renderer`), which last, unlike the minified class names.
- The user-agent is overridden because Google refuses a sign-in from `WKWebView`'s. WebAuthn is
  removed from the page so Google doesn't offer a passkey that can't complete.
- The bell settings aren't in the Data API. *Import YouTube's Notifications* reads the account's
  notification inbox instead; otherwise the app polls (at most every 30 minutes).

## Quota

Google allows 100 searches a day, further pages included, and 10,000 units for everything else:

| Call | Units |
| --- | --- |
| `videos.list`, `channels.list`, `playlistItems.list`, `subscriptions.list`, `commentThreads.list`, `videos.getRating` | 1 |
| `playlists.insert`, `playlistItems.insert`, `playlistItems.delete`, `videos.rate` | 50 |

Channel uploads come from the uploads playlist (1 unit), never a search; search results are filled
in with one batched `videos.list` and one `channels.list`. No endpoint reports what is left, so
`QuotaTracker` counts each call itself: it only sees this device, and resets at midnight Pacific.

## Apple Watch

The Watch can't stream: watchOS has no WebKit for the embed. *Download to Watch* asks the reachable
iPhone to resolve an M4A track, then the Watch fetches it in ranges over its own network;
*Transfer from iPhone* moves an existing MP4. Search uses the API key sent by the iPhone (an
OAuth-only setup has none). To check on a paired watch: transfers and background audio routing.

## Localization

Strings live in `Localizable.xcstrings`, `InfoPlist.xcstrings`, `AppShortcuts.xcstrings` (Siri
phrases) and the Watch's `Localizable.xcstrings`. French uses the informal *tu*. Write new text as
a literal in `Text`, `Label`, `Button`…, or `String(localized:)`. The test action is pinned to
English.

## Safari extension

- The manifest must carry numeric `icons` or App Store validation rejects the bundle. They are the
  app icon: `swift scripts/make-extension-icons.swift <built BetterYouTube.app>` renders 48, 96,
  128, 256 and 512 into `YouTubeLinksExtension/Resources/icons`. Rerun it when the icon changes.

## Checks

Run `scripts/check-all.sh` on a Mac before pushing to `main`. It runs Swift tests and Xcode's
French localization export sequentially after the portable extension and resolver tests.
GitHub Actions runs the portable checks on Linux for pushes and pull requests to `main`.

The previous hosted macOS workflow was removed after its Swift compiler crashed on
`HomeView.swift`; the hosted images now carry the Xcode 27 that `release.yml` builds with, but
Swift compilation, tests and localization checks still run locally before a push.

## License

MIT, in [`LICENSE`](LICENSE) — the app, the Safari extension, the resolver and the site in `docs/`.

The same notice opens `ThirdPartyNotices.txt`, and that is not duplication for its own sake: MIT
asks for the notice to travel with the copies people install, and *Settings → About → Open Source
Licenses* reads that file, so it is the only license text a Mac or an iPhone build actually
carries. Change the year or the holder in one, change it in the other.
