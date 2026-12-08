# CLAUDE.md

Rules for agent sessions working on this repository.

## Read first

1. This file.
2. [ROADMAP.md](ROADMAP.md): where the project is and what comes next.
3. The index in [docs/decisions/README.md](docs/decisions/README.md), then the records relevant to your task.

Accepted decision records bind all work. Proposed records are recommendations only and do not bind; do not treat them as settled, and do not build on them in ways that would be hard to undo without saying so.

## Language

English for code, comments, docs, commit messages and pull requests.

## Process

- Hosted on GitHub. One pull request per piece of work.
- The owner approves only architectural and key product decisions, and does so through decision records (only the owner sets a record to Accepted or Rejected).
- Everything else the coordinator decides, and merges after checks and review pass.
- After merging a pull request, the coordinator may delete that pull request's remote branch (`git push origin --delete <branch>`) without asking. This covers only branches of pull requests the coordinator itself opened and that GitHub shows as merged; never `main`, and never anyone else's branch.
- The coordinator may file GitHub issues for findings it does not fix, without asking.
- Do not push or open pull requests until the GitHub remote exists.
- To change an accepted decision, write a new record that supersedes it; never edit the old decision.
- A roadmap stage is finished only when the absolute performance budgets of 0028 have been measured on the reference machine and `docs/performance.md` updated. A broken budget is a regression: fix it, or supersede the number with a new record.

## Roadmap rules

- ROADMAP.md holds outcomes only: no library names, file names or implementation detail.
- The coordinator rewrites it after each iteration; finished stages collapse to one line.
- If it contradicts an accepted decision record, the record wins.

## Plans

- A detailed plan for a stage is written when that stage starts, not before.
- It lives in the pull request or in a `docs/plans/` file, and is deleted when the stage is finished.
- Conclusions that should outlast the stage go into a decision record.

## Hard constraints

- No project-run server of any kind (0001).
- Network calls go to exactly two destinations: the user's mail providers, and the user's own iCloud account for settings and Keychain sync (0010, 0012). Mail content never goes to iCloud. No analytics, no telemetry, no crash reporting services.
- Multi-account from the start: nothing may assume a single account (0011).
- No GPL or AGPL dependencies (0003).
- Every new dependency needs a licence check, recorded in its pull request.
- All functionality stays free; only cosmetics may be paid (0003).
- Core targets (everything except Apple-only adapters and UI) must build and pass their unit tests on Linux; Apple-only APIs go behind an interface implemented in Apple-only code (0017).

## Build and test

