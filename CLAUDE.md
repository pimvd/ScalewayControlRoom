# Scaleway ControlRoom

iPhone app (SwiftUI, iOS 17+) and Android app (Kotlin, Jetpack Compose,
Android 9+) that list Scaleway instances across all zones, start/stop/reboot
them, show serverless apps with their Cockpit logs and metrics, and show monthly
costs from the Billing API. No backend: the apps call `api.scaleway.com` with
the user's API keys, which live in the keychain (iOS) or encrypted with an
Android Keystore key (Android).

The two apps are twins: same screens, same behaviour, same demo. A change to
one goes into the other too, unless it is about the platform.

## Rules

- KISS, DRY, YAGNI. Build what is asked, nothing speculative.
- English only: code, UI text, docs, commits. No localization.
- Work on `master` for now.
- Phones only, portrait. No widgets, no Siri/Shortcuts, no alerts, no
  backend, no "you saved" figure.
- Never use Scaleway's logo or colours, and never "Control Center" (Apple's).
  The description must keep saying the app is not made by Scaleway; the
  metadata validator enforces it.

## Layout

`ios/` holds the iPhone app and its App Store pipeline, `android/` the Android
app and its Play Store files. `website/` and `docs/` are shared.

### ios/

Same structure as the owner's FreeCubeSolver: an Xcode project plus a local
Swift package for everything that is not UI. Paths below are inside `ios/`.

- `Packages/ControlRoomKit` (Foundation only, builds and tests on macOS and
  Linux with `swift test`):
  - `Models.swift` domain types, `ScalewayClient` protocol, `client(for:)`.
  - `ScalewayAPI.swift` the real client over an injectable `HTTPTransport`;
    tests feed it canned Scaleway JSON (`ScalewayAPITests`).
  - `Demo.swift` the demo client and data. The demo key is an ordinary key
    whose client is fake, so there is no separate demo code path. Demo data
    doubles as screenshot content.
  - `Logic.swift` merge/dedupe, sorting, filters, cost sums, periods,
    formatting, key validation, the rating rule.
  - `Commands.swift` the copyable scw CLI and shell commands of the setup
    screens. `website/support.html` repeats the key setup commands and
    `docs/instance-logs-and-metrics.md` the Alloy ones; keep them in step
    (and Android's `Commands.kt`).
  - `Resources.swift` the Other tab: `Products.all` (one line per product
    list endpoint, read as plain JSON), `listResources` (a few requests at a
    time), rows and grouping.
  - `Navigation.swift` tabs, destinations, the screenshot route parser and
    `ProProducts` (the subscription IDs).
- `ControlRoom/` (app target, a synchronized folder: new files are picked up
  without editing the project):
  - `Model/AppModel.swift` keys, merged lists, refresh, polling while a server
    is starting/stopping, actions with `withKeys`.
  - `Model/KeyStore.swift` keychain. `Model/ProStore.swift` StoreKit 2.
    `Model/Links.swift` the store URLs (checked against `AppStore/app.json`).
  - `Views/` one file per screen; `Components.swift` has `CommandBlock`,
    `ProGate`, `StateDot`.
- `StoreKit/ControlRoom.storekit` the scheme's StoreKit configuration, so
  running from Xcode buys from a local test store.
- `AppStore/`, `scripts/`, `MANUAL_METADATA.md`: the store pipeline.

### android/

A Gradle project (`./gradlew`, JDK 21, Android SDK) with two modules, the
same split as iOS:

- `kit` (plain Kotlin/JVM, `./gradlew :kit:test`): the port of
  ControlRoomKit, file for file (`Models.kt`, `ScalewayApi.kt`, `Demo.kt`,
  `Logic.kt`, `Commands.kt`, `Resources.kt`, `Navigation.kt`), with the
  Swift tests ported. Scaleway's JSON is read as kotlinx `JsonElement`.
  Numbers are rounded as Swift's `String(format:)` does (`fixed`), names
  sorted as `localizedStandardCompare` does (`naturalOrder`).
- `app` (Compose, Material 3): `model/` (`AppModel` with Compose state,
  `KeyStore`, `ProStore`, `Links`), `ui/` one file per tab plus
  `Components.kt` and `Chart.kt` (a Canvas chart in place of Swift Charts).
  Navigation is a stack of `Destination`s per tab in `Root.kt`, as on iOS.
- `app/src/test/.../ScreenshotTest.kt`: Robolectric opens each screenshot
  route of the demo and checks it; `./gradlew :app:recordRoborazziDebug`
  also saves the Play Store pictures to `PlayStore/screenshots/phone`. No
  emulator needed.
- `DISTRIBUTION.md`: how the app is published, as a signed APK on GitHub
  Releases, and the signing key.
- `PlayStore/` the listing, subscriptions and graphics;
  `scripts/validate_listing.py` checks them against the app.
  `PLAY_STORE.md`: the Google Play setup; `TESTERS.md`: finding testers.

### Shared

- `website/`: marketing page, support (also the key setup guide), privacy,
  and `android-test.html` for the Play closed test's testers (`android/TESTERS.md`
  has the recruiting messages). Android users are sent to the test, later to
  Google Play; the website does not mention the GitHub APK.
  The Website workflow uploads it with the app icon and the App Store
  screenshots to `vandijkcloud.nl/Scaleway-ControlRoom/` over FTP.

