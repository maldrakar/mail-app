# Stage 2 plan: read mail on macOS, and act on it

Working plan for stage 2 (ROADMAP.md). Written when the stage started; deleted when it ends (CLAUDE.md, "Plans"). Conclusions that must outlast the stage go into decision records, not here.

Scope (the owner's): one macOS app window with accounts (app password only), mailbox list, a flat message list, a reading view, attachments opened and saved; mark read/unread, flag, move, delete, sent to the server (0020); opening a message in the app marks it read at once. The command-line client gains reading (0021) and the same actions (0014, 0020). Not in scope: compose, search, a unified inbox, notifications, OAuth, a shared store between app and command-line client (0019: no team yet).

Binding records: 0009, 0011, 0014, 0015, 0017, 0018, 0019, 0020, 0021, 0022. 0020 was accepted by the owner on 2026-12-05; pieces D1 to D3, F2 and J build on it.

## Rules for every piece

- One pull request per piece; `scripts/check.sh` passes on macOS and the `linux` CI job passes, except where a piece says otherwise.
- Core targets stay portable (0017): no Apple-only API outside `MailCredentialsKeychain` and the new Apple-only UI target; the portable view-model target is core for this purpose.
- Network only to the user's mail servers; no telemetry, no other host, not even for fonts or images in the app (CLAUDE.md, 0001).
- Nothing assumes one account (0011): every API that reads or acts names the account, directly or through the message.
- Unit tests never wait for wall-clock time (`ManualSyncClock`, injected clocks).
- A new dependency has its licence checked in its pull request; no GPL or AGPL (0003).
- Each piece updates `docs/cli.md` and `docs/known-limitations.md` for what it changes; K only checks them.
- A new test target that needs the test server must also be added to `scripts/integration.sh`, which runs each suite separately and fails a suite that was skipped.

## Resources on a developer's machine

- **The app's container and Keychain items.** Every build of the app has the same bundle identifier, so every worktree's app shares one sandbox container and one set of Keychain items. Only one piece at a time may run the app (G, H, I, J). Building with `xcodebuild` alone is safe in parallel but heavy; the coordinator runs at most one Xcode-building piece at a time.
- **The test server.** `scripts/integration.sh` starts its own Dovecot on free ports and its header says several copies can run at once, so it is not exclusive. It is heavy (a cold debug build took about 9 minutes): run at most one integration piece at a time (C, D2, D3, F2).
- **The login keychain.** Only the opt-in Keychain tests and the app touch it; no piece runs `MAIL_KEYCHAIN_TESTS=1` while an app-running piece runs.

## Pieces

### A. Message reading in the core (done)

- Outcome: a new portable module `MailContent` parses a stored raw message, mapped rather than loaded (0021): decoded headers, the body to show (HTML of an alternative, else text, format=flowed), inline parts by Content-ID, attachments with name, type and size decoded only on request, nested messages as attachments. Charset and header-text decoding move there from `MailIMAP`; `MIMEStructure` moves to `MailModel`.
- Touches: `Package.swift`; new `Sources/MailContent`, `Tests/MailContentTests`; `Sources/MailIMAP/Charset.swift`, `HeaderText.swift`, `MIMEStructure.swift`, `FetchAssembly.swift` (moved or re-pointed); `Sources/MailModel`; the known limitation "The MIME structure type lives in the IMAP module" is removed.
- Depends on: nothing. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailContentTests` covers base64 and quoted-printable, an alternative choosing HTML, text only, format=flowed with DelSp, `cid:` lookup, attachment listing without decoding, a nested `message/rfc822`, limits on depth, part count and header size each hit by a test message, a truncated message and a missing boundary shown as text, an unknown charset going through the charset interface; the stored `MIMEStructure` blob of stage 1 still decodes (a fixture written by the old code).
- Constraints: no Apple API in `MailContent`; charsets beyond the built-in tables go through an interface with an Apple implementation in Apple-only code (met: `SystemCharsetDecoder` in the Apple-only `MailContentApple`, used by the app and the command-line client). Settles 0021's open point on which multi-byte charsets Foundation decodes on Linux: the `linux` job runs a test per charset (ISO-2022-JP, Shift_JIS, GB18030, Big5, EUC-KR) and the result is written in the pull request and in `docs/known-limitations.md`.
- Exclusive: none.

### B. HTML sanitiser (done)

- Outcome: `MailContent` turns a message's HTML into sanitised HTML with the allow-list of 0021, taking the remote-image choice as input and reporting whether remote images were removed.
- Touches: `Package.swift`, `Package.resolved` (SwiftSoup, pinned `exact:` like swift-nio-imap); `Sources/MailContent` (new files only); `Tests/MailContentTests`.
- Depends on: A. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailContentTests` covers, each with an input and the exact expected output or a property checked on the output: `<script>`, `on*` attributes, `javascript:` and `data:text/html` links, `<iframe>`, `<object>`, `<embed>`, `<form>`, `<meta http-equiv=refresh>`, `<base>`, `<link>`, `srcset`, `background=`, CSS `url()`, `@import` and `image-set()` in `style` attributes and `<style>`, SVG with script or `xlink:href`, `cid:` and `data:image/*` images kept, http(s) images removed and their places marked when off, kept when on while every other remote load is still removed, links limited to http, https and mailto, malformed and deeply nested HTML not crashing, a known mutation-XSS sample (`<noscript>`/`<svg>` nesting) yielding no script; and the CSS fixtures the stage 1 corpus lacks.
- Constraints: licence check of SwiftSoup (MIT) and of everything it pulls in, in the pull request. Settles 0021's two SwiftSoup open points: the `linux` job on Swift 6.2 passing is the first; the second is a measurement (not a timed test) of sanitising a 1 MB and a 5 MB newsletter on macOS, release build, written in the pull request.
- Exclusive: none.

### C. Provider write operations (done)

- Outcome: the provider interface can add and remove flags and keywords, move messages (returning new identifiers when the backend reports them) and remove messages for good, each with the mailbox validity (0020's interface bullet; needed whatever the owner decides on the rest of 0020). The IMAP provider implements them; the fakes support them.
- Touches: `Sources/MailProvider/MailProvider.swift` (+ new result types); `Sources/MailIMAP/IMAPConnection+Operations.swift`, `IMAPConnection.swift`, `ResponseBridge.swift`, `IMAPResults.swift` (SELECT, UID STORE, UID MOVE, UID COPY, UID EXPUNGE, COPYUID and the untagged expunge/VANISHED answers while selected read-write); `Sources/MailProviderIMAP`; `Sources/MailProviderTestSupport` (both files); `Tests/MailIMAPTests`, `Tests/MailProviderIMAPTests`, `Tests/MailProviderTests`, `Tests/MailIMAPIntegrationTests`, `Tests/MailProviderIntegrationTests`; `scripts/mail-test-server.sh` if needed (below). Must not touch the files A moves.
- Depends on: nothing. Not blocked. Merge after A if both are open (both touch `MailIMAP`).
- Done check: `scripts/check.sh`; `swift test --filter MailIMAPTests`, `--filter MailProviderIMAPTests`, `--filter MailProviderTests` cover, on the scripted servers: a write opens the mailbox read-write (SELECT) and a later read in the same session still works; STORE sends `+FLAGS`/`-FLAGS`, never a whole set; MOVE with UIDPLUS returns the new UIDs from COPYUID; without MOVE, COPY then `+FLAGS (\Deleted)` then `UID EXPUNGE` of exactly those UIDs; with neither MOVE nor UIDPLUS the source stays marked deleted and no plain EXPUNGE is ever sent; remove-for-good uses `UID EXPUNGE`, and without UIDPLUS leaves the message marked deleted and says so in its result; a changed validity fails with the validity error before any write; a NO on each command; a connection dropped after the command is sent and before its answer surfaces as a failure that is distinguishable from a refusal (the "lost answer" D2 needs). The fake server applies each operation, records it as a `Call`, and can script "applied, answer lost" for each. `scripts/integration.sh` passes, with new tests against Dovecot: flag add/remove leaves other flags, MOVE returns UIDs that FETCH confirms, remove-for-good leaves other clients' `\Deleted` messages alone, and the COPY fallback run against a server that does not advertise MOVE (Dovecot's `imap_capability` setting, added to `scripts/mail-test-server.sh` as an option).
- Constraints: interface names not in IMAP's terms (0005); every operation is safe to repeat (0020's lost-answer rule).
- Exclusive: the integration run (heavy).