- One command validates everything: `scripts/check.sh`. It runs, in order, a strict format lint (`swift format lint`), a check that the app project's `Package.resolved` is identical to the package's, `swift build` and `swift test`, and stops at the first failure.
- CI runs the same script, and so does the orchestrator's test gate (`.claude/test-command`). Every pull request must pass it.
- A Linux CI job (`linux`) builds and tests the package on every pull request; the format lint runs only on macOS.
- A CI job (`app`) builds the macOS app with `xcodebuild` on every pull request; it is not run locally by default.
- Run a single test with `swift test --filter <name>`.
- Unit tests never wait for wall-clock time: code that waits takes a clock (the sync engine takes a `SyncClock`; its tests use `ManualSyncClock` and advance it).
- `scripts/integration.sh` runs the checks that need a real mail server (IMAP and SMTP submission); it is not part of `scripts/check.sh` and CI runs it as a separate job. It needs Homebrew Dovecot (`brew install dovecot`).
- The Keychain credential store's tests are opt-in and never part of `scripts/check.sh` (they write to the login keychain of the machine running them): `MAIL_KEYCHAIN_TESTS=1 swift test --filter MailCredentialsKeychainTests`.
- The web view's load tests are opt-in and never part of `scripts/check.sh` (they start WebKit's processes and load pages from local test servers): `MAIL_WEBVIEW_TESTS=1 swift test --filter MailWebViewLoadTests`.
- The system charset decoder's large hostile-input tests are opt-in and never part of `scripts/check.sh`: `MAIL_CHARSET_STRESS=1 swift test --filter SystemCharsetDecoderStressTests`.
- The message writer's 50 MB attachment test is opt-in and never part of `scripts/check.sh` (a few-megabyte run of the same checks is): `MAIL_WRITER_LARGE=1 swift test --filter MessageWriterLargeAttachmentTests`.
- The HTML sanitiser's measurements are opt-in and never part of `scripts/check.sh` (they print how long sanitising newsletters of 1 MB and 5 MB and hostile shapes takes, in a release build): `MAIL_SANITIZER_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter SanitizerMeasurementTests`. `MAIL_SANITIZER_MEASURE_COUNTS` sets the hostile shapes' repetition counts (default `max/2,max`); `MAIL_SANITIZER_MEASURE_MEMORY=shape:size` also measures the peak memory of one input (run one per process), with the node limit `MAIL_SANITIZER_MEASURE_LIMIT` (none by default); `MAIL_MEASURE_OUTPUT=file` also appends every number to `file` as one JSON object per line (names starting with `sanitizer.`).
- The tracer's cost measurement is opt-in and never part of `scripts/check.sh` (it prints how many nanoseconds a mark costs through the no-op tracer and the signpost tracer while nobody records, in a release build): `MAIL_TRACE_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter SignpostCostMeasurement`.
- The local store's and message list's measurements are opt-in and never part of `scripts/check.sh` (they build a generated store in a temporary directory and print how long opening it, the list's pages, the sidebar and sync's writes with the list open take, in a release build): `MAIL_STORE_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement`. `MAIL_STORE_MEASURE_COUNT` sets the number of messages (default 100,000); `MAIL_MEASURE_OUTPUT=file` also appends every number to `file` as one JSON object per line; `MAIL_STORE_MEASURE_KEEP=1` keeps the store and prints where it is.
- The store fixture is opt-in and never part of `scripts/check.sh` (it builds the store measurement's generated store, measures nothing, and leaves it as `<directory>/mail.sqlite` for measurements that open a store as the app does; it fails if that file exists): `MAIL_STORE_FIXTURE=<directory> swift test -c release -Xswiftc -enable-testing --filter StoreFixture`. `MAIL_STORE_MEASURE_COUNT` sets the number of messages (default 100,000). Remove the directory when done.
- The reading measurement is opt-in and never part of `scripts/check.sh` (it syncs generated messages from an in-process fake server into a temporary store and prints how long opening them in the reading view's model takes, from the store and fetched on demand, split into the body, parsing, sanitising and building the document, in a release build): `MAIL_READING_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter ReadingMeasurement`. `MAIL_MEASURE_OUTPUT=file` also appends every number to `file` as one JSON object per line.
- `scripts/measure-first-sync.sh [count]` measures a first and a repeated sync of the command-line client (release build) on a generated mailbox of `count` messages (default 50,000) in a local Dovecot (options: `--mailboxes N` spreads them over N mailboxes, `--bodies` also times the download of every body, `--tls` connects over implicit TLS, trusting the test server's certificate through a setting only the test build has, `--json PATH` or `MAIL_MEASURE_OUTPUT` appends each number as a JSON line). Heavy: run only on request, never from `scripts/check.sh` or `scripts/integration.sh`.
- The ratio budgets of 0028 are listed once, in `docs/performance-budgets.txt`. `swift run performance-budgets [--only PREFIX] FILE...` compares them with measurements' JSON lines (a name given twice takes its last line), prints each ratio with its bound and PASS or FAIL, and exits non-zero when one is broken or a number it needs is missing; its unit tests are part of `scripts/check.sh`. `scripts/performance-budgets.sh store|sync OUTDIR` measures one part at the record's sizes, compares it and, on a failure, measures it once more; a measurement that fails or reaches its time limit passes nothing (heavy: run only on request). The scheduled workflow `performance-budgets.yml` runs it (store part nightly on Linux, first-sync part weekly on macOS, both on pull requests that change the job, its table, its tools, the measurements or the package's manifest); it never blocks merging, and a scheduled or manual run in which a part does not pass (a budget broken twice, a part not measured or timed out) opens an issue saying which, or comments on the open one. Absolute budgets are not checked there.
- `scripts/mail-test-server.sh start|stop` runs a throwaway Dovecot as the current user on free localhost ports, serving IMAP and SMTP submission (plaintext, implicit TLS and STARTTLS; submitted mail lands in the recipient's INBOX through a local relay), and prints its connection details as shell-quoted, exported variables for `eval` or `source` (usage and observed server behaviour at the top of the script). `stop` stops everything `start` started and removes only directories that `start` created.
- New validations are added to `scripts/check.sh`, not run as ad-hoc commands.
- `scripts/check.sh` stays fast: format lint, build and unit tests only. Heavy checks (simulators, UI tests, device runs) never go into it and are not run locally by default; they run in CI or as a separate step on request.
- The format lint covers only the paths listed in `scripts/check.sh`. When a new source folder is added (for example app targets), add it to that line in the same pull request.
