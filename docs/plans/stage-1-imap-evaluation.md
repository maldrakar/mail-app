# Stage 1: IMAP client library evaluation

Which library the IMAP provider (0005) is built on. Three candidates were each given a small throwaway program, and all three were run through the same checklist against the same local Dovecot server. The resulting proposal is [0016](../decisions/0016-imap-client-library.md). This file is deleted when stage 1 ends, like every plan.

## Candidates

1. **swift-nio-imap**: `apple/swift-nio-imap` 0.5.0 used directly. We write the client layer on top of its codec and channel handler.
2. **SwiftMail**: `Cocoanetics/SwiftMail` 1.18.0 (commit `3b09f6e`), a high-level IMAP/SMTP client built on swift-nio-imap.
3. **async-imap**: the Rust crate `async-imap` 0.12.0 (chatmail, parser `imap-proto` 0.17.0), called from Swift through UniFFI 0.33.
   - We chose it over `imap-next`/`imap-codec` because it already ships inside Delta Chat's iOS and Android apps and supports Gmail's extensions.
   - Against it: imap-codec 2.0 is still an alpha, and imap-next has a small user base and has had no commit since 2026-04.
   - imap-codec's typed design is cleaner, but neither Rust option streams large bodies.

## How it was measured

- **Machine:** Apple Silicon with 14 cores, macOS 27.2.1, Swift 6.2.4, cargo 1.91.1, Dovecot 2.4.3 from Homebrew. All numbers come from one sequential run with nothing else running.
- **Server:** each candidate gets a fresh server from `scripts/mail-test-server.sh`, seeded by `Spikes/imap-eval/fixtures.py`:
  - alice's INBOX: 10,000 small messages; every fifth is multipart.
  - `Sync`: 100 messages.
  - `Big`: one message of 21.5 MB.
  - Dovecot's cache is filled before the run, so every candidate measures a warm server.
- **Peak memory:** each check runs as its own process under `/usr/bin/time -l`, which reports peak resident memory (RSS).
  - The figure includes the language runtime. A Swift process that only connects peaks at about 7–14 MB; a Rust one at about 7 MB.
- **Server changes:** these are made by `Spikes/imap-eval/server-ctl.sh` through `doveadm`, so they do not depend on the library being tested:
  - flag UIDs 1–5 and expunge UIDs 6–10 in `Sync`;
  - deliver a message to bob while his session is in IDLE;
  - stop (SIGSTOP) or kill (SIGKILL) the server's session process.
- **Evidence:**
  - Raw output: `Spikes/imap-eval/<candidate>/output.txt`, plus `rust-async-imap/bridge/output.txt` for the bridge.
  - Code: `swift-nio-imap/pkg/Sources/nio-imap-eval/main.swift` (417 lines, plus `MiniClient.swift`, 147); `swiftmail/pkg/Sources/SwiftMailEval/main.swift` (629); `rust-async-imap/src/main.rs` (607).

## Checklist

Each item is rated **works**, **effort** (works only with code we write, described in the cell) or **no** (not supported). File:line references point into each library's source at the version evaluated.

