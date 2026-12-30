# Zimmer for iOS

The iPhone app for Zimmer: the sessions that need you, on your phone. User-facing prose is
[docs: The iOS app](https://docs.zimmer.tadasant.com/extend/ios-app/). This file is the
engineering design doc — read it before changing anything here.

It is set up **the same way as the Motet iOS app** (`tadasant/motet`, `ios/`), deliberately, so
one set of habits covers both. Where this file says "as Motet does", the Motet file of the same
name is the precedent.

## Layout

```
ios/
  Package.swift              SwiftPM: ZimmerKit + ZimmerPlatform libraries + ZimmerKitTests
  Sources/ZimmerKit/         Foundation-only logic. Builds and tests on Linux
    Auth/                    OAuth sign-in (PKCE, a pure-Swift SHA-256), token lifecycle
    Configuration/           BuildEnvironment, ServerURL
    Networking/              HTTPTransport, ZimmerHTTPClient, EdgeCredential, ZimmerError
    Model/                   SessionSummary, SessionStatus, SessionFilter
    Support/                 FakeZimmerAPI (unit tests and the app's debug fixture)
  Sources/ZimmerPlatform/    Apple-only adapters (Keychain), each behind #if canImport
  Tests/ZimmerKitTests/      XCTest, run on Linux and macOS
  App/Zimmer.xcodeproj/      hand-written project: 2 targets, 3 configurations, 3 shared schemes
  App/Zimmer/                SwiftUI app, Info.plist, privacy manifest, assets
  App/ZimmerUITests/         XCUITest, one flow
  bin/                       build-app, ci-swift, install-swift-toolchain, testflight, ui-test
  tools/                     app_store_connect.py (stdlib Python) and its tests
```

- **Logic lives in `ZimmerKit`, which imports only Foundation**, so every rule that could be wrong
  — the sign-in callback checks, refresh-once under concurrency, telling an edge refusal from a
  Zimmer 401, list ordering — is tested on the self-hosted Linux runners with no Mac and no
  Apple account. `App/` holds screens and wiring only.
- **Swift 6 language mode**: strict concurrency is the static gate. There is no SwiftLint or
  swift-format, as in Motet. Stateful services are actors (`AuthSession`, `FakeZimmerAPI`);
  screen state is one `@MainActor` `AppModel: ObservableObject`; `AppEnvironment.shared` is the
  composition root, a singleton because the app delegate and (later) the CarPlay scene cannot
  receive SwiftUI environment objects.
- **No dependencies.** No CocoaPods, no remote SwiftPM package, no fastlane, no xcodegen. The
  project is hand-written and uses Xcode 16's folder-synchronised groups, so adding a Swift file
  under `App/Zimmer/` needs no project edit. Its header comment has the two-minute recovery if
  Xcode ever refuses it.
- **No generated API client.** Motet generates one from `openapi.yaml`; Zimmer publishes no
  OpenAPI document, so the few responses the app reads are hand-written `Codable` types. Every
  field beyond `id` and `status` is optional and unknown statuses decode as `.unknown`, because
  TestFlight ships minutes after a merge and the server may be older or newer than the app.

## How it looks

Every colour, radius, type role and shared component is in `App/Zimmer/Support/Theme.swift`.
Screens take their colours from it, and the only ones they name directly are white and clear. It is shaped like Motet's `Theme`: a ground, a surface, ink at
three strengths, hairlines instead of shadows, small uppercase tracked labels, and digits that do
not jitter. The colours come from the Zimmer web UI instead of Motet's:

- **Light** is the web UI's own Tailwind palette: gray-50 page, white cards, gray-200 rules,
  gray-900 ink, indigo-600 accent (also `AccentColor` in the asset catalog). Filled buttons and
  chips keep the accent at indigo-500 or deeper in dark mode, so white stays legible on them.
- **Dark** is drawn on the PWA manifest's navy (`#000e2b` ground, `#031942` cards), because the
  web UI has no dark mode to copy.
- **Status colours** are `SessionsHelper#status_badge_classes`: the `bg-*-100 text-*-800` pastel
  in light, and the same hue on a deep wash in dark.
- **The mark's gold** is a signature used sparingly: the primary button's foot, the ring round the
  mark on sign-in, empty-state rings, the status summary's edge, and the build
  strip. It is never used for text.

The Quick Router is placed as the web UI places it: a bar pinned to the foot of the Sessions
screen, and a round button in the bottom-right corner of every other screen (`quickRouterCorner()`),
which opens the sheet. While the bar has the keyboard an X stands on its left, across the field
from send, and empties it as the search box's Cancel does. The button carries the app's one shadow — a thing floating over content
needs the lift, as Motet's play button does.
[`PARITY_AUDIT.md`](PARITY_AUDIT.md) is the running comparison against the web UI and against
Motet, grouped into the slices that land it.

The system font is kept, as the web UI's `font-sans` is on a phone, and the bars keep the system
material. The app stays native in the places where iOS's own chrome is the familiar thing.
Rows on the board share one surface with hairlines between them rather than a card each, and
ages are compact (`Format.age`: "41m", "3h"), so a screen shows roughly half again as many
sessions as a card per row did.
`ui-test` photographs the main screens in both appearances.

## Actions show at the tap

Every write a person makes shows on the screen before the server has answered, and the server's
own answer replaces the guess — or, on a refusal, the screen puts back what it showed and says
why. The rules live in ZimmerKit, where they are tested on Linux; the screens only apply them:

- **`SessionSummary.expect…`** (`Model/ExpectedChanges.swift`) is the row as each action is
  expected to leave it: snoozed, trashed, restored, restarted, paused, renamed, promoted. The
  board's `AppModel.perform(_:on:optimistic:)` and the page's `SessionDetailModel.apply(_:optimistic:)`
  show that copy at the tap and keep the row as it was for the rollback.
- **`PendingBoardChanges`** is the set of row actions still out. `AppModel.refresh` lays it over
  every read of the list, so a read that was answered from before the action cannot put a
  trashed row back; `BoardFreshness.noteLocalChange()` is called at the tap and again at the
  answer. A newer action on the same row takes over from an older one.
- **`BoardView.sections(_:order:)`** shows a drag where it left the rows (`AppModel.localOrder`)
  until the read after the server has worked out the precedence.
- **`OutgoingMessages`** is what the composer sent and the server has not shown back: drawn
  under the conversation as *Sending…*, *Sent* or *Queued*, taken down once the transcript or the
  queue has the message (by position and words, and by each message in a row that holds several; a delivered message the transcript never shows
  settles after two minutes). A refused one stays as *Not sent* with *Try again* and *Edit*.
- **`AppModel.startSession`** opens a session's page before the server has answered with its id:
  the navigation path holds a negative placeholder, `pendingStarts` holds the words and the
  state, and `SessionDetailModel.adopt` takes the real id when it comes. The Quick Router, the
  new-session form and *Fork from Here* all go through it. The page keeps the placeholder as its
  path element (`openedAs`) after adopting, so "the page in front" compares against that.
- The page's polls stand aside while an action is out (`actionsInFlight`), as they already did
  behind a local edit (`revision`).

The fixture has two knobs for seeing this: `-ZimmerFixtureRefuse trash,follow_up,…` (the names in
`FakeZimmerAPI.refusableWrites`, every write the fixture takes) refuses those writes, and
`-ZimmerFixtureHold trash,… -ZimmerFixtureHoldIn <directory>` (the same names, or `open_session`)
leaves them unanswered until `<directory>/<name>.answer` exists (`FixtureHold`; by hand, `touch` it).
`OptimisticActionsUITests` drives both. A UI test of what the app shows before the server answers
holds the answer this way rather than timing it: queries on a loaded runner take seconds, so a test
that has to finish looking before a delay runs out loses that race with the app behaving perfectly.

The session page's composer is the same idea on the read side: it is on screen from the first
frame, before the session or its conversation has been read, so a person who knows what to say
types while the page loads (`SessionDetail.showsComposer`). It comes off only once the read says
the session takes no follow-up, or if that first read fails; Send waits for that read (`SessionDetail.canSend`). The draft is
kept per session either way, so text typed into a session that turns out to be archived is still
there if it is unarchived. `-ZimmerFixtureHold open_session -ZimmerFixtureHoldIn <directory>` holds opening a session, and
`SessionActionsUITests.test_the_composer_takes_typing_before_the_session_has_loaded` types through it.

## Running the checks

Every check is a script; every CI step is one line that calls it. Each script **skips** on a
machine without its toolchain and **fails** when `CI` is set, so a green run that compiled
nothing is impossible.

| Script | Does | Needs |
| --- | --- | --- |
| `ios/bin/ci-swift` | `swift build && swift test` on the package | Swift (Linux or Mac) |
| `ios/bin/install-swift-toolchain [dir]` | Swift 6.2 for Linux into `dir` (default `~/.zimmer-ios/swift`), once; prints the shim path | Linux |
| `ios/bin/build-app [--configuration …] [--api-base-url https://…]` | Simulator build, unsigned | Xcode |
| `ios/bin/testflight check` | Ad hoc signed Release archive + assertions on the archived app (including the iOS SDK it was built with and a purpose string for every protected API its binaries reference), its signed entitlements, and the entitlements guard | Xcode |
| `ios/bin/testflight upload` | The same archive, signed at export, uploaded, processing awaited | Xcode + ASC key |
| `ios/bin/ui-test [--configuration Debug\|Staging] [--api-base-url …] [--artifacts dir]` | Runs `ZimmerUITests` on a simulator it picks by `simctl` JSON (an iPhone that is not the Duo, on the newest runtime no newer than the selected SDK), sets its *Paste from Other Apps* to Allow for Zimmer, for good (an iOS 27.0 simulator cannot show the prompt; not with `--carplay`), records video, photographs every key screen in both appearances | Xcode + simulator |
| `ios/bin/ui-test --smoke [--also ios/App/ZimmerUITests/X.swift …]` | The per-PR subset: the session list, the build's server, a session started from a sentence and opened, plus every class in each `--also` file. No photographs | Xcode + simulator |
| `ios/bin/ui-test --only A,B [--no-photos]` | One shard of the suite: the named `ZimmerUITests` classes only, each checked against the sources before the build; `--no-photos` skips the photograph pass. `ios-ui-tests.yml` runs four of these, two at a time | Xcode + simulator |
| `ios/bin/ui-test --carplay --only CarPlayDrillUITests --no-photos` | The CarPlay drill: builds signed ad hoc with the CarPlay entitlement, opens the Simulator's CarPlay window from its I/O menu (System Events), and drives Zimmer in it; any crash report fails the run, and the Mac's screen, with the CarPlay window on it, is kept as `mac-screen.png` | Xcode 26 + simulator + the Simulator app's GUI (Xcode 27 has none) |

On Linux: `ZIMMER_SWIFT_SHIM=$(ios/bin/install-swift-toolchain)/swift ios/bin/ci-swift`.

CI (`.github/workflows/ci.yml`): `ios-changes` (no checkout, `ubuntu-latest`) decides whether
anything under `ios/**` or the three iOS workflows moved, and fails open to "build". `ios`
(GitHub-hosted `xcode-27`, free on a public repo) runs `testflight check` and `ci-swift`, and boots
no simulator. `ios_smoke` (`macos-26`, because a booted simulator overloads the `xcode-27` image,
[runner-images#15553](https://github.com/actions/runner-images/issues/15553)) runs
`ui-test --smoke --configuration Staging --api-base-url https://ui-test.invalid`, adding an
`--also` for each UI test file the change touches, and keeps the `ios-ui-test` artifact (video,
result bundle, and the app's crash reports in `crashes/`, whose crashed thread is also printed in
the job's log). It does not run `build-app`: `ui-test` builds the same app for the simulator it runs on.
`ios_carplay` (`macos-26`, since Xcode 27 has no Simulator app to show CarPlay, in parallel with `ios_smoke`) runs `ui-test --carplay --only
CarPlayDrillUITests`: Zimmer in the Simulator's CarPlay window, through a Live call that cannot
connect, its retries and giving up, and a tap that tries again, failing on any crash. It keeps the
`ios-carplay-drill` artifact. `ios_swift_linux` (`ubuntu-24.04`) runs `ci-swift` on Linux. All five
carry the fork-PR guard and are in `all-checks-pass`; `ios_smoke` and `ios_carplay` skip a push to
`main`, where the full run below includes them. `ios-ui-tests.yml` is the full run, every UI test and every screenshot, as
four shards, two at a time, and the CarPlay drill (`--only` a share of the classes each, the `photos` shard taking
the screenshots, the `carplay` job running the drill with `--carplay`; `test/config/ios_ui_test_shards_test.rb` holds every class to one of them), on
each push to `main` that touches `ios/**`, and on demand: against a branch
(`gh workflow run ios-ui-tests.yml --ref <branch>`) or against a server named by the *name* of a
repository variable.

## Configurations and what a build is pointed at

`Debug`, `Release`, `Staging`. `Staging` is `Debug` plus `ZIMMER_BUILD_ENVIRONMENT=staging`, and
keeps `DEBUG` so the UI-test fixture exists. **One bundle id for all of them**
(`com.tadasant.zimmer`); a staging build installed beside production would need a second App ID
and App Store Connect record, and was not built, as in Motet.

**No hostname is written anywhere in this repository.** The deployment a build defaults to is the
`ZIMMER_DEFAULT_WEB_BASE_URL` / `ZIMMER_DEFAULT_API_BASE_URL` build settings
(→ `ZimmerDefaultWebBaseURL` / `ZimmerDefaultAPIBaseURL` in `Info.plist`), passed
by `--api-base-url` / `--web-base-url` or by `testflight.yml` from the `ZIMMER_IOS_API_BASE_URL`
and `ZIMMER_IOS_WEB_BASE_URL` environment variables, https only; either alone serves both. The sign-in screen lets a person type another. The label is separate:
`ZimmerBuildEnvironment`, shown as a strip on non-production builds and as
`env=… host=… source=…` in Settings, which the UI test asserts.

## Signing in

The app is a public OAuth client of Zimmer's own authorization server — the built-in `zimmer-ios`
client (`app/services/oauth_server/native_app.rb`). It is Motet's model (PKCE, the web sign-in
does the identity work, a short-lived code, no OAuth client of our own at Google) on a server that
already existed: `/oauth/authorize` sits behind Zimmer's web sign-in wall (Google + TOTP), so the
system sheet shows the same steps a browser does, then a consent screen for "Zimmer for iOS" (both connection levels reach the same API; only **Acts on my behalf** records what you send from the app as your message).

The callback is the private-use scheme `com.tadasant.zimmer:/oauth/callback` (RFC 8252 §7.1)
rather than Motet's `webcredentials` https link. That needs no Associated Domains capability and
no app-site-association file on the server, and PKCE is what makes a custom scheme safe: an
intercepted code is useless without the verifier. `OAuthSignIn.code(fromCallback:)` checks
`state`, the RFC 9207 `iss`, and the scheme.

Tokens: `AuthSession` (an actor) keeps them in the Keychain via `KeychainTokenStore`
(`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, service `com.tadasant.zimmer`, one account per
deployment: `Deployment.signInAccount`), refreshes
60 seconds before expiry, makes one refresh however many requests find the token stale (Zimmer
rotates refresh tokens and revokes a grant on replay), and signs out locally on `invalid_grant`.
Signing out revokes the refresh token at `/oauth/revoke`.

## Deployments (workspaces)

One install is signed in to any number of deployments and shows one, as Slack does workspaces.
The user-facing description is the docs page's *Deployments*; the design:

- **`Deployment` / `DeploymentList`** (`ZimmerKit/Configuration/Deployments.swift`, tested on
  Linux in `DeploymentsTests`) are the list, its order, which one is in front, adding, removing,
  renaming, the push routing and the migration. The list is in UserDefaults
  (`UserDefaultsDeploymentStore`, key `zimmer.deployments`): origins, names and order, no secret.
- **Every per-deployment thing is keyed by the deployment.** Keychain: `signInAccount`,
  `edgeAccount`. UserDefaults: `defaultsKey(_:)`, which `AppModel` (board filters, view,
  visibility), `DraftStore` (via `AppModel.drafts`) and `PushCoordinator` (token, registration,
  reported decline) go through. Removing a deployment deletes its keys
  (`UserDefaultsDeploymentStore.forgetDefaults`). A new piece of per-deployment state must take its
  key from `Deployment.defaultsKey`, or it will leak across a switch.
- **Migration moves nothing.** A single-deployment install's sign-in becomes the deployment with id
  `primary` (`Deployment.migratedID`), whose keys are the old unprefixed names (`zimmer.sign-in`,
  `zimmer.edge-access-token`, `boardFilters`, `draft.<id>`, `zimmer.apnsToken`…). It is read only
  when no list is stored, and an empty read (no sign-in, or a Keychain locked before the first
  unlock) is not saved, so it is tried again (`Workspaces.reloadIfEmpty`, on coming to the front).
- **`AppEnvironment`** holds the list and one `Connection`, the active deployment's, built from that
  deployment's own stores. `activate` swaps it, hanging up a Live call first, and posts
  `.zimmerDeploymentChanged`, on which the CarPlay scene re-warms and re-reads its tiles. Removing a
  deployment that is not in front uses a connection whose edge never raises a sign-in sheet.
- **`Workspaces`** (`App/Zimmer/Workspaces.swift`) owns the active deployment's `AppModel`, and
  `ZimmerApp` keys the whole view tree on it. A switch makes a new model rather than emptying the old
  one, so screens, sheets, navigation and in-flight work cannot carry over. `AppModel` takes its
  connection once, at init, so a task finishing after a switch still talks to its own deployment.
- **Pushes** carry `deployment`, a 16-hex SHA-256 digest of the sender's host
  (`ApnsService.deployment_tag`; `Deployment.pushTag(host:)` is the same function, pinned on both
  sides by the value for `zimmer.example.com`). `DeploymentList.route(forPush:)` says whether to open
  on the deployment in front, switch first, or only come forward (an unknown sender, or an untagged
  push with several deployments). The phone registers its token with each deployment as it comes to
  the front.
- **The fixture**: `-ZimmerFixtureDeployments` starts with two in-memory deployments, *Workshop*
  (the usual sample board) in front and *Lab* (`FakeZimmerAPI.otherDeploymentSessions`) behind it;
  `-ZimmerFixtureLabInFront` starts on Lab; `-ZimmerFixtureSwitcher` opens the switcher. Adding one
  in the fixture succeeds without a sign-in, unless `-ZimmerFixtureCancelSignIn` closes that sign-in
  unfinished, as a person closing the sheet does. `DeploymentSwitcherUITests` drives switching,
  adding (an address already on the list, and a bad address's message clearing once a good one's
  sign-in is closed), and removing; renaming is `DeploymentsTests`'.
- **Live's call log** is sent through `AppEnvironment.telemetryRoute`, which moves to a new
  deployment only after `AppEnvironment.leaveFront` has hung up the call, sent the log to the
  deployment being left and dropped what it could not send (`LiveTelemetry.discardPending`).

## Two origins, and the edge sign-in

A deployment can serve the app from two origins (`ServerOrigins`): **web**, where a person signs
in (`/oauth/authorize`, the OAuth issuer), and **api**, where every machine call goes
(`/oauth/token`, `/oauth/revoke`, `/api/v1`). Tadas's puts the api origin on its own hostname
(`zimmer-app.…`) behind a Cloudflare Access application that admits only the deployment's own
Google policy — no service token, no bypass. The contract, from the edge design in the private
companion repo:

1. **Edge login** (`CloudflareAccessCredential`). The sheet opens
   `https://<api>/native/access-handoff?state=<random>`; Access runs its Google login; Rails
   checks the forwarded `Cf-Access-Jwt-Assertion` (`NativeAccessAssertion`: RS256 against the
   team JWKS, `iss`, `exp`, `aud` when configured) and redirects to the hard-coded
   `com.tadasant.zimmer:/access/callback?state=…#cf_access_token=…` — the JWT in the fragment,
   which no server or log sees. `aud` must include `ZIMMER_NATIVE_ACCESS_AUD`; with it unset the
   route refuses everything. The app checks `state` from the query, reads the JWT from the
   fragment, and keeps it in the Keychain (`KeychainEdgeTokenStore`).
2. **Zimmer OAuth** is unchanged and runs on the web origin.
3. **Every machine call** goes to the api origin with `cf-access-token: <JWT>`. API calls also
   carry `Authorization: Bearer <Zimmer token>`; the two never mix — `HTTPRequest.apply(_:)`
   drops any `Authorization` an edge credential offers.
4. **Refresh**: the JWT's `exp` and `iat` are read without checking the signature; the handoff
   runs again in the last quarter of its life, a week at most (so a week for a 30-day JWT, six hours
   for a 24-hour one), or when the edge refuses a call. With no `iat` it waits for the expiry.
   Re-running it *is* the refresh. Access may hand back the same JWT, or one ending no later, until
   that one expires; once a renewal gains nothing, the next waits for the expiry or a refusal.
5. **Telling refusals apart** (`EdgeRefusal`): Access redirects to `*.cloudflareaccess.com` (the
   transport never follows that — `AccessRedirectGuard`), sends `www-authenticate:
   Cloudflare-Access …`, or a 401/403 HTML page with `cf-access-aud`. Rails answers a JSON 401
   with `x-request-id`. A 404 `text/plain` without `x-request-id` is the tunnel saying the path
   is not on the app host's allow-list — `ZimmerError.edgeNotRouted`, a bug, never retried.
   `server: cloudflare` is on every response, so it is never evidence.
6. **Timeouts are not outages.** A gateway timeout (504 from the proxy, 524 from Cloudflare) or
   the request's own `URLError.timedOut` is `ZimmerError.timedOut`, which says "took too long".
   It is not `.transport`, which says "couldn't reach": in that case the server was reached.

Every `/api/v1` controller the app calls must declare `accepts_native_app_tokens`;
`test/config/native_app_api_coverage_test.rb` reads every `"/api/v1/…"` literal under
`ios/Sources` and fails if a controller behind one does not. Every path is joined through
`ServerURL.join`, so none contains `//` — the app host's tunnel answers that with a 404.

When web and api are one origin there is no edge credential (`NoEdgeCredential`). **Never put a
shared secret in either** — a service token compiled into a public app is a published service
token.

## CarPlay

A voice-based conversational CarPlay app (`com.apple.developer.carplay-voice-based-conversation`,
iOS 26.4+, Apple CarPlay App Programming Guide, 2026-10-13). The other categories don't fit: Zimmer is not
audio, navigation, communication (SiriKit messaging or VoIP) or a driving task, and what a driver does
with it is talk. The category allows list, grid, tab bar, alert, action sheet, information and voice
control templates (Zimmer uses three: a grid, the voice control template and the voice settings list), with a depth of three, requires voice as the primary modality at launch, allows
recording only under the voice control template, and shows no notifications. The design and every
decision in it is [`CARPLAY_DESIGN.md`](CARPLAY_DESIGN.md).

- The car is radically simple: **Continue** and **New** tiles, a **Voice settings** tile while no
  call is under way, and the Live Mode call screen with Mute, End and a gear to the same voice settings. `ZimmerKit/Driving/` holds its rules, tested on Linux: `LiveCallScreen.swift` (the
  call screen's five states, Muted one of them, and the words for what the call is doing),
  `LiveRetry.swift` (what the tiles say, and the quiet retries when Live Mode can't connect),
  `CarLiveChoice.swift` (which conversation a tap calls, across its retries),
  `CarPlayNavigator.swift` (every modal change, one at a time, tracking what it presented), and
  `CarVoiceSettings.swift` (the panel's rows, its writes, and the call coming back).
  `Tests/ZimmerKitTests/CarPlayTests.swift` drives the navigator against a strict fake that refuses
  what CarPlay refuses, and holds the scene's source to its rules: no system speech, no direct
  session actions, no template but the grid, the call screen and the voice settings list, and no interface-controller call
  without a completion.
- `App/Zimmer/CarPlay/CarPlaySceneDelegate.swift` is the wiring; `CarPlayHome.swift` is the grid
  with its tiles; `CarPlayLive.swift` is the call screen, a `CPVoiceControlTemplate` built once
  per call, presented and dismissed and never rebuilt. `CarPlayInterface.swift` is the only place
  the interface controller is called, through its async forms. The car has one voice, the Realtime
  call, and listens only through it: there is no speech synthesizer and no recogniser.
- `App/ZimmerUITests/CarPlayDrillUITests.swift` is the CarPlay drill (`ui-test --carplay`): the
  whole car app driven in the Simulator's CarPlay window.
- **Signed into every TestFlight build.** Apple granted the entitlement to the team as a managed
  capability, and it is ticked on the App ID. `App/Zimmer/CarPlay.entitlements` holds the key and
  is in the project's exception set; `ios/bin/testflight` signs it in, merged with
  `Push.entitlements` when push is on. Apple documents that its managed-capability workflow puts it
  in the profile cloud signing creates at export, so no profile is made by hand; the first signed
  build is what confirms it. Simulator builds stay
  unsigned and carry no entitlements.

## Distribution

`.github/workflows/testflight.yml` runs `ios/bin/testflight upload` on every push to `main` that
touches the app, and on dispatch. It is fenced the way Motet's is: (1) only `push` to `main` and
`workflow_dispatch`; (2) the job refuses any ref but `main` and any repository but this one; (3)
the key is a `testflight` **environment** secret behind a `main`-only branch policy; (4) a
GitHub-hosted ephemeral runner. The checkout is pinned by SHA.

The archive is signed ad hoc, which needs no certificate and exists only so the archived binary
carries its entitlements: export signs in what it finds there, and an archive built with signing
off has none. `-exportArchive -allowProvisioningUpdates` with the App Store Connect API key (Admin
role) then signs it with Apple's cloud-managed certificate. After the upload, the run checks
export's `DistributionSummary.plist` and fails if an admitted key is missing. One key is the
whole credential. `ZIMMER_SIGNING=archive` (dispatch input `signing=archive`) is the fallback.
`CFBundleVersion` is `run_number.run_attempt`; re-upload with a fresh dispatch, never "Re-run".

The export is retried, up to three attempts with backoff, only when xcodebuild fails with an error
App Store Connect gives transiently — "Error Downloading App Information" and three network
errors, listed in `EXPORT_TRANSIENT_ERRORS` in `tools/app_store_connect.py` — plus "No Accounts with
App Store Connect Access", but only when the same output shows App Store Connect answered with a
gateway error page ("returned unexpected content" and "Bad Gateway", "Service Unavailable" or
"Gateway Timeout"). A key App Store Connect refuses prints that `error:` line without the page and
fails on the first attempt. Before each retry
the helper asks App Store Connect for the build and stops if it is already there. On a retry,
"Redundant Binary Upload" also means the earlier attempt landed, since App Store Connect lists a
new build late. So one build number is never uploaded twice, and a listed build uploaded before
the export began fails the run as a collision. Any other failure — signing, the key, an agreement, a build-number
collision — fails the run on the first attempt. The retry logic is tested by
`tools/test_app_store_connect.py`, which the `ios` CI job runs.

**Until the `testflight` environment has its key, the workflow skips the upload with a notice and
stays green.**

`testflight` admits two entitlements files, each by name and with the one key it may ask for:
`CarPlay.entitlements` (`com.apple.developer.carplay-voice-based-conversation`, always) and
`Push.entitlements` (`aps-environment`, when `ZIMMER_IOS_PUSH_ENABLED=1`). A file is admitted only
once its capability exists on the App ID — an ungranted entitlement fails signing, not just the
feature. `check` asserts that the archived app's ad hoc signature carries every admitted key, so a
PR proves it before an upload does.

## What a human does, once

Each unblocks the next:

1. Accept any pending agreements at developer.apple.com and in App Store Connect → Business.
2. Register the App ID `com.tadasant.zimmer` (Certificates, IDs & Profiles → Identifiers).
3. Create the App Store Connect app record for it.
4. Reuse the Admin Team API key Motet uses, or create one (Users and Access → Integrations).
5. In `tadasant/zimmer`, create the `testflight` environment with a deployment-branch policy of
   `main` only. Secrets: `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_API_ISSUER_ID`,
   `APP_STORE_CONNECT_API_KEY_P8`. Variables: `APPLE_TEAM_ID`, `ZIMMER_IOS_WEB_BASE_URL` (the
   sign-in host) and `ZIMMER_IOS_API_BASE_URL` (the app host).
6. On the server, set `ZIMMER_NATIVE_ACCESS_AUD` to the app host's Access audience tag (Terraform's
   `native_app_access_aud`).
7. After the first build processes, add internal testers in TestFlight.
8. For universal links (a tapped `https://<zimmer>/…` link opening the app): tick Associated
   Domains on the App ID, then set the `testflight` environment variable
   `ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED` to `1`. That build signs in
   `applinks:<host of ZIMMER_IOS_WEB_BASE_URL>`. On the server, set `ZIMMER_IOS_APPLE_TEAM_ID` to the
   same Team ID as `APPLE_TEAM_ID`, so `/.well-known/apple-app-site-association` answers, and let that
   path through any edge that gates the host. Check it on the phone: long-press a Zimmer link in
   Notes or Messages and the menu says *Open in “Zimmer”*.
9. For links to other deployments the app is signed in to: set the `testflight` environment variable
   `ZIMMER_IOS_EXTRA_UNIVERSAL_LINK_HOSTS` to their bare hosts, separated by commas or whitespace
   (`zimmer.example.org, zimmer.example.net`). Each gets its own `applinks:` entry in the next build,
   and anything but a bare host fails the build before it archives. It is read only while
   `ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED` is `1`. Each of those servers needs the server half of step 8,
   with the Team ID that signs this build. The hosts show in the workflow's public log.

## What is not verified

- **The *Ask Zimmer* shortcut on a device** (`App/Zimmer/Intents/AskZimmerIntent.swift`): CI compiles
  it, and the start and every failure's sentence are `AskZimmer` in ZimmerKit, tested on Linux. It
  has not been run from Shortcuts, the Action Button or Siri, and no UI test can drive Shortcuts.
- **Two deployments signed in on one real phone**: the switcher, the add flow and per-deployment
  isolation are driven against the fixture; the Keychain items per deployment and a push tapped
  from the deployment behind the one in front have not run on a device.
- **The two sign-ins end to end against Tadas's deployment** — waiting on the app host and its
  Access application (private companion repo) being applied, and on this route being deployed.
- **Anything signed**: no TestFlight build exists until the steps above are done.
- **On a device**: Keychain behaviour, the sign-in sheet against a real Google login and second
  factor. The UI test drives an in-memory fixture, because an agent cannot complete a Google
  sign-in.
- **In Xcode**: the project has only ever been read by `xcodebuild` in CI.
- **Live Mode's voice audio**: `App/Zimmer/Live/LiveAudioEngine.swift` and `LiveCall`'s WebSocket to
  OpenAI have not run. A simulator has no microphone worth testing echo cancellation on, and no
  deployment has the OpenAI key yet. The Realtime sequencing they drive (`RealtimeConductor`) and
  the PCM conversion (`RealtimeAudio`) are covered by ZimmerKit's tests, and the screens by
  `LiveUITests` against the fixture. So are the rules for the call's cues (`LiveCue`,
  `LiveCueGate`, `LiveCueDirector`; the web's `lib/live_cues.js` is in `LiveVoiceCuesTest`), its
  microphone watchdog (`MicWatchdog`) and its call log
  (`LiveTelemetry`, `LiveCallTimeline`), in `LiveDiagnosticsTests`. The sounds themselves have not
  been heard on a device; how they should sound, and a checklist for hearing them in a car, is
  [LIVE_CUES.md](LIVE_CUES.md). When a call goes wrong on a real phone or in the car, its trace is in
  VictoriaLogs under `scope.name:="ios.live"` (docs: Operate → Observability → The iOS app's call log).