### D1. Pending operations in the store

- Outcome: a schema migration and store API by which one transaction changes a message locally and queues the operation; every sync write re-applies pending operations on top; dropping an operation undoes it and its dependants and records the undone actions for reporting.
- Touches: `Sources/MailStore/Schema.swift` (migration v4), `MailDatabase.swift`, `Rows.swift`, `StoreTypes.swift`, a new `MailDatabase+Operations.swift`; `Sources/MailModel/Message.swift` (UID becomes optional on a stored message); every user of a stored message's UID in `MailSync`, `MailEngine` and `MailCLI` (compile fixes only); `Tests/MailStoreTests`.
- Depends on: 0020 (accepted). Not blocked. Not with E2 (both add a migration).
- Done check: `scripts/check.sh`; `swift test --filter MailStoreTests` covers: v4 migrates a v3 database with messages and stored bodies, keeping ids, bodies and the body-garbage triggers working; a message row with no UID in its mailbox is allowed, and two such rows in one mailbox too; an identifier is stored only with its validity; recording an action changes the row and queues the operation atomically (a failing write leaves neither); flag actions on one flag of one message merge into the last action; each sync write (`writeMessages`, `applyFlagChanges`, `removeMessages`, `resetMailbox`) on a message with a pending operation keeps the local change; dropping an operation restores the recorded flags, puts a moved message back in its source, deletes the row of a message gone from the server, drops every later operation on the same message newest first in the same transaction, records each undone action with its message, and marks the messages for a targeted re-fetch; the unchanged-mailbox count and stored-UID ranges ignore rows without a UID; unread counts follow the local state.
- Constraints: a migration is never edited once merged; SQLite cannot drop `NOT NULL` from `message.uid`, so v4 rebuilds the table and must recreate its indexes and the body triggers (larger than it looks). Changes the store's statement that only sync writes mail data.
- Exclusive: none.