| Item | swift-nio-imap 0.5.0 (direct) | SwiftMail 1.18.0 | async-imap 0.12.0 (Rust) |
|---|---|---|---|
| Plaintext connect + LOGIN | works | works | works (we read the greeting ourselves) |
| TLS, trusting only the per-run self-signed certificate | **effort**: NIOSSL handler with our trust roots in our own bootstrap. LOGIN and EXAMINE OK; an unknown certificate is rejected. The new `IMAPCommands` client only offers system trust (`IMAPCommands/IMAPConnection.swift:513-519`). | **effort / gap**: verification is all or nothing (`MailTransportSecurity.swift:20-29`). Works only with `.noVerification`. No custom trust root or pinning without changing SwiftMail. | works: native-tls (Security.framework) with only the test certificate trusted. CAPABILITY and EXAMINE after LOGIN OK; default trust rejects the certificate. |
| AUTHENTICATE XOAUTH2 / OAUTHBEARER | works: any mechanism, with initial response and continuations (`Grammar/Command/Command.swift:275`, `AuthenticationMechanism.swift:59`, `IMAPConnection.sendAuthenticate` `IMAPConnection.swift:274`). XOAUTH2 was sent; Dovecot answered "unsupported" as expected. | works for XOAUTH2 (`IMAPServer+Connection.swift:104,113`). No OAUTHBEARER anywhere in the source. | **effort**: generic `authenticate` (client.rs:287); we wrote an 8-line XOAUTH2 formatter. |
| CAPABILITY | works: typed values | works, with typed helpers | works |
| LIST with SPECIAL-USE | works | works: `listSpecialUseMailboxes()` plus typed accessors | works |
| SELECT/EXAMINE: UIDVALIDITY, UIDNEXT, HIGHESTMODSEQ | works | works: `selectMailbox(_:enablingCondStore:)` | works: `select_condstore` (client.rs:397) |
| UID FETCH of 10k summaries (envelope, flags, structure, size, date) | works, **streamed**: one event per attribute, nothing kept by the library | works. The streaming API sends one command per 500-message chunk and holds each chunk. The bulk API returns one array. | works, **streamed** as a `Stream` (client.rs:517) |
| CONDSTORE (`CHANGEDSINCE`) | works: exactly UIDs 1–5 | works: `fetchFlagsChangedSince` gives UIDs 1–5 | works: UIDs 1–5 |
| QRESYNC (`VANISHED`) | works: `VANISHED (EARLIER) 6:10` and 5 FETCH as typed responses | **effort**: QRESYNC SELECT exists but does not send ENABLE QRESYNC, so the server answers BAD until we enable it ourselves. No QRESYNC EXAMINE and no `UID FETCH ... VANISHED`. | **effort**: no API. About 30 lines of raw ENABLE + SELECT + response loop. A VANISHED inside a FETCH goes to a side channel capped at 100 entries; further entries are **silently dropped** (client.rs:355, parse.rs:396-421). |
| IDLE | works: the handler has an IDLE state machine | works: a dedicated connection that renews and reconnects | works (extensions/idle.rs:121-186) |
| One 21.5 MB body without holding it in memory | works, **streamed**: 1,116 chunks of at most 64 KB | **effort**: whole-body APIs collect it into one `Data` (`FetchPartHandler.swift:146-150`). Ranged `fetchPart` works (about 21 requests of 1 MiB). The whole message cannot be fetched in ranges in 1.18.0. | **no**: the whole literal is buffered (imap_stream.rs:94-125). Ranged partial fetches as a workaround: **effort**, about 20 lines. |
| UID STORE | works | works | works (client.rs:848) |
| UID MOVE (or COPY+EXPUNGE) | works, with COPYUID | works: MOVE, falling back to COPY+EXPUNGE (`IMAPServer+Manipulation.swift:54`) | works (client.rs:960; COPY and EXPUNGE exist too) |
| Server killed mid-fetch | works: "connection closed" error 0.13 s after the kill | works, with a **misleading error**: the library reconnected silently mid-stream without re-selecting the mailbox, so the error is "BAD No mailbox selected" | **silent truncation**: the fetch ended normally with 1,570 of 10,000 results and no error. EOF at a response boundary looks like a complete response (imap_stream.rs:176-184, parse.rs:52-57). |
| Server that accepts but never greets | **effort**: our 3 s read timeout fired at 3.0 s. The library's connect timeout covers only TCP; `IMAPCommands` waits forever. | works: greeting deadline, error after 5.0 s | **effort**: no timeouts in the library; our tokio timeout fired at 3.0 s |
| Server frozen mid-command | **effort**: our read timeout fired at 3.1 s; without it the read waits forever | works: a deadline for the whole answer (10 s for FETCH), so it fired at 10.1 s. It is not an inactivity timeout, so large fetches on slow links need per-call deadlines. | **effort**: our per-response timeout fired at 3.1 s; the session must then be discarded |
| Cancellation (Swift Task / async Rust) | works with our client layer: `CancellationError` 0.012 s after `cancel()`; the connection is closed. Apple's own `IMAPCommands` client has the same defect as SwiftMail: a cancelled fetch ends like a finished one, **without** the final tagged reply and without an error. | **effort**: stops at once, but the stream ends like a finished one, without an error, so every caller must check for cancellation itself to tell a cancelled fetch from a complete one. The connection stays usable. | **effort**: dropping the future works, then leftover responses pile up in the side channel. **Across the bridge, cancelling the Swift Task does not cancel the Rust future** (details below). |
| Gmail X-GM-LABELS / THRID / MSGID (from code) | works: fetch, parse, STORE of labels, X-GM-RAW search, capability (`FetchAttribute.swift:192-208`, `MessageAttributes.swift:190-208`, `StoreFlags.swift:54,196`, `GrammarParser+Search.swift:376-388`) | works for fetch only: `fetchGmailAttributes` (`IMAPServer+Gmail.swift:14`). No label STORE, no X-GM-RAW. | partial: labels and message ID (types/fetch.rs:236,254); thread ID is parsed but has no accessor |
| Raw command escape hatch | yes: the full command grammar is public | **no**: the `IMAPCommand` protocol is internal; gaps need a fork or a change upstream | yes: `run_command` and raw `read_response` |