## Behaviour worth knowing

- Errors say what Scaleway says: `APIError.message` takes its JSON
  `message` and the help of its `details`, else the first line of a plain
  text body, else the status. A failed answer keeps its raw `APIResponse`
  (method, URL, status, body; the key is a header, so not in it), carried by
  `Problem` to the screens: double-tapping an error banner shows it, with a
  Copy button; an action's alert has a "Scaleway's answer" button.
  A load that is cancelled (its screen reloaded or closed; iOS turns
  URLSession's cancelled into `CancellationError`, Android rethrows
  `CancellationException`) is never shown as an error.
- Several keys may see the same resource; it is listed once, and actions try
  each key that sees it until one is allowed (401/403 moves on to the next).
- Costs are fetched once per organization ID, so two keys for one
  organization do not double count.
- Invoices (Pro): the organization's latest 12 under the costs
  (`billing/v2beta1/invoices`); tapping one downloads its PDF (JSON with the
  content base64 encoded) and opens it: QuickLook on iOS, a PDF app through a
  FileProvider on Android. The demo builds a one-page PDF (`Demo.invoicePDF`).
- Logs: the app lists the project's Cockpit log data sources in the region and
  queries each one's Loki with `{resource_id="<id>"}`, authenticated with the
  IAM secret key (`X-Auth-Token`). A data source that fails (Cockpit answers
  502 now and then; a custom source may be broken) is left out while another
  answers (`eachSource`), and `send` retries reads that get 502, 503 or 504,
  as it does any 429; actions are never repeated. Scaleway labels serverless logs that way;
  the instance guide's Alloy config adds the same label. The period is a
  preset or custom dates. Lines can be filtered by level (error, warning,
  info, debug, other): `logLevel` reads it from the stream's `level`,
  `severity` or `detected_level` label, else from the line; with a filter,
  `logQuery` asks Loki only for lines containing the levels' words, so the
  200-line limit goes to them, and the screen keeps the ones at those levels.
- Metrics: the same data sources of type metrics, through their Prometheus API
  (`/prometheus/api/v1/...`). Names are not assumed: the app asks Cockpit for
  the metric names carrying `{resource_id="<id>"}` and shows them as a
  dashboard, a chart per metric with a line per `resource_instance`
  (`metricQuery`: rate for counters, over at least one step between points,
  average otherwise; Swift Charts); tapping one opens it large. Logs and
  metrics share `Period`: a preset from 15 minutes to 30 days, or custom dates; what a long period shows depends on
  how long Cockpit keeps the data. Cockpit gives no metric types, so names decide, with
  Scaleway's exceptions in `Logic.swift`: `instances_total` is no counter, the
  serverless CPU "ratio" is a percentage, `_info`/`_status` are not charted.
  The instance guide's Alloy config pushes basic node metrics with the same
  label.
- An instance with no logs or metrics in the period gets an explanation from
  its state (`instanceQuiet`: stopped, starting, new = created within the
  hour, running) above the Alloy setup, which is collapsed when the agent may
  already be there (stopped, starting).
