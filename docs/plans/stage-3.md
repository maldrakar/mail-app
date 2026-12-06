# Stage 3 plan: compose and send

Written 2026-12-06 when the stage started. Deleted when the stage is finished; conclusions that should outlast it go into decision records.

## Outcome

In the macOS app and the command-line client, the user writes a new message, replies, replies to all and forwards (with the original's attachments), attaches files, and sends from any of several accounts. Sending works offline and survives quitting and crashes; a message is never sent twice silently and never lost; a copy lands in the account's Sent mailbox exactly where the provider does not file one itself. A message being written is saved as a local draft as the user types.

A proposed line for the roadmap's stage 3 row (the coordinator rewrites the roadmap): "Compose and send: in the macOS app and the command-line client, new messages, replies and forwards with attachments, in plain text, sent from any account, offline-safe and never sent twice silently; a copy in Sent; drafts kept on the device".

Not in this stage (0027): rich text, signatures, aliases, undo send, scheduled send, S/MIME and PGP, read receipts, forwarding as an attachment, drafts on the server, address completion beyond addresses in the local store, OAuth sign-in (stage 5).

## Binding and proposed records

- Binding: 0001, 0003, 0005, 0011, 0012, 0014, 0015, 0017, 0019, 0020, 0021, 0022, 0024 and the rest of the accepted records.
- Proposed with this plan, not binding until the owner accepts them: [0025](../decisions/0025-smtp-client.md) SMTP client, [0026](../decisions/0026-sending-mail.md) sending mail, [0027](../decisions/0027-composing-and-drafts.md) composing and drafts. Evidence: [stage-3-smtp-evaluation.md](stage-3-smtp-evaluation.md).
- Pieces marked "before acceptance" hold under any answer to the questions below; every other piece waits for the records it names.

## Rules for every piece

- One pull request per piece; `scripts/check.sh` passes; the Linux job passes (every new core module builds and tests on Linux, 0017).
- No test waits for wall-clock time: the SMTP client takes a timeout clock as the IMAP client does, the sync engine its `SyncClock`.
- No test talks to a real provider, and nothing ever sends mail outside localhost. Real-server checks go into `scripts/integration.sh`.
- Multi-account in every test that touches the outbox, Sent copies or credentials: at least two accounts, one failing while the other sends (0011).
- The command-line client gains each capability with the core (0014); docs/cli.md and docs/known-limitations.md change in the same pull request as the behaviour.
- No new dependency is expected. One that turns up needs a licence check in its pull request (no GPL or AGPL).

## Resources on a developer's machine

Homebrew Dovecot (already needed by `scripts/integration.sh`) and the system's `python3`, `nc` and `openssl`. Nothing new to install: Dovecot's submission and LMTP services come with it, and the harness's relay is standard-library Python.

## Pieces

### A. One TLS and timeout layer for both protocols (after 0025)

- Outcome: the TLS context, trust roots, server-name check, connect deadline and timeout clock that the IMAP client uses live in a new portable module that the SMTP client can use; the IMAP client behaves exactly as before.
- Touches: `Package.swift`; new `Sources/MailTransport/` and `Tests/MailTransportTests/`; `Sources/MailIMAP/Transport.swift`, `ServerNameVerification.swift`, `ResponseBridge.swift` (its `TimeoutClock`), `IMAPConfiguration.swift`; the TLS tests of `Tests/MailIMAPTests/` that move.
- Depends on: 0025 accepted.
- Done check: `scripts/check.sh` passes and `scripts/integration.sh` passes, with no IMAP test changed except moved ones. Pass or fail.
- Exclusive: `Package.swift`.

### B1. Writing MIME (before acceptance)

- Outcome: the core writes an RFC 5322 message to a file: header fields with RFC 2047 encoded words and folding, address lists, RFC 2231 file names, quoted-printable and base64 encoders that stream, format=flowed text (RFC 3676), multipart/mixed with attachments read and encoded in chunks, Message-ID (random, the sender's domain) and Date (UTC); no header naming the app.
- Touches: new files in `Sources/MailContent/` and `Tests/MailContentTests/` only (no new target, so `Package.swift` is untouched).
- Depends on: nothing. Plain text only, the header rules and UTC dates follow the proposed 0026 and 0027; if the owner answers otherwise, they are small changes here.
- Done check: `scripts/check.sh` passes, and `swift test --filter MailContentTests` includes round trips: every message written is read back by the existing parser with the same headers, text and attachment bytes, including non-ASCII names and subjects, lines starting with a dot or "From ", a 998-byte line limit, and a 50 MB attachment written with bounded memory (checked by the writer's buffer high-water mark, not by timing). Pass or fail.

### B2. Replies and forwards (after 0027)

- Outcome: from a stored message, the core derives a reply, a reply to all and a forward: recipients (Reply-To, own address removed, no duplicates), subject prefixes, In-Reply-To and References, the attribution line and quoted text (an HTML-only original from its plain rendering), and for a forward the header block and the original's attachments.
- Touches: new files in `Sources/MailContent/` and `Tests/MailContentTests/`.
- Depends on: B1; 0026 and 0027 accepted.
- Done check: `scripts/check.sh` passes, with tests over the content corpus for each derivation (missing Message-ID, long References, Reply-To lists, own address in Cc in another case, nested quotes, HTML-only original, attachments inside a nested message). Pass or fail.

### C. SMTP client (after 0025)

- Outcome: a portable SMTP submission client as 0025 describes: implicit TLS and STARTTLS without downgrade, AUTH PLAIN and LOGIN (XOAUTH2 written and unit-tested, used in stage 5), SIZE, 8BITMIME, ENHANCEDSTATUSCODES, SMTPUTF8 when needed, the message streamed from a file, bounded reply lines, timeouts from an injected clock, cancellation, classified results including "may have been accepted", and a "check" that connects and authenticates without sending.
- Touches: `Package.swift`; new `Sources/MailSMTP/`, `Tests/MailSMTPTests/` (with a scripted SMTP server like the IMAP tests' `ScriptedServer`), `Tests/MailSMTPIntegrationTests/`.
- Depends on: A.
- Done check: `scripts/check.sh` passes, with scripted-server tests for each step's 4xx and 5xx, a refused recipient, the answer lost after the terminator (result "may have been accepted"), the connection closed during data (result "not sent"), STARTTLS not offered and failed (nothing sent in clear), an over-long reply line, a timeout driven by the clock, cancellation during data; and `scripts/integration.sh` passes with the new suite sending through Dovecot's submission service (needs D). Pass or fail.
- Exclusive: `Package.swift` (not at the same time as A).

### D. Test server with submission (before acceptance)

- Outcome: `scripts/mail-test-server.sh start` also runs Dovecot's submission service (plaintext and behind the TLS proxy) and LMTP, with a small standard-library relay that hands submitted mail to LMTP, and exports its ports; `scripts/integration.sh` checks that a message submitted for `bob` arrives in bob's INBOX and that a wrong password and an unknown recipient are refused. Settles how STARTTLS is tested (Dovecot given the test certificate for submission, or the scripted server only) and records the answer in this plan.
- Touches: `scripts/mail-test-server.sh`, new `scripts/mail-test-smtp-relay.py`, `scripts/integration.sh`, the CI workflow's integration job if it needs anything new, CLAUDE.md's description of the scripts.
- Depends on: nothing.
- Done check: `scripts/integration.sh` passes, including the new submission checks, and leaves no process behind (its existing leftover check). Pass or fail.

### E. Provider interface: submit and append (after 0026)

- Outcome: the provider interface gains submit, add a message to a mailbox, and whether the provider files sent mail itself, in terms that are not SMTP's or IMAP's (0026). The IMAP provider implements them with the SMTP client and IMAP APPEND (new identifiers from APPENDUID when the server reports them). The fake provider and fake server can script every submission outcome and append failures.
- Touches: `Sources/MailProvider/`, `Sources/MailProviderIMAP/`, `Sources/MailProviderTestSupport/`, `Sources/MailIMAP/IMAPConnection+Writes.swift` (APPEND), their tests, `Tests/MailProviderIntegrationTests/`.
- Depends on: C; 0026 accepted.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with a provider-level send through Dovecot and an append into alice's Sent read back over IMAP. Pass or fail.

### F. Outgoing settings and credentials (after 0026)

- Outcome: an account's outgoing server can be set and checked (connect and authenticate, nothing sent); a different outgoing password is stored as the account's second Keychain item (0012's rules), and removing the account removes both. The command-line client gains `account set-outgoing` (host, port, security including STARTTLS, username, `--password-stdin`); `account list` shows it.
- Touches: `Sources/MailCredentials/`, `Sources/MailCredentialsKeychain/`, `Sources/MailEngine/MailEngine.swift` (the check), `Sources/MailCLI/AccountCommands.swift`, `Sources/MailCLI/InsecureTestCredentialStore.swift`, their tests, docs/cli.md (the account section).
- Depends on: C; 0026 accepted.
- Done check: `scripts/check.sh` passes; `MAIL_KEYCHAIN_TESTS=1 swift test --filter MailCredentialsKeychainTests` passes (opt-in, run by the piece's author and reported in the pull request). Pass or fail.

### G1. Store: outbox, drafts, Sent copies (after 0026 and 0027)

- Outcome: a schema version with the outbox (per account, ordered, with the saved step of the current attempt), outgoing message files beside the bodies, local drafts with their attachments, the per-account Sent settings (chosen Sent mailbox, whether the provider files copies, the last known size limit), and an append kind in the 0020 queue for Sent copies (a local message row in Sent with no identifier until proven).
- Touches: `Sources/MailStore/`, `Sources/MailModel/` (outgoing types), `Tests/MailStoreTests/`.
- Depends on: 0026 and 0027 accepted. Can run beside E and F.
- Done check: `scripts/check.sh` passes, with migration tests from the current schema and tests that every state change of an outbox entry is one transaction. Pass or fail.

### G2. Sync sends the outbox (after 0026)

- Outcome: the syncing process sends each account's outbox in order before each pass and as soon as a message is queued, following 0026: retry with backoff, wait for a password, return a refused message as a draft, never resend after the terminator, then the Sent copy through the queue (or a targeted sync of Sent where the provider files it). `status` reports queued, failed and "may have been sent" messages.
- Touches: `Sources/MailSync/` (a new `AccountSyncer+Outbox.swift` and the pass's order), `Tests/MailSyncTests/`.
- Depends on: E, G1.
- Done check: `scripts/check.sh` passes, with fake-provider tests for each 0026 rule, a crash simulated after every saved step (the store reopened, nothing sent twice, nothing lost), a lost answer before and after the terminator, two accounts where one fails, no Sent mailbox, a Sent copy refused, and the provider filing its own copy; all driven by `ManualSyncClock`. Pass or fail.

### H1. Engine: composing and sending (after 0026 and 0027)

- Outcome: the facade both clients use: create, save and discard drafts (new, reply, reply to all, forward, with attachments), send a draft (size checked against the known limit), and act on the outbox (send again, mark as sent, discard).
- Touches: new `Sources/MailEngine/MailEngine+Compose.swift`, `Tests/MailEngineTests/`, `Tests/MailEngineIntegrationTests/`.
- Depends on: B2, F, G2.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with an engine-level reply sent through Dovecot that arrives with correct References and appears in alice's Sent once. Pass or fail.

### H2. Command-line client (after 0026)

- Outcome: `send` (flags and body from standard input or a file, attachments by path), `send --raw`, `reply [--all]`, `forward`, `outbox` (list, send again, mark as sent, discard), all with `--json` and the existing exit statuses and error codes (new codes listed in docs/cli.md); they record first and send at once when no other process syncs.
- Touches: new `Sources/MailCLI/ComposeCommands.swift`, `Sources/MailCLI/MailCLI.swift` (registration), `Tests/MailCLITests/`, `Tests/MailCLIIntegrationTests/`, docs/cli.md (new sections).
- Depends on: H1. Runs beside I.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with `send` from standard input, `reply --all` and `forward` with an attachment checked in bob's INBOX and alice's Sent. Pass or fail.

### I. macOS app (after 0026 and 0027)

- Outcome: a compose window (To, Cc, Bcc, Subject, the account to send from, attachments), Reply, Reply All and Forward on the reading view, drafts saved as the user types and restored after a relaunch, an outbox with "may have been sent" asking the user, the Sent setting when no mailbox is marked Sent, and outgoing settings in the add-account flow.
- Touches: `Sources/MailAppModel/` (new compose and outbox models), `Sources/MailAppUI/` (new views), `Tests/MailAppModelTests/`, `Tests/MailAppUITests/`, `App/` if the target needs anything.
- Depends on: H1. Runs beside H2.
- Done check: `scripts/check.sh` passes (the models' tests run on Linux too), and the CI `app` job builds the app. Pass or fail.

### J. Close the stage

- Outcome: docs/known-limitations.md, README and docs/cli.md say what is true; this plan and the evaluation are deleted; the coordinator rewrites the roadmap.
- Depends on: every other piece.
- Done check: `scripts/check.sh` passes and `git ls-files docs/plans` prints nothing. Pass or fail.

## Order (at most three at once)

1. B1, D (before acceptance). A as soon as 0025 is accepted.
2. C (after A). B2 once 0027 is accepted.
3. E, F and G1 together (no shared files).
4. G2, then H1.
5. H2 and I together, then J.

## Test strategy

- Unit, in the fast check: the MIME writer by round trips through our parser; the SMTP client against a scripted server for every reply at every step, with timeouts driven by an injected clock; the outbox and Sent copies through the fake provider, with a crash simulated after each saved step; the engine and command-line client against the fake provider.
- Real server, in `scripts/integration.sh`: Dovecot's submission service through the harness's relay into LMTP, read back over IMAP; plaintext and behind the TLS proxy.
- Manual, by the owner on real accounts before the stage is called done: one send each through Gmail, iCloud, Yandex, Mail.ru and Fastmail with an app password, checking that the Sent copy appears once, that `EHLO [127.0.0.1]` is accepted, and that the presets' outgoing servers work. Results go into docs/known-limitations.md.

## Risks

- A provider files a Sent copy where we expect none, or none where we expect one: a doubled or a missing Sent copy (never a lost message); the per-account setting corrects it.
- A provider refuses the address-literal EHLO, a From it does not consider the account's, or a large message without saying so before the data.
- Users whose network blocks ports 465 and 587; Microsoft 365 tenants with SMTP AUTH disabled (0005 already names Graph for them).
- The outbox's crash points are many; a missed one is a duplicate or a loss. G2's tests enumerate the saved steps.
- Submission servers add a `Received` header with the user's IP address; the client cannot prevent it (to be listed in docs/known-limitations.md).

## Questions for the owner

1. Build our own SMTP client on SwiftNIO rather than use a library? Recommended: yes ([0025](../decisions/0025-smtp-client.md)); no library passes the checklist.
2. When the server refuses one recipient, send to nobody (the message returns as a draft naming the address) or to the others? Recommended: to nobody ([0026](../decisions/0026-sending-mail.md)): a partial send followed by a corrected resend would give the others a duplicate.
3. When the answer is lost after the whole message went out, never resend automatically and ask the user? Recommended: yes (0026). This differs on purpose from 0020, which repeats a lost move: a duplicate move is invisible to others, a duplicate message is not.
4. Sent copies: skip our own copy for providers known to file one (Gmail, Microsoft, Fastmail), append it for all others, with a per-account setting to correct either way? Recommended: yes (0026).
5. Write the Date header in UTC, so messages do not reveal the user's time zone? Recommended: yes (0026).
6. Store a different outgoing password, where a server needs one, as a second Keychain item of the account? Recommended: yes (0026, under 0012's rules).
7. Plain text only (format=flowed), with no HTML part even when replying to HTML? Recommended: yes ([0027](../decisions/0027-composing-and-drafts.md)); rich text is a stage of its own.
8. Drafts on this device only in this stage, nothing written to the server's Drafts mailbox? Recommended: yes (0027); drafts across devices come with the iPhone stage.
9. One sender identity per account, aliases later? Recommended: yes (0026).

## Record housekeeping

Open points in accepted records that stage 2 settled or narrowed. Accepted records are not edited to change a decision; this list is for the owner, who may add links to where each point was settled (allowed by the records' rules) or let a later record mention them.

- 0019, "the Observation module on Linux ... has not run in this project's Linux job yet": settled. `MailAppModel` (Observation, no SwiftUI) is built and tested in the Linux job (`swift:6.2`) since stage 2.
- 0019, "ad hoc signatures change with every build, so the Keychain ... and perhaps macOS's protection of app containers may ask again after each rebuild": narrowed. Relaunching a rebuilt app on an existing container showed no prompt; the Keychain prompt is still unchecked (docs/known-limitations.md, "Keychain prompts after a rebuild are unchecked").
- 0019, app group with a free personal team: still open (waits for the owner's developer account).
- 0021, "SwiftSoup's speed on very large newsletters is unmeasured": settled. The sanitiser was measured on 1 MB, 5 MB and 9 MB newsletters and hostile shapes, and limits were set (10 MB, 400,000 nodes; docs/known-limitations.md, "Very large or deeply nested HTML is simplified"; the opt-in measurement in CLAUDE.md).
- 0021, "its own Linux CI runs Swift 6.0 and 6.1, not 6.2": settled for this project. Our Linux job builds and tests SwiftSoup with `swift:6.2`.
- 0021, "which multi-byte charsets Foundation decodes on Linux": narrowed. On Apple platforms they are decoded with the system's converters since stage 2; the Linux decoder, and so this question, moved to the Linux stage (docs/known-limitations.md, "Japanese, Chinese and Korean charsets are decoded on Apple platforms only").
- Also found, outside 0019 and 0021: 0020's open point on whether `show` marks a message read was settled by the owner (it does not; docs/cli.md), and 0016's open point on NIOSSL or Network.framework is answered for now by 0017.