### Measured numbers

Peak memory is the whole process.

| Measurement | swift-nio-imap | SwiftMail | async-imap |
|---|---|---|---|
| 10k summary fetch, wall time | 0.56 s | 2.43 s streamed (first result 0.13 s); 2.51 s bulk | 0.15 s (first result 0.08 s) |
| 10k summary fetch, peak memory | 16.7 MB | 21.9 MB streamed; 88.2 MB bulk | 7.3 MB |
| 21.5 MB body, peak memory | 11.4 MB (streamed) | 60.5 MB whole; 15.1 MB ranged | 27.7 MB whole; 9.3 MB ranged |
| IDLE: delivery to notification* | 0.62 s | 0.50 s | 0.50 s |
| Detecting a killed server | 0.13 s (error) | 0.14 s (misleading error) | 0.003 s (no error: silent end) |

\* Dovecot here checks the mailbox every second, so IDLE latency is bounded by the server, not the client.

## Project health

Sources: the GitHub API, the crates.io API and each package manifest, as of 2026-12-01.

| | swift-nio-imap | SwiftMail | async-imap |
|---|---|---|---|
| Licence | Apache-2.0 | BSD-2-Clause; its dependencies are Apache-2.0 or MIT | MIT OR Apache-2.0. Bridge: UniFFI is **MPL-2.0**, which 0003 allows but should be recorded. `self_cell` is "Apache-2.0 OR GPL-2.0" (we would take Apache). |
| Latest release | 0.5.0, 2026-11-13 | 1.18.0, 2026-11-21 | 0.12.0, 2026-09-30 |
| Last commit | 2026-11-24 | 2026-11-30 | 2026-11-12 |
| Release cadence | 0.1.0 in 2022, then 0.2–0.5 during 2026 (about every two months) | 36+ tags since 1.0.0 in 2026-03 (2–4 a month) | 0.11.x and 0.12 releases every 2–5 months |
| Open issues | 19 issues, 8 pull requests | 1 | 21 issues, about 9 pull requests |
| Maintainers | Apple (mainly one engineer); SwiftMail's author contributes | essentially one person (bus factor 1) | chatmail / Delta Chat (two maintainers) |
| Stability | 0.x. The README says "not yet ready for use in production systems". Release 0.5.0 added `IMAPCommands`, Apple's own async client. | Tagged releases, but the 1.18.0 manifest pins swift-nio-imap by revision, so SwiftPM refuses a version-based dependency on it. We could depend on it by revision, and it is a one-line fix upstream. The library changes weekly. | 0.x; used in production by Delta Chat |
| Minimum OS / toolchain | Swift tools 6.2; macOS 15, iOS 18, watchOS 11 | tools 5.9; macOS 15, iOS 18, watchOS 11 | Rust 1.88 |
| watchOS | Declared, but not built in their CI. Not verified here (see below). | Declared, but not built in their CI. Not verified here. | The common 64-bit watchOS targets have prebuilt standard libraries. `arm64_32` (older watches) is tier 3: nightly Rust and building the standard library ourselves. |

### Decision 0004 is out of date about these libraries

- swift-nio-imap now includes an async client (`IMAPCommands`), so it is more than "a parser/encoder plus channel handlers".
- SwiftMail now has tagged releases, SORT and Gmail X-GM fetch.
- SwiftMail's QRESYNC is still partial, and it still has no COMPRESS.

## The Rust option in detail

A minimal UniFFI bridge was built and run on macOS: `Spikes/imap-eval/rust-async-imap/bridge/run.sh`.

### What worked

- Swift (Swift 6 mode, no warnings in the generated code) called an `async` Rust function, `capabilities()`, against the test server and got 41 items in 14 ms.
- A Rust error enum arrived in Swift as a generated Swift enum (`ImapError.Authentication(...)`).

### Cancellation does not cross the bridge

- The generated Swift code never calls UniFFI's Rust-side cancel function (`generated/imap_bridge.swift:790-822`).
- After the Swift Task was cancelled, the Rust fetch kept running and returned success 22.8 s later.
- A wrapper of our own (a Swift cancellation handler setting a Rust cancel token) stopped it within 0.1 ms. Every async entry point would need that wrapper.

