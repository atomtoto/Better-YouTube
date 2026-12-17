# Development notes

What the code doesn't tell you: conventions, decisions, and what can only be checked on a device.
Setup is in the [README](README.md).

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
`ci_scripts/ci_pre_xcodebuild.sh`, and what a runner signs comes from an App Store Connect record,
a paid team — and `BY_SIGNING_ICLOUD=NO` in a workflow's environment turns it off for a build that
must not have iCloud. `scripts/archive-ios.sh` asks for it outright (`BY_ICLOUD=YES`), and refuses
an export that came back without the container. The Watch app and the tests follow `BY_BUNDLE_ID`;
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
- `scripts/release-macos.sh <version>` builds, signs, uploads `Better.YouTube-macOS.zip` to the
  release, signs the archive with the EdDSA key, then adds the item to the appcast and pushes it.
  `--dry-run` stops before anything is published.
- Notarization runs when the identity is a Developer ID Application, the only signature Apple
  notarizes: `notarytool` submits, `stapler` attaches the ticket, and the archive Sparkle signs is
  made again afterwards so it carries it. Credentials live in the `betteryoutube-notary` keychain
  profile (`BY_NOTARY_PROFILE` renames it), stored once with `xcrun notarytool store-credentials …`
  — the script prints the command when it finds none. `--no-notarize` skips the step.
- Sparkle checks the new version against the **installed** app's designated requirement, so every
  release must carry the same certificate. The script uses the project team's Developer ID, Apple
  Distribution or Apple Development identity (`BY_MAC_SIGN_IDENTITY` overrides) and refuses an ad-hoc
  signature. v1.3 was ad-hoc signed: the first Sparkle release has to be installed by hand once.
- Releases build with `BY_ICLOUD=NO`. Hand signing has no provisioning profile, so iCloud and push
  have no entitlements to go with them; the app reads what it was signed with and hides iCloud sync.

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
  PAL → Sources. `scripts/release-altstore.sh` writes it and `scripts/check-altstore-source.py`
  checks it (in `scripts/check-all.sh` too).
- **Entitlements and usage descriptions must match the IPA exactly**, or AltStore refuses to
  install. Both are read from the notarized IPA rather than written by hand, minus the three keys
  every signature carries (`application-identifier`, the team identifier, `get-task-allow`).
  Enabling CarPlay adds its two entitlements and regenerates the profile: publish again after it.
- One-time setup, all outside the repo:
  1. An App Store Connect record for `atomtoto.BetterYouTube` (the device identifier), with iCloud
     and push on its App ID, the CloudKit schema deployed to production, and **Review Type** set to
     *Notarization* under App Review.
  2. Register the Developer ID with AltStore (`POST https://api.altstore.io/register`) and paste
     the token into App Store Connect → Users and Access → Integrations → Marketplace, with this
     app selected and notifications on.
  3. An App Store Connect API key, in `BY_ASC_KEY_ID` and `BY_ASC_ISSUER` for the upload.
- Releases: `scripts/release-altstore.sh <version>` archives and uploads; once Apple has
  notarized it, `scripts/release-altstore.sh <version> --adp-id <ADP ID>` hosts the package and
  commits the new source. The build number must be new for every upload Apple receives, and this
  path uploads the project's own `CURRENT_PROJECT_VERSION`: bump it before a second upload of the
  same version. The tagged release needs none of that — the workflow stamps a timestamp.
- `scripts/capture-altstore-screenshots.sh` re-captures the store screenshots from the demo
  (English, no account) on a shut-down iPhone Pro Max and 13-inch iPad Pro, one at a time, and
  writes their sizes back into the source. Only what the app opens by itself can be captured —
  Home and Library: a `betteryoutube://` link waits for a tap on the system's "Open" alert, which
  no command line can give it. `docs/altstore-icon.png` is the app icon at 1024.
- AltStore's guidelines require the rights to the app's name and content; the app is unofficial
  and says so in its description.

## Releases

- `scripts/release.sh 1.6` is the whole release: it settles the project's version, commits it,
  tags that commit `v1.6`, pushes both, and follows the workflow. It refuses a dirty tree, a `main`
  that is not what `origin` has, a tag that exists already, and a last `Checks` run that did not
  pass.
- The tag is the version. `verify` reads `1.6` out of `v1.6` and stamps `CURRENT_PROJECT_VERSION`
  as a UTC timestamp shared by both platforms; what `release.sh` commits is only what a local build
  reports. Nothing is bumped to release, and a failed release is published again by re-running the
  workflow (its *Re-run failed jobs*, or `gh workflow run release.yml -f version=1.6`), which
  stamps a build number Apple has not seen.