### D2. Sync sends the queue

- Outcome: the syncing process sends pending operations in order, per account, before each pass and as soon as an action is recorded, following every rule of 0020; the target mailbox's sync resolves moved messages; targeted re-fetches ignore the unchanged shortcut and the new-mail floor.
- Touches: `Sources/MailSync` (a new `AccountSyncer+Operations.swift`, plus `AccountSyncer.swift`, `AccountSyncer+Mailbox.swift`, `SyncEngine.swift`, `SyncStatus.swift`); `Tests/MailSyncTests`.
- Depends on: C, D1. Not blocked (0020 accepted).
- Done check: `scripts/check.sh`; `swift test --filter MailSyncTests` covers at least 0020's list, each as its own test: a pass between action and send does not undo the action; a crash after each step of a move (the engine rebuilt on the same on-disk store, the fake server unchanged) resumes without loss; a lost answer to a move with the message still in the source repeats it, and with it gone the target's sync finds it; two copies with one Message-ID in the target, where only the one at or above the recorded next identifier is taken; a refusal restores and reports; a chain (move then flag then move) waits behind the move and is dropped as a whole, newest first; a message deleted elsewhere loses its row and is reported; source or target mailbox gone, or validity reset, reported and repaired as 0020 says. Also: flags sent as additions and removals; the merged last action is sent even when it matches the server; nothing is expunged without proof; a failure that may pass retries with the usual backoff and one that needs the user waits; delete in an account with a Trash role moves there, in Trash removes for good, with no Trash role is refused by the core.
- Constraints: open point to settle here: the syncing process is woken at once by an action in its own process, but a `mark` from another process (a `sync --watch` running) would wait for the next periodic pass (5 minutes): choose a portable way (for example a cheap check of the queue on the sync clock) and test it with `ManualSyncClock`.
- Exclusive: none (unit tests only); D3 adds the server run.

### D3. Engine actions

- Outcome: `MailEngine` offers the actions (mark read/unread, flag/unflag, move, delete, delete for good with confirmation) by message id, the undone-action report as an observable list, pending and failed operations in its status, and "send now" for a process that holds the lock but has not started sync.
- Touches: `Sources/MailEngine` (new `MailEngine+Actions.swift`, `MailEngine.swift`); `Tests/MailEngineTests`, `Tests/MailEngineIntegrationTests`; the account Trash setting (0020) if no store column exists yet (then also `MailStore`; not with E2).
- Depends on: D2, E1. Not blocked (0020 accepted).
- Done check: `scripts/check.sh`; `swift test --filter MailEngineTests` covers each action on two accounts at once, the Trash rules, the report of undone actions, actions refused for an unknown or removed account. `scripts/integration.sh` passes with new `MailEngineIntegrationTests` against Dovecot: mark read, flag, move and delete each reach the server (checked with a separate IMAP session), a move whose target sync resolves the new UID, delete to Trash, delete for good only after confirmation.
- Constraints: Gmail's delete must be a move to the Trash-role mailbox (0020); confirming it on a real Gmail account is a check the owner allowed the coordinator to run after D3 (questions below).
- Exclusive: the integration run.