### What shipping it would take (assessed, not built for iOS/watchOS)

- **Toolchains:**
  - rustup on every developer machine, in CI and in agent worktrees.
  - Targets for iOS device and simulator, watchOS device and simulator, and macOS (arm64 and x86_64).
  - Nightly Rust and `-Zbuild-std` for watchOS `arm64_32`.
- **Build:**
  - One static library per target, merged into one binary per platform, then `xcodebuild -create-xcframework` with the generated header and module map.
  - The result is wrapped as a SwiftPM binary target.
  - It must be built before `swift build`, which changes `scripts/check.sh`, CI (toolchain install, build cache) and every fresh worktree. That is about 12 s cold per target here, and several times that on CI runners.
- **Size:** about 1.04 MB per architecture once linked and stripped (1,095,496 bytes against a 51,456-byte Swift baseline). The unlinked static library is 25.8 MB.
- **Debugging:**
  - lldb steps into Rust code but shows its values poorly.
  - A Rust panic surfaces in Swift as `UniffiInternalError.rustPanic`.
  - Crash symbolication needs Rust debug info kept alongside.
- **Error mapping and data:**
  - About 20 lines per error domain.
  - Every record type (envelope, body structure) is mirrored and copied across the boundary.
  - UniFFI has no async streams, so streaming fetches need pull objects or callbacks.
- **Decisions:** it supersedes 0004 (Swift-only core) and adds a second language for contributors.
- **Still to write:** a client layer of our own, because async-imap's silent truncation, dropped VANISHED entries, missing timeouts and buffered bodies must be handled above it.

## Recommendation

Build the IMAP provider on **apple/swift-nio-imap used directly**: its codec (`NIOIMAPCore`) and channel handler (`NIOIMAP`), with a client layer of our own.

### Why

- **Coverage:** it is the only candidate that passed every item, either out of the box or with a small, well-understood amount of our own code.
- **Streaming and correctness:** it is the only one that streams both large fetches and large bodies. It reports a dropped connection as an error rather than as a complete response.
- **Protocol:** it already handles QRESYNC/VANISHED, AUTHENTICATE with any mechanism, and Gmail's extensions in full.
- **Licence and maintenance:** Apache-2.0, maintained by Apple, and it stays within 0004.
- **Effort:** the client layer needed for every item (TLS with our own trust, timeouts, tag matching, streaming callbacks, IDLE) took 147 lines in the spike. A production layer adds:
  - pipelining;
  - reconnect and re-select;
  - typed results for the sync engine;
  - error mapping;
  - tests against the harness.

### Why not the others

- **SwiftMail:**
  - It is pleasant to start with, but it would have to be forked for things we need. The rejection rests on: no custom trust roots or pinning (self-hosted servers), since verification is all or nothing; no escape hatch for raw commands, so every gap needs a fork or a change upstream; whole bodies collected in memory; misleading errors after a silent reconnect mid-fetch; and partial QRESYNC (no ENABLE, no QRESYNC EXAMINE, no `UID FETCH ... VANISHED`).
  - Minor points: it has one maintainer; it is 4x slower than swift-nio-imap on the 10k fetch (2.4 s against 0.56 s); it has no OAUTHBEARER; a `1:*` range given to its streaming fetch is expanded into an array of about 4 billion UIDs; its 1.18.0 manifest pins swift-nio-imap by revision, so we would depend on it by revision too until that one-line fix lands upstream. It remains useful to read for ideas (BSD-2).
- **async-imap (Rust):**
  - It is the fastest and leanest, but it does not stream bodies.
  - It ends a truncated response without an error, which is dangerous for sync correctness.
  - Cancellation does not cross the bridge.
  - It would still need our own client layer.
  - Its costs (a second toolchain, a nightly toolchain for older watches, an XCFramework build step in every check, debugging across FFI, an MPL-licensed binding generator) are not repaid. It would supersede 0004 without removing the work 0004 already expected.

### Main risks and mitigations

- **0.x API and "not production ready":**
  - Pin an exact version and upgrade deliberately, with the harness as the regression suite.
  - Keep the library behind our own client layer so changes stay local.
- **We own the client layer:**
  - Timeouts, reconnect, cancellation (cancelling closes the connection, so the layer needs a cheap reconnect) and pipelining are ours to build and test.
  - This was already expected by 0004.