- `.github/workflows/release.yml`, in three jobs:
  1. `verify`, on a hosted Ubuntu runner: `scripts/verify-release.sh` refuses a version that is not
     a dotted number, a tag that is not the tip of `main` (the Mac half commits the appcast entry
     on `main`), a release that exists, or a version already in the appcast — in seconds, rather
     than after an archive.
  2. `macos` — `scripts/release-macos.sh 1.6` builds, signs, notarizes, creates the GitHub release
     and uploads `Better.YouTube-macOS.zip`, then commits and pushes the appcast entry.
  3. `ios` — `scripts/archive-ios.sh --version 1.6 --build <timestamp>` archives and exports
     `Better.YouTube-1.6.ipa`, uploads it to App Store Connect with `altool`, and attaches the same
     file to that release. The build then appears in TestFlight on its own.
  The last two each take a GitHub-hosted `xcode-27` runner of their own (macOS 27 with Xcode 27.3,
  free on a public repository) and neither waits for the other: a Mac failure must not lose a build
  Apple already has. Nothing here needs a Mac of yours switched on.
- TestFlight here means **internal testers**: the App Store Connect users with access to the app
  (100 at most) receive every processed build, with no Beta App Review and no public link.
  `ITSAppUsesNonExemptEncryption` in `Info.plist` already answers export compliance, so nothing is
  left to click after the upload.
- The build the workflow uploads is also the one Apple notarizes for AltStore PAL: don't run
  `scripts/release-altstore.sh 1.5` afterwards — it archives with the project's own build number
  and would upload a second build of 1.5, where the package AltStore hands out has to be the one
  TestFlight received. Submit the version for notarization, then run
  `scripts/release-altstore.sh 1.5 --adp-id <ADP ID>`, which only hosts the package and rewrites
  the source.
- A version is published once, a run is not: `verify` refuses a version that is already out, so a
  second tag is never the answer to a failure. Re-running the workflow publishes the same version
  with a build number Apple has not seen; only a change in what the app ships asks for a new
  version.
- One-time setup, all outside the repo, as repository secrets (`gh secret set <name>`, or
  *Settings → Secrets and variables → Actions*):
  1. `BY_MAC_CERT_P12` — the Developer ID Application certificate **with its private key**, as a
     .p12, base64'd (`base64 -i DeveloperIDApplication.p12 | pbcopy`), and `BY_MAC_CERT_PASSWORD`
     to unlock it. The same certificate at every release: Sparkle checks a new version against the
     installed app's designated requirement.
  2. `BY_SPARKLE_PRIVATE_KEY` — Sparkle's EdDSA private key: `generate_keys -x sparkle.key` writes
     that file, and `sign_update --ed-key-file` reads it, so no keychain is needed. Lose it and
     installed copies stop receiving updates; `generate_keys -p` prints the public half
     `Info-macOS.plist` carries as `SUPublicEDKey`.
  3. `BY_ASC_KEY_ID`, `BY_ASC_ISSUER` and `BY_ASC_KEY_P8` — one App Store Connect key with the
     *App Manager* role (`gh secret set BY_ASC_KEY_P8 < AuthKey_<id>.p8`). It authenticates the
     iOS archive's automatic signing, uploads the IPA, and notarizes the Mac app: no `notarytool`
     profile to store anywhere.
  4. The variable `BY_DEVELOPMENT_TEAM` (*Settings → Secrets and variables → Actions → Variables*):
     the team ID a developer's `Config/Local.xcconfig` holds, which a runner has no file for.
- A Mac of your own still releases, either by hand (`scripts/release-macos.sh 1.6` after
  `scripts/archive-ios.sh`) or as the runner: `runs-on: xcode-27` becomes
  `[self-hosted, macOS, betteryoutube]`, and that Mac's login keychain supplies the certificate,
  Sparkle's key and the notarization profile instead of the secrets above. Both scripts take
  either arrangement.
- `release.yml` only runs on tags, which take write access to push; no other workflow belongs on a
  self-hosted runner of a public repository, where pull requests from forks would run.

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

| Call | Units |
| --- | --- |
| `search.list` | 100 |
| `videos.list`, `channels.list`, `playlistItems.list`, `subscriptions.list`, `commentThreads.list`, `videos.getRating` | 1 |
| `playlists.insert`, `playlistItems.insert`, `playlistItems.delete`, `videos.rate` | 50 |

Channel uploads come from the uploads playlist (1 unit), never a search (100); search results are
filled in with one batched `videos.list`. No endpoint reports what is left, so `QuotaTracker`
prices each call itself: it only sees this device, and resets at midnight Pacific.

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