### E1. Engine set-up for interactive clients (done)

- Outcome: the "one syncing process" lock (0018) moves from the command-line client into the core and is taken by whatever starts sync; the store and engine can be opened without blocking the caller's thread.
- Touches: `Sources/MailCLI/DataDirectory.swift` (lock removed, uses the core's), `Sources/MailEngine` (new `DataDirectoryLock`, an async open), `Sources/MailStore/MailDatabase.swift` (async open, if done there); `Tests/MailEngineTests`, `Tests/MailCLITests`; `docs/known-limitations.md` ("Two syncing engines on one store", "Opening the database can block").
- Depends on: nothing. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailEngineTests` covers: a second `start()` on the same data directory in another engine fails with a busy error and the first keeps running; a non-syncing engine on the same directory reads and fetches bodies on demand; the lock is released on `stop()` and on deinit; the async open returns while another connection holds a write transaction (test with a short busy timeout) without blocking the calling actor. `swift test --filter MailCLITests` passes unchanged in behaviour (`busy` errors and exit statuses as documented in `docs/cli.md`).
- Constraints: `flock` is portable; no Apple API. The lock still holds only on a local disk.
- Exclusive: none.

### E2. Reading a message through the engine (done)

- Outcome: `MailEngine` returns a readable message by id (fetching the body on demand, through A and B) with sanitised HTML for a given remote-image choice, opens an attachment as a stream or saves it to a file, and keeps the per-sender remote-image opt-in.
- Touches: `Sources/MailEngine` (new `MailEngine+Reading.swift`), `Package.swift` (`MailEngine` depends on `MailContent`), `Sources/MailStore` (migration for the opt-in list; not with D1 or D3); `Tests/MailEngineTests`, `Tests/MailStoreTests`.
- Depends on: A, B. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailEngineTests` covers: a stored message read without network; a missing body fetched on demand and then read; remote images removed by default and kept for an opted-in sender, the opt-in surviving a reopened store; an attachment saved to a file byte-exact and owner-only, never overwriting an existing file; a message too large or malformed read as 0021 says; reading works in a non-syncing engine.
- Constraints: open point settled here: the opt-in is keyed by sender address across accounts (recommended) or per account; record which in the pull request. It is a setting that 0010 will sync later; no iCloud now.
- Exclusive: none.

### F1. Command-line client: reading (done)

- Outcome: `show` gains text and sanitised HTML output (`--remote-images` to keep them), and the client lists attachments and saves one or all (0021); JSON output for each.
- Touches: `Sources/MailCLI` (`ShowCommand.swift`, a new `AttachmentCommands.swift`, `MailCLI.swift`, `HumanText.swift` or `TextWidth.swift`), `Tests/MailCLITests`, `Tests/MailCLIIntegrationTests`, `docs/cli.md`.
- Depends on: E2. Not with E1 (both touch `MailCLI`).
- Done check: `scripts/check.sh`; `swift test --filter MailCLITests` covers: text output to a terminal keeps line breaks but strips every control character and escape sequence (today's sanitiser removes line breaks, so a multi-line variant is needed); HTML is never written to a terminal without `--force`, as raw `show` is; `--remote-images` off by default; attachment names from the sender cannot write outside the chosen directory (`../`, absolute paths, NUL, a leading dot) and never replace a file without `--force`; JSON lists attachments with index, name, type and size; exit statuses as for `show`. `scripts/integration.sh` passes with a CLI integration test reading a multipart message stored on Dovecot.
- Constraints: 0020's open point, whether `show` marks a message read, is settled in F2 (it does not): F1 changes no flag.
- Exclusive: the integration run.

### F2. Command-line client: actions and status

- Outcome: `mark` (read, unread, flagged, unflagged), `move`, `delete` (refusing without a Trash role unless told), each recording the operation and sending it at once when no other process syncs; `status` shows pending and failed operations and the undone-action report.
- Touches: `Sources/MailCLI` (new `ActionCommands.swift`, `ReadCommands.swift`, `MailCLI.swift`, `JSONOutput.swift`), `Tests/MailCLITests`, `Tests/MailCLIIntegrationTests`, `docs/cli.md`.
- Depends on: D3, F1. Not blocked (0020 accepted).
- Done check: `scripts/check.sh`; `swift test --filter MailCLITests` covers each command with and without another process holding the lock (recorded only, exit 0, says it is queued), with a message id unknown, the Trash refusal, `status` JSON fields for pending, failed and undone operations; `scripts/integration.sh` passes with CLI tests whose effects are checked on Dovecot.
- Constraints: settles 0020's open point on `show` marking read with the owner's answer (2026-12-05): `show` does not mark a message read. The command-line client changes no flag by reading; only the explicit `mark` command does.
- Exclusive: the integration run.

### G. App skeleton (done)

- Outcome: an app that starts sandboxed, ad hoc signed, lists accounts and adds one with an app password (presets as in the command-line client), storing its data in its own container (0019).
- Touches: `Package.swift` (targets `MailAppModel`, portable with Observation, and `MailAppUI`, Apple-only, compiling to nothing without SwiftUI; test target `MailAppModelTests`); new top-level `App/` (`App/MailApp.xcodeproj` in `project.pbxproj` format with file-system-synchronised folders, `App/MailApp/` with entry point, `Info.plist`, entitlements, assets); `scripts/check.sh` (lint line gains `App`); `.github/workflows/ci.yml` (job `app`); presets move from `MailCLI/Presets.swift` to a portable target both clients use (touches `MailCLI`).
- Depends on: E1. Not blocked.
- Done check: `scripts/check.sh` (now building `MailAppUI` and testing `MailAppModelTests` on macOS); the `linux` CI job builds and runs `MailAppModelTests`, which settles 0019's Observation-on-Linux point; `xcodebuild -project App/MailApp.xcodeproj -scheme MailApp -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build` succeeds, also as CI job `app`; locally, an ad hoc build (`CODE_SIGN_IDENTITY=-`) gives `codesign -d --entitlements - MailApp.app` with exactly `com.apple.security.app-sandbox`, `com.apple.security.network.client` and `com.apple.security.files.user-selected.read-write`, and hardened runtime in `codesign -dv`. `MailAppModelTests` cover the add-account flow on an in-memory store with a fake provider: validation, a rejected password, a duplicate, two accounts listed. Launched once with `open`, the app creates its store under `~/Library/Containers/<bundle id>/`.
- Also settles (done; results in the pull request, limitations in `docs/known-limitations.md`): 0019's open point on Keychain prompts after each ad hoc rebuild (rebuild twice, report what was asked); 0022's Spotlight check, which 0022 puts in the first app pull request: write a body file holding a unique word, `mdimport` it, and `mdfind` that word must find nothing, for the app's container and the command-line client's directory; if found, prevent it in the core's body store and test the prevention.
- Constraints: no project generator; no signing team; no network but the mail servers; UI tests, if any, only in CI.
- Exclusive: Xcode builds and running the app.

### H. App: mailboxes and messages (done)

- Outcome: the app starts sync (taking the lock), shows each account with its mailboxes and unread counts, a flat newest-first message list paged from the store and updated as sync writes, sync status per account, and a way to enter a new password when one is rejected.
- Touches: `Sources/MailAppModel`, `Sources/MailAppUI`, `Tests/MailAppModelTests`.
- Depends on: G. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailAppModelTests` covers, on an in-memory store and a fake provider: selection survives a list update; the next page loads at the end and a new message appears at the top without moving the selection; two accounts' mailboxes shown apart; an account needing attention shown and cleared by a new password; status changes reflected; nothing opened on the main actor blocks (the store is opened through E1's async open). The `xcodebuild` line of G succeeds.
- Constraints: the store observation is in-process only; that suffices while app and command-line client keep separate stores.
- Exclusive: Xcode builds and running the app.

### I. App: reading view (done)

- Outcome: a selected message shows in a web view configured as 0009 says, with attachments opened (in the default app, from a temporary copy) and saved (save panel), and the per-sender remote-image opt-in with the warning text 0009 requires.
- Touches: `Sources/MailAppModel`, `Sources/MailAppUI` (new web view and reading files), `Tests/MailAppModelTests`.
- Depends on: E2, H. Not blocked.
- Done check: `scripts/check.sh`; `swift test --filter MailAppModelTests` covers the reading state (loading, fetched on demand, offline and not stored, images blocked with the opt-in offered, opt-in applied, attachment list); `swift test --filter MailAppUITests` (a new Apple-only test target, empty on Linux, no page loaded) asserts the web view configuration (`allowsContentJavaScript` false, a non-persistent data store), the exact content rule lists for images off and on, and the navigation policy (a link click is cancelled and handed to the external-open callback; `cid:` and `data:` allowed). An opt-in test that loads pages (`MAIL_WEBVIEW_TESTS=1 swift test --filter MailWebViewLoadTests`, never in `scripts/check.sh`, run by the implementer and named in the pull request) serves fixtures from a loopback HTTP server inside the test and asserts it received zero requests with images off, only the image requests with images on, and no stylesheet, font or frame request in either. The `xcodebuild` line of G succeeds.
- Constraints: the content rule list blocks every remote load except, for an opted-in message, http(s) images; scripts stay off whatever the sanitiser misses (0021). Temporary copies of opened attachments are owner-only and removed on quit.
- Exclusive: Xcode builds and running the app; the opt-in load test (it starts WebKit processes).

### J. App: actions

- Outcome: mark read/unread, flag, move (pick a mailbox), delete (and for good, confirmed in Trash; ask for a Trash mailbox where none has the role) from the list and the reading view; opening a message marks it read at once; undone actions are reported to the user with their message.
- Touches: `Sources/MailAppModel`, `Sources/MailAppUI`, `Tests/MailAppModelTests`.
- Depends on: D3, I. Not blocked (0020 accepted).
- Done check: `scripts/check.sh`; `swift test --filter MailAppModelTests` covers each action's command to the engine and the list's immediate change, mark-read on open, the delete confirmations and the no-Trash prompt, the undone-action report shown once per action. The `xcodebuild` line of G succeeds.
- Exclusive: Xcode builds and running the app.

### K. Closing

- Outcome: ROADMAP.md rewritten (stage 2 one line), `docs/cli.md` and `docs/known-limitations.md` checked against the code, this file deleted, a review of the whole stage's diff with findings fixed or listed.
- Touches: docs only (fixes from the review are their own pieces).
- Depends on: every other piece.
- Done check: `scripts/check.sh` and `scripts/integration.sh` pass on main; `docs/plans/stage-2.md` no longer exists; each known limitation names code that still has it.
- Exclusive: the integration run.

## Order (at most three at once)

Each step starts when the pieces it depends on have merged.

1. A (done), C, E1. C and A both touch `MailIMAP` in different files; merge A first.
2. B (after A), G (after E1), D1 (after A, as both touch `MailModel`; 0020 is accepted).
3. E2 (after B and D1: both add a migration), H (after G), D2 (after C and D1).
4. F1 (after E2), I (after E2 and H), D3 (after D2). F1 and D3 stagger their integration runs.
5. F2 (after D3 and F1), J (after D3 and I).
6. K.

0020 was accepted on 2026-12-05, after every piece but D1 to D3, F2 and J had run; those now follow in this order. Files shared by pieces that never run together: `MailCLI` (E1, F1, F2, G), store migrations (D1, E2, D3), the app targets (G, H, I, J). `Package.swift` is touched by A, B, E2 and G: merge one at a time and rebase.

## Open points of the records and where they are settled

| Record | Open point | Piece |
|---|---|---|
| 0018 | the core does not enforce one syncing process | E1 (settled) |
| 0019 | Keychain and container prompts after ad hoc rebuilds | G (settled) |
| 0019 | Observation on Linux | G (settled) |
| 0019, 0022 | app group container, team, shared store | not this stage (needs a team) |
| 0020 | whether `show` marks read | F2 (owner: it does not) |
| 0021 | multi-byte charsets on Linux | A (settled) |
| 0021 | SwiftSoup speed; its Linux CI on Swift 6.2 | B (settled) |
| 0022 | body files not indexed by Spotlight | G (settled) |
| (new) | how another process's action wakes the syncing process | D2 (settled: while idle after a successful pass, the syncing process reads its queue from the store every `pendingOperationCheckInterval`, 5 seconds by default, on the sync clock, and sends when it changed; no connection otherwise) |
| (new) | per-sender opt-in keyed by address or by account | E2 (settled) |

## Questions for the owner

1. Accept 0020 (or say what to change). D1 to D3, F2 and J wait for it. Answered (2026-12-05): accepted.
2. Does `mail-app show` mark a message read? Recommended: no; scripts that read should not change state, and `mark --read` does it explicitly. Answered (2026-12-05): as recommended, `show` does not mark a message read.
3. The app's bundle identifier: without a team any reverse-DNS name works, but the container (and so the local store) is named after it, so changing it later means a full re-sync. A placeholder is proposed in G's pull request unless the owner names one. Answered (2026-12-05): `io.maldrakar.mail-app`.
4. Confirming that delete on Gmail (a move to `[Gmail]/Trash`) takes the message out of every label needs a real Gmail account, as the stage 1 acceptance run did. Will the owner run it, after D3? Answered: the owner allowed the coordinator to run it after D3.