- Serverless: containers (v1) and functions (v1beta1) carry no project; it
  comes from their namespace. Functions can only be listed per namespace.
  Jobs (serverless-jobs v1alpha1) are job definitions; their status is the
  last run's state. Cockpit labels job logs `job_definition_id` (their
  `resource_id` is the run), so `CockpitTarget.label` says which to query. A
  key that may not see serverless (401/403) is left out quietly.
- Runs: a job's screen lists its latest 20 runs (`job-runs`) and has Run now
  (`job-definitions/{id}/start`, confirmed first); a run's screen shows what
  the console's run information does (state, times, exit code, mVCPU, memory,
  attempts, command, environment variables), Stop while it is going, and
  Logs and Metrics: `LogKind.jobRun` with the ID "<job>/<run>", as Cockpit
  labels a run's logs and metrics with the run's ID (`resource_id`; metric
  names are recording rules like `serverless_job_run:memory_usage_bytes`,
  titled by their middle part, `:state_*` not charted). Those screens start
  on the run's own window (`AppModel.startPeriod`, from the runs the screens
  loaded). Both keep checking every 5 s while a run is not finished. Scaleway keeps no history of function calls, so a function's
  screen shows its crons and Run now sends a GET to its endpoint, without the
  API key, and shows the status and the start of the body. Starting a job
  needs `ServerlessJobsFullAccess`, which the setup commands do not grant.
- Activity (Pro): a resource's last 30 days from Audit Trail
  (`audit-trail/v1alpha1/regions/{region}/events?resource_id=`, the
  resource's region, Paris for global ones), for instances, containers,
  functions and other resources (Audit Trail does not cover jobs). Who did it
  is the user's email or the application's name when the key may read IAM,
  else the ID. Needs `AuditTrailReadOnly` at organization level.
- A job shows its next run, worked out from its cron and time zone
  (`nextRun`, Vixie cron semantics), and how its latest runs went
  (`runSummary`). Containers, functions and jobs have key fields
  (`ServerlessApp.Kind.keyFields`) in a Details section, and a container or
  function in error shows Scaleway's error message on top.
- Managed Databases show their latest backups (`rdb/v1/.../backups`).
- Paid for, not used: `Resource.unused` flags block and local volumes and
  flexible IPs attached to nothing, and block snapshots older than 90 days.
  The Other tab marks them, and Costs (Pro) lists them; Costs loads the
  resources for that, as the Other tab does.
- Incidents: Scaleway's public status page (`StatusPage`, a Statuspage
  feed at status.scaleway.com, no key sent) gives the open incidents; those
  naming a region or zone of anything listed show as banners on Instances,
  Serverless and Other, linking to the incident. Not fetched with the demo
  alone, so screenshots do not show the day's incidents.
- Other: every product in `Products.all`, in every region or zone (~180
  requests per key, ~9 s), the first time the tab is shown, when the keys
  change, or when pulled. The listing runs in its own task: opening a resource
  cancels the view's task, and a cancelled listing would replace the list
  with the part that had loaded. Scaleway answers
  bursts with 429: `send` retries, `listResources` keeps 6 in flight. Object
  Storage is missing: buckets need the S3 API and an access key.
  A product's `metrics` and `logs` say what Scaleway sends to Cockpit for it
  by itself (its product integration table); the detail screen offers only
  those links. Edge Services is global; its Cockpit data is looked for in
  fr-par.
  A resource's detail screen shows every field of its list item (`Detail`,
  flattened, readable labels and values, IDs left out): the product's
  `keyFields` in a Details section, all of them in a collapsed "All fields"
  list. Instances and serverless apps have the same "All fields" list (the
  Swift client reads each list page a second time as plain JSON, because the
  snake case decoder renames dictionary keys). The demo resources are read
  from Scaleway-like JSON through the same parser, the demo instances' and
  apps' fields too.
- Stop uses `poweroff`, which releases the hypervisor and stops compute
  billing. `stop_in_place` is deliberately not offered. An optional setting
  (`authBeforeActions`, off by default) asks the phone's owner to confirm a
  stop or reboot first: Face ID or the passcode on iOS, a fingerprint, face
  or the screen lock on Android (`model/Confirm.kt`).
