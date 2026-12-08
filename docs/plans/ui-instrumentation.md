# Plan: measuring the app's interface

Working plan for the next step of [0028](../decisions/0028-performance-budgets.md): measure what 0028 lists as not measured on the interface side (app launch, scrolling and main-thread hangs, the reading view and the HTML sanitiser in the app, SwiftUI's cost per list update). This plan sets no budget. 0028 says a budget comes in a new record once its measurement is in [performance.md](../performance.md). Delete this file when the last piece is merged (CLAUDE.md, "Plans").

Hard constraints that apply throughout: nothing here sends anything anywhere (no analytics, telemetry or crash reporting, CLAUDE.md); the core builds and tests on Linux (0017); unit tests never wait for wall-clock time; every measurement is opt-in and stays out of `scripts/check.sh`.

## What exists today

Pieces 1-5 are merged (section 6); this is the state after them.

- The app's entry point is `App/MailApp/MailApp.swift` (`MailApp`), which shows `MailAppScene` (`Sources/MailAppUI/MailAppScene.swift`). The scene makes one `AppModel` from `MailAppEnvironment.live(bundle:processEnvironment:)`, and `MainView`'s `.task` calls `AppModel.open()`.
- `AppModel.open()` (`Sources/MailAppModel/AppModel.swift`) opens the store away from the main actor (`openedEngine()`, marked `store.open`), reads the accounts (`reloadAccounts()`, marked `accounts.read`), follows each account's mailboxes (`received(_:of:)` for `[MailboxSummary]`, which marks `sidebar.shown` once) and starts sync if `MailAppEnvironment.startsSync`. No mailbox is selected at launch: the sidebar shows, and the user picks a mailbox (`SidebarView` calls `selectMailbox(_:)`). So today a launch ends with the sidebar, not with a list.
- `MessageList` (`Sources/MailAppModel/MessageList.swift`) loads pages of 200 through store observations: `observe(page:)` starts a page's query, `follow(_:page:generation:)` decodes stored headers off the main actor (`decodingStoredHeaders`), `received(_:page:generation:)` takes the rows on the main actor, and `show(page:replacing:)` replaces rows in place or calls `rebuild()`. It counts `rebuilds` and `pageUpdates` for measurements, and marks `list.page`, `list.decode`, `list.update` and `list.rebuild`. `MessageListView` (`Sources/MailAppUI/MessageListView.swift`) shows `ForEach(list.messages)` in a `List` and calls `loadMore()` when the last row appears.
- `MessageReader.read(_:images:keepShowing:)` (`Sources/MailAppModel/MessageReader.swift`) begins `message.open` and runs `load` off the main actor: `MailEngine.readMessage` (`Sources/MailEngine/MailEngine+Reading.swift`: body, `MessageParser`, `HTMLSanitizer.sanitize`, marked `body.fetch`, `message.parse`, `html.sanitize`) and then `ReadingMessage.init(_:)`, which builds the document (`ReadingDocument`, marked `document.build`). `message.open` ends when the read fails or has no document, when another read replaces it, or in `MessageReader.rendered(_:)`, which nothing calls yet. `ReadingView` (`Sources/MailAppUI/ReadingView.swift`) compiles the content rules once (`MailWebView.compileRuleLists`) and shows `MessageWebView`, whose `makeNSView` calls `loadHTMLString`. `MessageNavigationDelegate` (`Sources/MailAppUI/MailWebView.swift`) has no `didFinish` today.
- Sync: `SyncEngine` (`Sources/MailSync/SyncEngine.swift`) runs one `AccountSyncer` per account; `AccountSyncer.run(_:)` loops over passes, `pass()` and `syncMailbox(_:storedCount:)` (marked `sync.pass` and `sync.mailbox`) are in `Sources/MailSync/AccountSyncer+Pass.swift`. Shared settings, the tracer among them, travel in `SyncContext` (`Sources/MailSync/AccountSyncer.swift`).
- Tracing: `MailTrace` (`Tracer`, `TracePoint`, `TraceInterval`, `NoTracer`, `RecordingTracer`, `CombinedTracer`, `MeasurementLine`, `HangWatchdog`) and `MailTraceSignpost` (`SignpostTracer`, on `OSSignposter`). The core and the app model make every mark of section 1 outside `MailAppUI`; `launch`, `launch.window`, `list.first_row`, `rules.compile` and `webview.load` are made nowhere yet. `MailAppEnvironment.tracer` is `NoTracer()` by default and `MailAppEnvironment.live` does not set another, so the app marks nothing yet. Nothing runs `HangWatchdog` yet, and nothing in `Sources/` uses `Logger`.
- Measurements: the portable target `MailMeasurementSupport` (`Sources/MailMeasurementSupport/`) holds what the measurement tests share: `MeasurementReport` (JSON lines through `MeasurementLine`, `MAIL_MEASURE_OUTPUT`), `SeededGenerator` and `HeaderFactory`, the store generator (`GeneratedStore`), the newsletter generator (`GeneratedNewsletter`), `PeakMemory`, `ProcessorTime` and `MainThreadTime`. `StoreMeasurementTests` (`Tests/MailAppModelTests/StoreMeasurementTests.swift`) times a generated 100,000-message store with the app's own code; `StoreFixtureTests` only generates one (`MAIL_STORE_FIXTURE`); `SanitizerMeasurementTests` (`Tests/MailContentTests/SanitizerMeasurementTests.swift`) and `ReadingMeasurementTests` (`Tests/MailAppModelTests/ReadingMeasurementTests.swift`) write JSON lines too. Some helpers the measurements use are still in the `MailAppModelTests` target (piece 8). `scripts/measure-first-sync.sh` writes JSON lines with `--json`. `MAIL_STORE_MEASURE_KEEP=1` keeps the measured store, but that store holds the measurement's writes and body records with no body files.
- Clocks: `SyncClock` and `ManualSyncClock` (`Sources/MailSync/SyncClock.swift`) use wall-clock dates. `TimeoutClock` (`Sources/MailTransport/TimeoutClock.swift`) and `ManualClock` (`Sources/MailTransportTestSupport/ManualClock.swift`) are monotonic but tied to NIO.
- CI's `app` job (`.github/workflows/ci.yml`) builds the Debug app with `CODE_SIGNING_ALLOWED=NO`. Unsigned, the app is not sandboxed, so `MailAppEnvironment.live` opens no store at all. It cannot measure anything as it is.

## 1. Signposts behind a portable interface

### Targets

- `MailTrace` (portable, no package dependencies; it imports `Synchronization`, and Foundation in `MeasurementLine` only, for `String(format:)`): the `Tracer` protocol, the `TracePoint` enum, `NoTracer`, `RecordingTracer`, `CombinedTracer` (one tracer handing every mark to several), the hang watchdog (section 2) and `MeasurementLine` (the JSON-line format, moved here from `MeasurementReport.json` so the app and the tests write the same form).
- `MailTraceSignpost` (Apple-only, compiles to nothing without `os`, like `MailCredentialsKeychain`): `SignpostTracer`, which maps each `TracePoint` to an os_signpost name, and the hang watchdog's `Logger` output (not built by pieces 1-5; piece 6 builds it).

Sketch (the implementer may refine it, keeping its shape):

```swift
public protocol Tracer: Sendable {
  func begin(_ point: TracePoint, value: Int) -> TraceInterval
  func end(_ interval: TraceInterval, value: Int)
  func event(_ point: TracePoint, value: Int)
}
```

`TraceInterval` holds the point and a `UInt64` identifier, so an interval can begin on one actor and end on another. `TracePoint` is a closed enum: every name is reviewed in one file, and `SignpostTracer` turns it into a `StaticString` in a switch, as os_signpost needs. The only payload is one integer (a count, a size, a page index). No string reaches a mark, so no subject, address or account name can end up in an Instruments trace.

### How the tracer reaches the code

Injected, as the clock is: `MailAppEnvironment.tracer` (default `NoTracer()`), passed by `AppModel` to `MessageList.init`, `MessageReader` and `MailEngine.init`; `MailEngine` passes it to `SyncEngine.init`, which keeps it in `SyncContext`. Every new parameter has the default `NoTracer()`, so the command-line client and existing tests do not change. `MailAppEnvironment.live` sets `SignpostTracer()`. Not a global: parallel tests would see each other's marks.

### What is marked, and where

| Point | Kind | Begins | Ends | Value |
|---|---|---|---|---|
| `launch` | interval | `MailAppScene.init` | `sidebar.shown` (and with no account: piece 6) | |
| `launch.window` | event | `MainView`'s `.task` in `MailAppScene.body`, before `model.open()` | | |
| `store.open` | interval | `AppModel.openedEngine()` before `environment.openDatabase()` | the engine is made | |
| `accounts.read` | interval | `AppModel.reloadAccounts()` | its end | accounts |
| `sidebar.shown` | event | `AppModel.received(_:of:)`, the first time every account has mailboxes | | mailboxes |
| `list.page` | interval | `MessageList.observe(page:)` | the first `received(_:page:generation:)` of that generation; a restarted query ends the old interval | page index |
| `list.decode` | interval | `decodingStoredHeaders` | its return | rows |
| `list.update` | interval | `show(page:replacing:)`, on every page shown, the comparison of its rows included | the rows replaced in place; or directly before `list.rebuild` | the page's rows at the begin; the rows replaced at the end (0 before a rebuild) |
| `list.rebuild` | interval | `rebuild()` | its end | messages |
| `list.first_row` | event | the first `onAppear` of a `MessageRow` in `MessageListView` | | |
| `rules.compile` | interval | `ReadingView`'s `.task` around `MailWebView.compileRuleLists()` | | |
| `message.open` | interval | `MessageReader.read(_:images:keepShowing:)` with a message | `webview.load` ends; or the read fails, shows no document, or is replaced (a document not loaded again: piece 6) | 0 rendered, 1 failed or empty, 2 replaced |
| `message.read` | interval | `MessageReader.load` | its return | |
| `body.fetch` | interval | `MailEngine.mappedBody(of:progress:)` | its return | bytes |
| `message.parse` | interval | `MessageParser.parse` in `MailEngine.readMessage` | | bytes |
| `html.sanitize` | interval | `HTMLSanitizer.sanitize` in `MailEngine.readMessage` | | input bytes |
| `document.build` | interval | `ReadingMessage.init(_:)` in `MessageReader.load` | | document bytes |
| `webview.load` | interval | `MessageWebView.makeNSView`, before `loadHTMLString` | a new `webView(_:didFinish:)` in `MessageNavigationDelegate`, which calls a new `MessageReader.rendered(_:)` | document bytes |
| `sync.pass` | interval | `AccountSyncer.pass()` | its end or throw | mailboxes |
| `sync.mailbox` | interval | `AccountSyncer.syncMailbox(_:storedCount:)` | its end or throw | |
| `hang` | event | the hang watchdog (section 2) | | milliseconds |
| `hang.ongoing` | event | the hang watchdog (section 2), once, when the main thread has not answered for 1 s and still has not; its full length follows as a `hang` once it answers | | the wait so far, in milliseconds |

`HTMLSanitizer` itself stays free of the tracer: it is marked where the engine calls it, so `MailContent` gains no dependency. The store's own fetches (`MailStore`) are not marked in this plan.

### Cost when nobody listens

- `NoTracer`: one call through an existential that does nothing, a few nanoseconds. Marks are per page, update, message or pass, never per row: no mark goes inside a loop over rows.
- `SignpostTracer`: assumption to verify: a log created with the `.dynamicTracing` category (or `OSSignposter` on such a log) costs about a flag check while Instruments does not record. Piece 1 adds an opt-in measurement of the cost per mark with nobody recording, so this is a number, not a belief.
- No data leaves the process except into the system's log and signpost buffers, which stay on the Mac and show in Instruments.

### The recording implementation

`RecordingTracer` keeps every begin, end and event in order, with an identifier and a time from a `now` closure it is given (`ContinuousClock` by default). Unit tests assert order and counts only (for example: an in-place update gives one `list.update` and no `list.rebuild`). Measurement runs read the durations from it.

## 2. Main-thread hang check

### How hangs are detected

A watchdog measures how long the main actor takes to answer. `HangWatchdog` (`Sources/MailTrace/HangWatchdog.swift`, portable) is generic over a clock (`Clock` with `Duration`) and takes a `Tracer`, its thresholds (`Configuration`) and a `probe: @Sendable () async -> Void`, by default `await MainActor.run {}`. Its loop (`run()`):

1. Note the time and await the probe. Beside it, a child task sleeps until 1 s after that time.
2. If the probe still has not answered when that task wakes, report a `hang.ongoing` event, once (so a run can fail while the hang lasts).
3. When the probe answers, its latency is the time from step 1 to the answer, measured then. A latency of 100 ms or more is a long wait, reported as a `hang` event with its full length; 250 ms or more is also counted as a hang. Every answer goes into the summary (`summary`: long waits, hangs, the longest).
4. Sleep until 50 ms after step 1 (not at all when the answer took longer), then go to 1.

It runs while `run()`'s task is not cancelled, or between `start()` and `stop()`. The probe under way when it is cancelled is the last one: its answer is counted and reported before `run()` returns, so `stop()` returns only once that is done (a hang that ends a run is the one that matters most). A probe that does not return when cancelled (the default does not) keeps `stop()` waiting until it answers. `stop()` is called from one place at a time: a second call made while the first waits returns at once, possibly before the answer under way is reported.

Production uses `SuspendingClock`: a Mac asleep is not a hang. The probe waits behind whatever the main thread does (SwiftUI layout, a long main-actor job), which is the responsiveness a user feels.

### Which builds run it

- Debug builds of the app: `App/MailApp/MailApp.swift` passes `true` under `#if DEBUG` (the project's Debug configuration defines `DEBUG`, `App/MailApp.xcodeproj/project.xcproj`) to a new `MailAppScene.init` parameter.
- Measurement runs of the app (section 3), in Release builds.
- Opt-in measurement tests that drive the interface (pieces 5 and 8).
- Not Release builds for users: it wakes the process every 50 ms. Whether to run it for users is a question for the owner (below).

### What it reports, and where

- A `hang` signpost event, and `hang.ongoing` while one lasts (Instruments shows them on the timeline next to `sync.pass`, `list.update` and the rest).
- In the Apple implementation, a `Logger` line (subsystem the bundle identifier, category `hangs`) with the duration only. It stays in the Mac's unified log (`log show --predicate 'subsystem == "io.maldrakar.mail-app"'`). Not built by pieces 1-5 (the watchdog reports only through its tracer); piece 6 builds it.
- Counts kept in memory (`HangWatchdog.summary`): waits of 100 ms or more, hangs of 250 ms or more, the longest. A measurement run writes them as JSON lines (`…hangs.over_100ms`, `…hangs.over_250ms`, `…hangs.longest`); no code writes them yet (piece 6, for the app's measurement mode).
- Never off the device: the app has no code that sends any of it, and adds nothing to the system's own diagnostics sharing.

### Failing on a hang

The launch and scroll scripts (section 3) exit non-zero when a run has a hang of 250 ms or more after the window appeared (before it, the time is part of the launch number). The in-process measurement tests start the watchdog with the real clock and `#expect` no hang of 250 ms or more. Both are opt-in measurements, which may use real time; unit tests do not.

### Testing it without waiting

`HangWatchdogTests` give the watchdog a manual clock (a `Clock` written for the test, with a `waitForSleepers` like `ManualSyncClock`'s) and a probe that answers only when the test says so. A test waits until the watchdog sleeps, advances the clock by 300 ms, answers the probe, and expects one hang of 300 ms. Others: an answer within 50 ms reports nothing; no answer for 1 s reports an ongoing hang before the answer; stopping ends the loop. No test sleeps or reads a real clock.

## 3. App launch

### What "launched" means

- Origin: the process's start time (assumption to verify: `sysctl` with `KERN_PROC_PID` for the app's own process works inside the sandbox and gives `p_starttime`). This includes loading the binary and everything before `MailAppScene.init`.
- Milestones: `window` (`launch.window`), `store_open` (`store.open` ended), `sidebar` (`sidebar.shown`), `first_page` (the selected list's first `received`), `first_row` (`list.first_row`). `first_row` is the number a user feels. It is when SwiftUI adds the row's view; the pixels follow within a frame, which this cannot see.
- A list needs a selected mailbox, and the app selects none at launch. In a measurement run the app selects the first account's inbox as soon as its mailbox appears, as a click would. Whether the app should restore the last selection for users is a product question (below).
- The store: 100,000 messages, generated as `StoreMeasurementTests` does (two accounts, 60,000 in the first inbox), by a generate-only fixture (piece 4), not the store `MAIL_STORE_MEASURE_KEEP=1` keeps.
- Warm: the app and the store were used just before, so they are in the file cache. The script makes one launch it does not count, then counts the next ones.
- Cold: `--cold` runs `sudo purge` before each launch, so it needs the owner's password. Only on request.

### How it is made repeatable

A measurement mode, off unless the app is launched with `-MailMeasure launch` (or `scroll`, section 4). Parsed by a portable `MeasurementLaunch` in `MailAppModel` (unit-tested); used in `MailAppEnvironment.live`. In that mode the app:

- opens the store in `Application Support/Measurement/<name>` inside its container, never the user's own (the name comes from `-MailMeasureStore`, checked to be one path component);
- does not start sync (`startsSync` false), so it connects to nothing (the generated accounts point at `imap.example.com`); assumption to verify: it then never reads the Keychain;
- ignores saved window state (assumption to verify: `-ApplePersistenceIgnoreState YES`);
- runs the hang watchdog with a `RecordingTracer` alongside `SignpostTracer`;
- prints each milestone, its peak memory and the hang counts as raw JSON lines on standard output, then quits.

`scripts/measure-app.sh launch [--count N] [--runs N] [--cold] [--json PATH]` (default count 100,000, runs 10):

1. builds the app in Release with `xcodebuild` into its own derived-data folder, signed ad hoc as `App/MailApp.xcconfig` says, so it is sandboxed;
2. makes the fixture store if it has none for that count (piece 4's test);
3. copies it into the app's container. 0022 notes that macOS asks the user before another app opens a sandboxed app's container, so the first run asks the owner to allow Terminal once;
4. launches with `open -n -W --stdout FILE MailApp.app --args -MailMeasure launch …` (assumption to verify: `--stdout` reaches a sandboxed app), once uncounted and then `--runs` times;
5. computes each milestone's median and p95 as `MeasurementReport` does (lower median, nearest rank), appends lines named `launch.c<count>.<warm|cold>.<milestone>.median` / `.p95`, `…peak_memory`, `…hangs.over_250ms` to `--json` (default `MAIL_MEASURE_OUTPUT`), and fails on any hang after the window appeared.

A measurement-only argument `-MailMeasureHangAfterFirstPage <ms>` blocks the main thread once; the script passes it with `--inject-hang <ms>`. Its only use is to prove that the script fails on a hang.

### Where it runs

On the reference machine of performance.md, on request, one measurement at a time. It needs the screen: a window opens and takes focus. The CI `app` job can do nothing useful yet: its build is unsigned, so it has no sandbox and opens no store. A later scheduled job could build Release signed ad hoc and compare `launch.c100000` against `launch.c1000` as a ratio (0028's kind of budget for a shared runner). Whether a hosted runner can answer the container prompt is unknown.

## 4. Scrolling and SwiftUI's cost per update

### What can be measured honestly now

- SwiftUI's cost per list update, off screen (piece 8). A `MessageListView` is hosted in an `NSHostingView` in a borderless window that is never shown, as `MailWebViewLoadTests` does with the web view. The test opens a `MessageList` on a generated store with 1, 10 or 50 pages, writes as `StoreMeasurementTests` does (a stored body, which updates a page in place; a flag change; a new header, which rebuilds), and after each settled change forces layout (`layoutSubtreeIfNeeded`, `displayIfNeeded`). It reads `MainThreadTime` from the write to the end of layout. The same run without the view gives the model's share; the difference is SwiftUI's copy and diff of `messages` and the `List` update. Assumption to verify: an `NSHostingView` lays out a `List`'s rows in a `swift test` process without a visible window.
- Scrolling, in the app (piece 9). With `-MailMeasure scroll`, after the first row the app scrolls the list down by a fixed distance per display frame, driven by a display link (assumption: `NSView.displayLink(target:selector:)`, macOS 14 and later), through the `NSScrollView` behind the `List` (assumption to verify: SwiftUI's `List` on macOS is backed by one, reachable from the window's views). It stops after 50 pages have loaded through `loadMore()`. It records frame intervals: frames, frames later than 1.5 times the refresh period, the longest frame, the `list.page` times and the hang counts. The window size is fixed at the scene's default (1,000 by 640). The display's refresh rate goes into the name (`scroll.c100000.hz120.…`), so runs on different displays never share a name.
- The reading view, in process (piece 5): `MessageReader` on a store with real body files (newsletters of 1 MB and 5 MB from `GeneratedNewsletter.newsletter(bytes:)` in `Sources/MailMeasurementSupport/GeneratedNewsletter.swift`, which `SanitizerMeasurementTests` uses too, a plain-text message, one with inline images), each opened from the store and once fetched on demand from a fake provider. From `RecordingTracer`: `message.read`, `body.fetch`, `message.parse`, `html.sanitize`, `document.build`. This is the sanitiser as the app runs it, next to the sanitiser alone in `SanitizerMeasurementTests`.
- The web view's load, off screen (piece 8): the documents of piece 5 loaded into `MailWebView.makeWebView` in a borderless window, from `loadHTMLString` to `didFinish`, with the content rules compiled once before.

### What cannot be measured yet

- Real trackpad scrolling: a programmatic scroll has no momentum and may not take AppKit's responsive-scrolling path.
- Frames dropped by the window server or the GPU; Instruments shows them, the app cannot.
- Pixels on screen: every end point is a callback (row appeared, `didFinish`, layout done), at most a frame before the pixels.
- Slower Macs, other displays, iOS, VoiceOver, real mail. One reference machine is all there is: no device lab.

## 5. Commands, and numbers that could get a budget

All opt-in, none in `scripts/check.sh`, all appending to `MAIL_MEASURE_OUTPUT` (or `--json`) in the existing form `{"name":…,"value":…,"unit":…}`.

| Measurement | Command | Needs the screen | Numbers that could later get a budget |
|---|---|---|---|
| Signpost cost | `MAIL_TRACE_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter SignpostCostMeasurement` | no | none: a check that marks cost nothing worth a budget |
| Sanitiser alone | `MAIL_SANITIZER_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter SanitizerMeasurementTests` (gains JSON lines) | no | ratio `sanitizer.newsletter.mb5` against `mb1` (linear time) |
| Reading | `MAIL_READING_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter ReadingMeasurement` | no | absolute `reading.newsletter_mb1.read.median`; ratio mb5 against mb1 |
| Interface off screen | `MAIL_UI_MEASURE=1 [MAIL_UI_MEASURE_COUNT=N] swift test -c release -Xswiftc -enable-testing --filter UIMeasurement` | no (to verify) | ratio `listview.c100000.pages_50.body.main_thread` against `pages_1` (the update must not grow with the pages); absolute `webview.newsletter_mb1.load.median` |
| Launch | `scripts/measure-app.sh launch [--count N] [--runs N] [--cold] [--json PATH]` | yes | absolute `launch.c100000.warm.first_row.median` on the reference machine; ratio `c100000` against `c1000` (launch must not grow with the store); count `hangs.over_250ms` = 0 |
| Scrolling | `scripts/measure-app.sh scroll [--count N] [--runs N] [--json PATH]` | yes | share of frames over budget; count `hangs.over_250ms` = 0 |

Each command is added to CLAUDE.md's "Build and test" list, and described in performance.md, by the piece that adds it.

## 6. Pieces

In order. "After" means merged first. Pieces that touch the same file never run in parallel: `Package.swift`, CLAUDE.md and performance.md are the files most of them share. Only one piece that needs the screen runs at a time on the owner's machine, and never while another measurement runs.

Pieces 1-5 are done; their short descriptions stay because later pieces refer to them. Review fixes after them: #114 and #116.

1. **Trace interface.** Done in #109. `MailTrace` (`Tracer`, `TracePoint` with every point of section 1, `TraceInterval`, `NoTracer`, `RecordingTracer`, `MeasurementLine`) and `MailTraceSignpost` (`SignpostTracer`), unit tests, and the opt-in signpost cost measurement (`SignpostCostMeasurement`). No call sites.
2. **Hang watchdog.** Done in #110, fixed in #114. `HangWatchdog` (section 2) and `HangWatchdogTests`, with a manual clock and probe.
3. **Marks in the core and the app model.** Done in #111, fixed in #114. The `tracer` parameters (`SyncEngine.init`, `SyncContext`, `MailEngine.init`, `MailAppEnvironment.tracer`, `MessageList.init`, `MessageReader`) and every mark of section 1 outside `MailAppUI`, tested with `RecordingTracer` in `TraceMarkTests` and `SyncTraceTests`. `MailAppUI` depends on `MailTraceSignpost` since this piece, so piece 6 leaves `Package.swift` alone.
4. **Measurement support and the fixture store.** Done in #113. The portable target `MailMeasurementSupport` (`MeasurementReport` writing through `MeasurementLine`, `SeededGenerator`, `HeaderFactory`, the store generator, peak memory, `ProcessorTime`, `MainThreadTime`), moved out of `StoreMeasurementTests.swift` unchanged; the generate-only `StoreFixtureTests` (`MAIL_STORE_FIXTURE=<directory>`, count from `MAIL_STORE_MEASURE_COUNT`); JSON lines for `SanitizerMeasurementTests`.
5. **Reading measurement.** Done in #115. `ReadingMeasurementTests` (opt-in, `MAIL_READING_MEASURE=1`) as in section 4; the newsletter generator moved to `GeneratedNewsletter` in `MailMeasurementSupport`.
6. **The app's own marks and its measurement mode.** `SignpostTracer` in `MailAppEnvironment.live`; `launch`, `launch.window`, `list.first_row`, `rules.compile` and `webview.load` (a `didFinish` in `MessageNavigationDelegate`, calling `MessageReader.rendered(_:)`); the watchdog in Debug builds (`App/MailApp/MailApp.swift`, `MailAppScene.init`); `MeasurementLaunch` (portable parsing, unit-tested) and the measurement mode of section 3 (store location, no sync, inbox selected, JSON lines on standard output, quit, the injected hang).
   Added after the review of pieces 1-5:
   - The hang watchdog's `Logger` line of section 2 (subsystem the bundle identifier, category `hangs`, the duration only), in `MailTraceSignpost`. Pieces 1-5 did not build it: `HangWatchdog` reports only through its tracer (`hang`, `hang.ongoing`). And in the measurement mode, the watchdog's summary (`HangWatchdog.summary`: `longWaits`, `hangs`, `longest`) as the JSON lines of section 2 (`…hangs.over_100ms`, `…hangs.over_250ms`, `…hangs.longest`; sections 3 and 5 use `hangs.over_250ms`), which no code writes yet.
   - What ends `launch`. `sidebar.shown` is sent by `AppModel.markSidebarShownOnce()` straight to `environment.tracer`; that method, its flag `markedSidebarShown` and `environment` are not public, so `MailAppUI`, where `launch` begins (`MailAppScene.init`), has no signal to end it on. And `markSidebarShownOnce()` marks nothing while there is no account, so with no account (a first launch, or a store that could not be opened) `sidebar.shown` never comes and `launch` would never end. Requirement: piece 6 defines what ends `launch` both with accounts and with none, so that every launch ends its interval once, and tests both cases.
   - A `message.open` that no `didFinish` ends. `MessageReader.read(_:images:keepShowing:)` begins one for every read, and once the read's document is loaded only `rendered(_:)` (or the next read) ends it. But `ReadingView` makes a new `MessageWebView`, whose `makeNSView` loads the document, only when its `WebViewIdentity` (the message and `remoteImagesLoaded`) changes; `updateNSView` loads nothing, so no `didFinish` follows. Two paths in the code begin an interval that nothing ends then: (1) a read with `keepShowing: true` whose result has the identity already shown: in the model, `loadRemoteImagesOnce()` (images `.allowed`) and then `alwaysLoadRemoteImages()`, whose `setSenderAllowsRemoteImages(true)` reads again with the sender's setting, now `.allowed` too. In the app the notice hides both buttons once remote images are shown (`imagesBlocked` is false), so this needs both pressed while it shows them, the setting stored after the one-time read was rendered. (2) A message with a document while the content rules failed to compile (`ruleListFailure`): no web view is made. Either interval stays open until the next read (another selection, none, or the reader going away) ends it as replaced (value 2), with a duration that means nothing. Requirement: such an interval is ended when its document is already shown or is not loaded, or is not begun; a test of each of the two paths shows its `message.open` ended other than as replaced (or none begun) before the next read.

   Files: `App/MailApp/MailApp.swift`, `Sources/MailAppModel/MailAppEnvironment.swift` (`startsSync` settable from `MailAppUI`), `Sources/MailAppUI/MailAppScene.swift`, `Sources/MailAppUI/MainView.swift`, `Sources/MailAppUI/MessageListView.swift`, `Sources/MailAppUI/ReadingView.swift`, `Sources/MailAppUI/MessageWebView.swift`, `Sources/MailAppUI/MailWebView.swift`, new `Sources/MailAppModel/MeasurementLaunch.swift`, new `Tests/MailAppModelTests/MeasurementLaunchTests.swift`; added after the review of pieces 1-5: `Sources/MailTraceSignpost/` and `Tests/MailTraceSignpostTests/` (the `Logger` line), and, where the two requirements above are met in the model, `Sources/MailAppModel/AppModel.swift`, `Sources/MailAppModel/MessageReader.swift` and `Tests/MailAppModelTests/TraceMarkTests.swift`. After 2 and 3; parallel with 4 and 5. Done: `scripts/check.sh` passes; `swift test --filter MeasurementLaunchTests` passes; `MAIL_WEBVIEW_TESTS=1 swift test --filter MailWebViewLoadTests` passes (WebKit, no screen); CI's `app` job passes. Screen: no.
7. **Launch measurement.** `scripts/measure-app.sh launch` as in section 3. Files: new `scripts/measure-app.sh`, CLAUDE.md, docs/performance.md. After 4, 5 and 6. Done: `scripts/measure-app.sh launch --count 2000 --runs 3 --json $OUT` exits 0 and `$OUT` holds `launch.c2000.warm.first_row.median` and `launch.c2000.warm.hangs.over_250ms` with value 0; `scripts/measure-app.sh launch --count 2000 --runs 1 --inject-hang 400` exits non-zero and names the hang. Screen: yes; the owner allows Terminal into the container once.
8. **Interface off screen.** `UIMeasurementTests` in `MailAppUITests` (opt-in, `MAIL_UI_MEASURE=1`): the list view's updates and the web view's loads of section 4, with the watchdog.
   Added after the review of pieces 1-5: helpers this needs live in the `MailAppModelTests` test target, which `MailAppUITests` cannot import (a test target cannot import another). Of those, its description needs: `StoreMeasurementTests.openList(_:_:pages:)` (a list with N pages loaded) with `pageSize` and `additionalCharsets`, and `StoreMeasurementTests.waitUntil(failure:_:)` (waiting for a change to settle) with `waitLimit`, `WaitFailed` and the private `Waiter`; for the web view's documents, `ReadingMeasurementTests.inputs()` with `Input`, `newsletter(megabytes:)`, `plain(kilobytes:)` and `inlineImages(_:kilobytes:)`, and `ReadingTests.wire(_:)`, which they call. They move into `Sources/MailMeasurementSupport/` unchanged, and the existing tests call the moved code. Not needed: `measureWrites` and `measureBodies` are measurements with their own reports; their writes are `MailDatabase` calls (`writeMessages` with `HeaderFactory` headers, `applyFlagChanges`, `recordBodyStored`) that this test makes itself once it depends on `MailStore` and `MailMeasurementSupport`. To know before moving: `openList` calls `MessageList.init`, which is internal (`StoreMeasurementTests` reaches it through `@testable import MailAppModel`); `openList` and `waitUntil` use Swift Testing (`#require`, `Issue.record`), which no target in `Sources/` imports yet; `additionalCharsets` uses `SystemCharsetDecoder` (`MailContentApple`); and `MailMeasurementSupport` depends only on `MailModel`, `MailStore` and `MailTrace`. Piece 5 gets its documents by reading those inputs through `AppModel` from a fake server (`Servers` and `TemporaryDirectory` in `Tests/MailAppModelTests/Harness.swift`, the same target), and `ReadingMessage.init(_:)` is internal: how this piece makes the documents decides whether those move too.
   Files: `Package.swift` (`MailAppUITests` gains `MailMeasurementSupport`, `MailStore`, `MailModel`, `MailTrace`; `MailMeasurementSupport` gains what the moved code needs), new `Tests/MailAppUITests/UIMeasurementTests.swift`, CLAUDE.md, docs/performance.md; added after the review of pieces 1-5: new files in `Sources/MailMeasurementSupport/` (the moved helpers), `Tests/MailAppModelTests/StoreMeasurementTests.swift`, `Tests/MailAppModelTests/ReadingMeasurementTests.swift` and `Tests/MailAppModelTests/ReadingTests.swift` (calling the moved code), and `Tests/MailAppModelTests/TraceMarkTests.swift` (which calls `ReadingTests.wire(_:)`). After 6 and 7 (CLAUDE.md, performance.md). Done: `scripts/check.sh` passes; the interface command with `MAIL_UI_MEASURE_COUNT=2000 MAIL_MEASURE_OUTPUT=$OUT` exits 0 and `$OUT` holds `listview.c2000.pages_1.body.main_thread.median`, `listview.c2000.pages_10.body.main_thread.median`, `webview.newsletter_mb1.load.median`, and no hang. Screen: no, if the assumption of section 4 holds; if not, it needs the screen and the piece says so.
9. **Scrolling measurement.** The scroll driver of section 4 and `scripts/measure-app.sh scroll`. Files: new `Sources/MailAppUI/MeasurementScroll.swift`, `Sources/MailAppUI/MessageListView.swift` (hook only), `scripts/measure-app.sh`, CLAUDE.md, docs/performance.md. After 7 and 8. Done: `scripts/measure-app.sh scroll --count 20000 --runs 3 --json $OUT` exits 0, and `$OUT` holds `scroll.c20000.hz<rate>.frames`, `…frames_over_budget`, `…longest_frame` and `…hangs.over_250ms`, with 50 pages loaded (`…pages` = 50). Screen: yes.
10. **Take the numbers.** On the reference machine, quiet as performance.md requires, every command of section 5 twice, one at a time, at 100,000 messages (launch also at 1,000, for the ratio). performance.md gets the numbers, the machine, the loads, what they show and what they do not, and which numbers held between the runs (the candidates of section 5; no budget set). Files: docs/performance.md. After 9. Done: `scripts/check.sh` passes and `git diff --stat` shows only docs/performance.md. Screen: yes.

## 7. Alternatives considered

- **XCTest performance metrics** (`XCTApplicationLaunchMetric`, `XCTOSSignpostMetric` over our own signposts, in a UI test target): Apple's own, local, no licence question. Not now: the project has no test target, UI tests need the automation permission, the numbers come out of an `.xcresult` that needs converting, and each run is slower. It could replace `scripts/measure-app.sh` later and would reuse the signposts unchanged. Assumption to verify: Apple's scrolling metrics are for iOS only.
- **MetricKit**: on the device, sends nothing itself. But it hands over daily aggregates, mostly for apps distributed through the App Store or TestFlight (assumption), so it cannot measure a run on request. Worth a look after release for users' hangs; that would collect data about use, so it needs a record.
- **Instruments and `xctrace`**: the tool for looking (Hangs, Points of Interest, SwiftUI, Time Profiler; assumption: all on Xcode 27). `xctrace record` and `export` could extract the signposts without an in-app recorder, but export is XML to parse and recording disturbs the run. Kept for analysis, not for the numbers.
- **Third-party monitoring SDKs** (Sentry, Firebase Performance and the like): they send data off the device. Excluded by the hard constraint.
- **package-benchmark** (Apache-2.0): good for micro-benchmarks of the core; adds a dependency for what the existing measurement tests already do. Not now.
- **A run-loop observer instead of the watchdog**: free while idle and Apple-only. It cannot report a hang while it lasts, and it counts a busy loop that never sleeps as a hang. A candidate if hangs are ever checked in Release builds.
- **A global tracer**: simpler call sites, but parallel tests would see each other's marks.
- **The store kept by `MAIL_STORE_MEASURE_KEEP=1`** for launch: it holds the measurement's writes and body records without files. A generate-only fixture is cleaner.

## 8. Open questions

For the coordinator:

1. `Package.swift` is touched by pieces 1, 3, 4 and 8, and CLAUDE.md and performance.md by 1, 4, 5, 7, 8 and 9. The order above keeps them apart. Should the coordinator instead allow parallel pieces that only add separate entries to these files, merging them by hand?
2. Measurement switches (`-MailMeasure …`) in every build, Release included, so that Release is what is measured. They only change where the store is and turn sync off. Accept, or ask the owner (question 3 below)?
3. Thresholds: 100 ms (long wait) and 250 ms (hang), watchdog interval 50 ms. Accept?
4. Should the store's own fetches (`MailStore` observations) be marked too? That would make `MailStore` depend on `MailTrace`. Recommendation: not now.
5. 0028 is Accepted in this tree (`docs/decisions/0028-performance-budgets.md`, and the index says the same). Nothing left to update.
6. A later scheduled CI job could run the launch ratio (`c100000` against `c1000`) on a hosted runner, if the container prompt and the screen allow it there. Try it after piece 10?

For the owner (each would need a decision record if decided yes):

1. Hang checks in Release builds for users: the watchdog's wake-ups, or a run-loop observer, logging hangs on the Mac only. Recommendation: not now, Debug and measurement runs only. A yes needs a record (lasting on-device diagnostics in the shipped app).
2. Should the app reopen the mailbox selected last when it launches? Today it opens on the sidebar, so a user's launch ends there; the measurement selects the inbox itself. This is a product decision; a small one, which the owner may settle without a record.
3. If the owner does not want measurement switches in shipped builds (coordinator question 2), a separate measurement build is needed, and with it a record on what the shipped app may contain.
4. Practical, no record: measurements that need the screen run on the owner's machine with the owner present, the first one asking to allow Terminal into the app's container (0022).