- **Response line limit:**
  - swift-nio-imap's parser refuses a response line longer than 8,192 bytes by default (`IMAPDefaults.swift`), and the spike used `IMAPClientHandler()` with that default unchanged.
  - Found in review by experiment: one message with 400 recipients (an ENVELOPE line of about 18 KB) made the spike's whole fetch fail with `PayloadTooLargeError`. Real mailboxes have such messages (mailing lists, large To/Cc lists, deep MIME trees).
  - 0.5.0 makes the limit configurable (`IMAPClientHandler(maximumBufferSize:)`). The client layer must set it deliberately, and decide what happens to a line that still exceeds it, rather than lose a whole batch.
  - The 10,000-message measurement used short lines only. Tests must include messages with very long ENVELOPE and BODYSTRUCTURE lines.
- **`IMAPCommands` may grow into a usable client** (custom TLS, timeouts, cancellation that reports the final reply). Re-evaluate it when it does, and consider moving onto it.
- **TLS stack:**
  - NIOSSL (BoringSSL) was used here.
  - On iOS and watchOS, Network.framework through swift-nio-transport-services is probably the better transport: system trust evaluation, VPN and cellular behaviour. Not evaluated here; decide when the provider is built.
- **watchOS:**
  - Not verified for any candidate.
  - A command-line cross-compile of swift-nio-ssl failed (likely a wrong deployment target on our command line), and Xcode here lacks the watchOS platform.
  - Apple restricts low-level networking on watchOS (TN3135, from memory, not tested). This may mean the watch app cannot speak IMAP directly whatever library is chosen; it is a question for stage 10, not for this choice.

## How to reproduce

```sh
brew install dovecot                       # once
scripts/integration.sh                     # harness smoke check
Spikes/imap-eval/run.sh swift-nio-imap connect mailboxes fetch10k sync idle bigbody store-move kill timeout cancel gmail
Spikes/imap-eval/run.sh swiftmail
Spikes/imap-eval/run.sh rust-async-imap connect mailboxes fetch10k sync idle bigbody bigbody-chunked store-move kill timeout cancel
Spikes/imap-eval/rust-async-imap/bridge/run.sh     # Swift -> Rust bridge proof
```

Each `run.sh` builds the candidate (Swift release build, or `cargo build --release`), starts a fresh server, seeds it, runs every check in its own process, and stops the server.

## Not verified

- **XOAUTH2/OAUTHBEARER against a real provider:** the local server has no OAuth. Only that the client sends the exchange and surfaces the refusal was tested.
- **Gmail extensions:** checked only by reading code.
- **watchOS for all three candidates:** neither the build nor networking restrictions were tested. No iOS build either, and no iOS/watchOS Rust artefacts were built (assessed only).
- **What the TLS proxy does not exercise:** the harness puts a small Python TLS proxy in front of Dovecot's plaintext port (see below), so TLS results show each client against Python's TLS server. Not exercised:
  - STARTTLS (Dovecot does not advertise it);
  - LOGINDISABLED, and anything else that depends on Dovecot knowing the session is TLS (it sees a plaintext connection from 127.0.0.1);
  - Dovecot's own TLS stack;
  - abrupt connection loss over TLS: the proxy closes the TLS session cleanly (close_notify) even when Dovecot drops the connection.
- **Dovecot 2.4.5's own TLS:** CI installs Dovecot 2.4.5; whether it still drops TLS sessions after LOGIN on macOS, as 2.4.3 does here, was not tested.
- **Real-world network conditions:** latency, slow links and very large mailboxes beyond 10k messages were not tested.
- **Production client-layer estimate:** the 147-line spike layer is not a production client; the size of the real one is an estimate.

## Harness findings (for later pieces)

- **TLS in front of Dovecot:**
  - Dovecot 2.4.3 from Homebrew on macOS drops every TLS session (implicit TLS and STARTTLS) right after LOGIN: its login process stops passing client data to the imap process.
  - This was reproduced with `openssl s_client` and curl, with the sandbox off, and with the login service in performance mode.
  - The harness therefore runs Dovecot with `ssl = no` and terminates TLS in `scripts/mail-test-tls-proxy.py`.
- **Memory limit:** recent macOS rejects Dovecot's default `setrlimit(RLIMIT_DATA)` (both 256 MB and "unlimited"), so services fail to start. The harness sets `default_vsz_limit = 1T`.
- **Certificate:** Apple's TLS stack requires `extendedKeyUsage=serverAuth` on the certificate.
- **SwiftPM spike folders:** a SwiftPM package whose folder name matches a dependency's identity (for example `swiftmail` and SwiftMail) silently loses that dependency. The Swift spikes live in `pkg/` for that reason.