- Pro: `ProStore.isPro(keys:)` is the one gate. It is true with an active
  subscription (StoreKit `Transaction.currentEntitlements`, no server) and
  while the demo is the only key, so App Review and screenshots see
  everything. Free: one key, instances with start/stop/reboot, this month's
  total. Pro: more keys, serverless, other resources, logs, metrics, cost
  breakdown, earlier months and invoices.
  The purchase screen is StoreKit's `SubscriptionStoreView`.
- Rating: after the 3rd, 20th and 60th successful start/stop with a real key
  (never in the demo), via SwiftUI's `requestReview`.
- Subscriptions: `AppStore/subscriptions.json` → `scripts/sync_subscriptions.py`
  (App Store Connect client in `scripts/asc.py`, tests in `scripts/tests/`).
  `scripts/validate_subscriptions.py` checks the IDs against `ProProducts` and
  the StoreKit configuration.
- Screenshots: `scripts/screenshots.sh` launches the simulator build with
  `-screenshotRoute <path>`; `RootView.start` turns the demo on and opens that
  screen. Deep links are not used because iOS asks "Open in …?" first. The
  simulator build is signed ad hoc: an unsigned app cannot use the keychain.
  The script fails when two pictures are identical.
- The build number is the git commit count, passed to `xcodebuild archive` as
  `CURRENT_PROJECT_VERSION`; the version is `MARKETING_VERSION` in the project.

## Android specifics

- Distributed on Google Play: every push to master that changes `android/`
  uploads the bundle (Play Billing) with fastlane supply to the internal track; production is
  promoted by hand in the Play Console. The upload signs in to Google Cloud
  without a key (Workload Identity Federation; the organization forbids
  service account keys), with the `PLAY_WORKLOAD_IDENTITY_PROVIDER` and
  `PLAY_SERVICE_ACCOUNT` repository variables. Run by hand, it can also push
  the store listing and graphics (fastlane supply, from `PlayStore/` through
  `scripts/listing_to_fastlane.py`) and the Pro subscription
  (`scripts/sync_subscriptions.py`, which fastlane cannot do; tests in
  `scripts/tests/`), as `release.yml` does for the App Store. Also as a signed APK on GitHub
  Releases (`android-v<version>`, manual), where Play Billing cannot work, so
  that build has every feature free; users install it by hand or with
  Obtainium.
- `-Pstore` picks where Pro comes from: `test` (default; `MockProStore`, a
  local test store like Xcode's StoreKit configuration), `github`
  (`FreeProStore`, everything free) or `play` (`PlayProStore`, Google Play
  Billing, product `pro` with base plans `yearly` and `monthly`).
- Rating: Play's in-app review, at the same milestones.
- The screenshot route is the `screenshotRoute` intent extra.
- Version: `versionCode` is the commit count, passed as `-PversionCode`;
  `versionName` is iOS's `MARKETING_VERSION` plus that number (`1.1.60`), so
  every GitHub release has a version Obtainium can compare.

## Workflows

`ci.yml` (every push, any branch: validators, package tests, simulator build,
Android tests and debug build), `android-release.yml` (Android changes on
master: the bundle to Play's internal track; manual: also the signed APK as a
GitHub Release), `android-screenshots.yml` (manual, commits them),
`release.yml` (TestFlight, metadata and subscriptions, manual),
`screenshots.yml` (simulator screenshots, manual, commits them),
`website.yml` (on website changes and after Screenshots).

## Xcode

The macOS jobs run on GitHub's `xcode-27` runner image (one major Xcode
version per image, arm64), so builds use the iOS 27 SDK that App Store Connect
requires from April 2027. Move to the next `xcode-NN` label when Apple raises
the minimum again.

## Checks

In `ios/`: `swift test` in `Packages/ControlRoomKit`,
`python3 scripts/validate_metadata.py`, `python3 scripts/validate_subscriptions.py`,
`python3 -m unittest discover -s scripts/tests -t .`. The app target only
builds with Xcode (CI or a Mac).

In `android/`: `./gradlew :kit:test :app:testDebugUnitTest :app:assembleDebug`,
`python3 scripts/validate_listing.py`,
`python3 -m unittest discover -s scripts/tests -t .`.
