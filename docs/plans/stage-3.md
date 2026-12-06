# Stage 3 plan: compose and send

Written 2026-12-06 when the stage started. Deleted when the stage is finished; conclusions that should outlast it go into decision records.

## Outcome

In the macOS app and the command-line client, the user writes a new message, replies, replies to all and forwards (with the original's attachments), attaches files, and sends from any of several accounts. Sending works offline and survives quitting and crashes; a message is never sent twice silently and never lost; a copy lands in the account's Sent mailbox exactly where the provider does not file one itself. A message being written is saved as a local draft as the user types.

A proposed line for the roadmap's stage 3 row (the coordinator rewrites the roadmap): "Compose and send: in the macOS app and the command-line client, new messages, replies and forwards with attachments, in plain text, sent from any account, offline-safe and never sent twice silently; a copy in Sent; drafts kept on the device".

Not in this stage (0027): rich text, signatures, aliases, undo send, scheduled send, S/MIME and PGP, read receipts, forwarding as an attachment, drafts on the server, `send --raw` (a whole message from standard input), splitting a message over several transactions when the server limits recipients per transaction, address completion beyond addresses in the local store, OAuth sign-in (stage 5).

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

## Proposed bound for temporary failures (0026)

Only failures the server answered count: a 4xx reply at any step, a recipient refused for now (452, or the recipient limit of piece C). A message returns to the user as a draft with the last reason once it has had at least 6 such failures and the first of them is at least 24 hours old, both counted on the sync clock; the outbox entry stores that count, the first one's time and the last error. Failures before any answer from the server (no network, connection refused or timed out, TLS not established, a timeout or a dropped connection with no reply before the end of data) never count and never return a message: it waits, retried with sync's backoff (`SyncPolicy`'s `retryBaseDelay` and `retryMaximumDelay`) for as long as it takes, and `status` and the app show it as waiting with the last error. A message returned for the recipient limit names the limit when the server's answer does, and otherwise says how many recipients were accepted. A rejected password is not a temporary failure: it holds the account until the user acts. The numbers are a starting point for G2 and its tests.

## Files more than one piece edits

| File | Pieces, in this order |
|---|---|
| `Package.swift` | A, C, E |
| `scripts/integration.sh` | D, C |
| `Sources/MailStore/Schema.swift` | G1 only |
| `Sources/MailEngine/MailEngine.swift` | F2, H1 |
| `Sources/MailCLI/MailCLI.swift` | F1, H2 |
| `Sources/MailCLI/AccountCommands.swift` | F2, H2 |
| `Tests/MailEngineTests/MailEngineTests.swift` | F1, then F2 and H1 if their tests need it |
| `Tests/MailCLITests/Harness.swift` | F1, then F2 and H2 if their tests need it |
| `Tests/MailAppModelTests/Harness.swift` | F1, I |
| `docs/cli.md` | F2, H2 |
| `CLAUDE.md` | D |

Pieces that run at the same time (see Order) share none of these files.

## Pieces

### A. One TLS and timeout layer for both protocols (after 0025)

- Outcome: the TLS context, trust roots, server-name check, connect deadline and timeout clock that the IMAP client uses live in a new portable module that the SMTP client can use; the IMAP client behaves exactly as before.
- Touches: `Package.swift`; new `Sources/MailTransport/` and `Tests/MailTransportTests/`; `Sources/MailIMAP/Transport.swift`, `ServerNameVerification.swift`, `ResponseBridge.swift` (its `TimeoutClock`), `IMAPConfiguration.swift`; the TLS tests of `Tests/MailIMAPTests/` that move.
- Depends on: 0025 accepted.
- Done check: `scripts/check.sh` passes and `scripts/integration.sh` passes, with no IMAP test changed except moved ones. Pass or fail.
- Exclusive: `Package.swift`.

### B1. Writing MIME (before acceptance)

- Outcome: the core writes an RFC 5322 message to a file: header fields with RFC 2047 encoded words and folding, address lists, RFC 2231 file names, quoted-printable and base64 encoders that stream, format=flowed text (RFC 3676, quote depth as a run of ">"), multipart/mixed with attachments read and encoded in chunks, Message-ID (random, the sender's domain) and Date (UTC); no header naming the app. The writer takes a transfer encoding for each text part; the default is quoted-printable for text that is not 7-bit, and attachments are base64, so nothing it writes by default needs 8BITMIME (0027). Only a non-ASCII address (one whose local part is not ASCII) is written as UTF-8 in the headers (RFC 6532), and the writer says so, since such a message needs SMTPUTF8 (0025).
- Touches: new files in `Sources/MailContent/` and `Tests/MailContentTests/` only (no new target, so `Package.swift` is untouched).
- Depends on: nothing. Plain text only, the header rules and UTC dates follow the proposed 0026 and 0027; if the owner answers otherwise, they are small changes here.
- Done check: `scripts/check.sh` passes, and `swift test --filter MailContentTests` includes round trips: every message written is read back by the existing parser with the same headers, text and attachment bytes, including non-ASCII names and subjects, lines starting with a dot or "From ", the 998-byte line limit, every default-written message 7-bit except the UTF-8 headers of one with a non-ASCII address (reported as needing SMTPUTF8), and a 50 MB attachment written with bounded memory (checked by the writer's buffer high-water mark, not by timing). Pass or fail.

### B2. Replies and forwards (after 0027)

- Outcome: from a stored message, the core derives a reply, a reply to all and a forward: recipients (Reply-To, own address removed, no duplicates), subject prefixes, In-Reply-To and References, the attribution line and quoted text one level deeper (">> text"; an HTML-only original from its plain rendering), and for a forward the header block and the original's attachments.
- Touches: new files in `Sources/MailContent/` and `Tests/MailContentTests/`.
- Depends on: B1; 0026 and 0027 accepted.
- Done check: `scripts/check.sh` passes, with tests over the content corpus for each derivation (missing Message-ID, long References, Reply-To lists, own address in Cc in another case, nested quotes read back at the right depth by `FlowedText`, HTML-only original, attachments inside a nested message). Pass or fail.

### C. SMTP client (after 0025)

- Outcome: a portable SMTP submission client as 0025 describes: implicit TLS and STARTTLS without downgrade, AUTH PLAIN and LOGIN (XOAUTH2 written and unit-tested, used in stage 5), SIZE, ENHANCEDSTATUSCODES, SMTPUTF8 for a message with a non-ASCII address (with 8BITMIME where offered), 8BITMIME only for a message with 8-bit bytes, the message streamed from a file, bounded reply lines, timeouts from an injected clock, cancellation, classified results including "may have been accepted" and whether the server answered at all (0026's bound counts only answered failures), a 552 or enhanced 5.5.3 to RCPT after at least one recipient was accepted classified as the recipient limit (temporary, as 452; RFC 5321 4.5.3.1.10, RFC 3463) with the number accepted and any limit the answer names, and a check that connects and authenticates without sending.
- Touches: `Package.swift`; new `Sources/MailSMTP/`, `Tests/MailSMTPTests/` (with a scripted SMTP server like the IMAP tests' `ScriptedServer`), `Tests/MailSMTPIntegrationTests/`; `scripts/integration.sh` (runs the new suite and fails when it is skipped, as for the other suites).
- Depends on: A and D.
- Done check: `scripts/check.sh` passes, with scripted-server tests for each step's 4xx and 5xx, a refused recipient (452 and 550), 552 and 5.5.3 at the third RCPT (the recipient limit, two accepted) and 552 at the first (refused for good), connection refused and a timeout before the greeting (no answer), the answer lost after the terminator (result "may have been accepted"), the connection closed during data (result "not sent"), STARTTLS not offered and failed (nothing sent in clear), STARTTLS response injection (plaintext sent after the 220 to STARTTLS is discarded, not read as a reply), capabilities read again after TLS with the earlier ones thrown away (RFC 3207 4.2: a server that offered AUTH PLAIN before TLS and only LOGIN after gets LOGIN), an over-long reply line, a timeout driven by the clock, cancellation during data; and `scripts/integration.sh` passes with the new suite sending through Dovecot's submission service. Pass or fail.
- Exclusive: `Package.swift`, `scripts/integration.sh`.

### D. Test server with submission (before acceptance)

- Outcome: `scripts/mail-test-server.sh start` also runs Dovecot's submission service (plaintext and behind the TLS proxy) and LMTP, with a small standard-library relay that hands submitted mail to LMTP, and exports its ports; `scripts/integration.sh` checks that a message submitted for `bob` arrives in bob's INBOX and that a wrong password and an unknown recipient are refused. It also settles how STARTTLS is tested: the harness runs Dovecot without TLS because Homebrew Dovecot 2.4.3 on macOS drops every TLS session, STARTTLS included, right after login (`scripts/mail-test-server.sh`, lines 9-12), so giving Dovecot the test certificate for submission may hit the same fault; otherwise STARTTLS is tested against C's scripted server only.
- What D found about STARTTLS: Dovecot 2.4.3's own TLS drops a submission session right after AUTH, as it does an IMAP session after LOGIN, so Dovecot runs without TLS: implicit TLS goes through the TLS proxy, and STARTTLS through a front in Python that offers STARTTLS, refuses AUTH and MAIL before it, and requires a new EHLO after the handshake. Dovecot relays with BDAT when the next hop advertises CHUNKING, so the relay does not advertise it. Homebrew's Dovecot does not offer SMTPUTF8, so a non-ASCII address cannot be tested against it and is covered by unit tests only. `EHLO [127.0.0.1]` is accepted; an unknown recipient is refused at RCPT with 550 5.1.1; an oversized message with 552 5.2.3. The size limit is MAIL_TEST_SMTP_MAX_SIZE, 1 MiB by default.
- Touches: `scripts/mail-test-server.sh`, new `scripts/mail-test-smtp-relay.py`, `scripts/integration.sh`, the CI workflow's integration job if it needs anything new, CLAUDE.md's description of the scripts.
- Depends on: nothing.
- Done check: `scripts/integration.sh` passes, including the new submission checks, and leaves no process behind (its existing leftover check). Pass or fail.
- Exclusive: `scripts/integration.sh`, CLAUDE.md.

### F1. A second credential for the outgoing server (after 0026)

- Outcome: the credential store can hold, beside the account's secret, a separate outgoing secret as a second Keychain item of the account (0012's rules: synchronizable, never elsewhere); reading the outgoing secret falls back to the account's secret; removing the account's secrets removes both.
- Touches: `Sources/MailCredentials/` (the protocol and `InMemoryCredentialStore`), `Sources/MailCredentialsKeychain/`, and every other conformer of `CredentialStore`: `Sources/MailCLI/InsecureTestCredentialStore.swift`, `Sources/MailCLI/ObservedCredentialStore.swift`, `Sources/MailCLI/MailCLI.swift` (`NoCredentialStore`), `Tests/MailEngineTests/MailEngineTests.swift` (`ScriptedCredentialStore`), `Tests/MailAppModelTests/Harness.swift` (`RecordingCredentialStore`), `Tests/MailCLITests/Harness.swift` (`FailingReadsStore`); `Tests/MailCredentialsTests/`, `Tests/MailCredentialsKeychainTests/`.
- Depends on: 0026 accepted. Not on C: runs beside C and B2, which edit none of these files.
- Done check: `scripts/check.sh` passes; `MAIL_KEYCHAIN_TESTS=1 swift test --filter MailCredentialsKeychainTests` passes (opt-in, run by the piece's author and reported in the pull request). Pass or fail.

### E. Provider interface: submit, check, append (after 0026)

- Outcome: the provider interface gains submit, check the outgoing server (connect and authenticate, nothing sent), add a message to a mailbox, and whether the provider files sent mail itself, in terms that are not SMTP's or IMAP's (0026). The IMAP provider implements them with the SMTP client, reading the outgoing secret from F1, and with IMAP APPEND (new identifiers from APPENDUID when the server reports them). The fake provider and fake server can script every submission outcome and append failures.
- Touches: `Package.swift` (`MailProviderIMAP` and `MailProviderIntegrationTests` depend on `MailSMTP`); `Sources/MailProvider/`, `Sources/MailProviderIMAP/`, `Sources/MailProviderTestSupport/`, `Sources/MailIMAP/IMAPConnection+Writes.swift` (APPEND), their tests, `Tests/MailProviderIntegrationTests/` (already run by `scripts/integration.sh`).
- Depends on: C and F1; 0026 accepted.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with a provider-level check and send through Dovecot and an append into alice's Sent read back over IMAP. Pass or fail.
- Exclusive: `Package.swift`.

### F2. Outgoing server settings (after 0026)

- Outcome: an account's outgoing server can be set and checked through the provider's check (0005; nothing sent); the command-line client gains `account set-outgoing` (host, port, security including STARTTLS, username, `--password-stdin` for a different outgoing password); `account list` shows it.
- Touches: `Sources/MailEngine/MailEngine.swift`, `Sources/MailCLI/AccountCommands.swift`, their tests, docs/cli.md (the account section). The store already writes every outgoing column (`MailDatabase.updateAccount`), so `Sources/MailStore/` is untouched.
- Depends on: E (and so C and F1). Not on G1.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with `account set-outgoing` checked against Dovecot's submission service (a wrong password refused with `authenticationRejected`). Pass or fail.

### G1. Store: outbox, drafts, Sent copies (after 0026 and 0027)

- Outcome: a schema version with the outbox (per account, oldest first, with the saved step of the current attempt, the count of failures the server answered and the first one's time, and the last error), outgoing message files beside the bodies, local drafts with their attachments (a returned message among them), the per-account Sent settings (chosen Sent mailbox, Sent-copy mode, the last known size limit), an append kind in the 0020 queue for Sent copies (a local message row in Sent with no identifier until proven), and a mark for a copy kept on this device only. Removing an account with unsent outbox entries fails unless discarding them is asked for explicitly (no silent cascade, unlike `pendingOperation` today).
- Touches: `Sources/MailStore/` (`Schema.swift`, `MailDatabase.swift` for account removal, and new files), `Sources/MailModel/` (outgoing types), `Tests/MailStoreTests/`.
- Depends on: 0026 and 0027 accepted. Runs beside E.
- Done check: `scripts/check.sh` passes, with migration tests from the current schema, tests that every state change of an outbox entry is one transaction, and a test that removing an account with unsent mail fails unless asked to discard. Pass or fail.
- Exclusive: `Sources/MailStore/Schema.swift`.

### G2. Sync sends the outbox (after 0026)

- Outcome: the syncing process sends each account's outbox oldest first before each pass and as soon as a message is queued, following 0026: retry with backoff, a message that cannot reach the server waiting for as long as it takes and one the server keeps refusing for now returned at the bound above, a later message not held back by one in backoff or awaiting the user, the whole account held by a rejected password, a refused message returned as a draft, never a resend after the terminator, then the Sent copy through the queue (or a targeted sync of Sent where the provider files it), a copy refused for good kept locally and reported. It records each outbox entry's state and last error in the store and reports each account's queued, waiting (with the last error), returned and "may have been sent" messages in the sync status types it owns; the `status` command shows them in H2.
- Touches: `Sources/MailSync/` (a new `AccountSyncer+Outbox.swift`, the pass's order, `SyncStatus.swift`), `Tests/MailSyncTests/`.
- Depends on: E, G1. Runs beside F2.
- Done check: `scripts/check.sh` passes, with fake-provider tests for each 0026 rule, a crash simulated after every saved step (the store reopened, nothing sent twice, nothing lost), a lost answer before and after the terminator, an account offline for 72 hours on the manual clock (every attempt refused, timed out or failing TLS before any answer) that returns nothing, shows the message waiting with the last error and sends it once the provider answers again, 4xx answers (452 at every attempt, and 421 at the greeting) reaching the bound and returning the message with offline failures between them not counted, the recipient limit (552 after two accepted) returned at the bound saying two recipients were accepted, a message behind one in backoff sent, two accounts where one fails, no Sent mailbox, a Sent copy refused for good (kept, marked, reported), and the provider filing its own copy; all driven by `ManualSyncClock`. Pass or fail.

### H1. Engine: composing and sending (after 0026 and 0027)

- Outcome: the facade both clients use: create, save and discard drafts (new, reply, reply to all, forward, with attachments), list and send drafts, send (size checked against the known limit), list the outbox (each message's state and last error) and act on it (send again, mark as sent, discard), set the Sent mailbox and the Sent-copy mode, retry a copy kept on this device only, and remove an account with unsent mail only when told to discard it.
- Touches: new `Sources/MailEngine/MailEngine+Compose.swift`, `Sources/MailEngine/MailEngine.swift` (account removal), `Tests/MailEngineTests/`, `Tests/MailEngineIntegrationTests/`.
- Depends on: B2, F2, G2.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with an engine-level reply sent through Dovecot that arrives with correct References and appears in alice's Sent once. Pass or fail.

### H2. Command-line client (after 0026)

- Outcome: `send` (flags, the body from standard input or a file, attachments by path), `reply [--all]`, `forward`, `outbox` (list, send again, mark as sent, discard, and `outbox retry-copy` for a Sent copy kept on this device only, which `outbox list` also shows), `drafts` (list, show, send, discard; a draft's text cannot be edited in the command-line client: discard it and send anew), `status` showing each account's queued, waiting (with the last error), returned and "may have been sent" messages and its Sent copies kept on this device only, account settings for the Sent mailbox and the Sent-copy mode in the style of `delete --trash PATH`, and `account remove` refusing with unsent mail unless a flag confirms discarding it; all with `--json` and the existing exit statuses and error codes (new codes listed in docs/cli.md); they record first and send at once when no other process syncs.
- Touches: new `Sources/MailCLI/ComposeCommands.swift`, `Sources/MailCLI/MailCLI.swift` (registration), `Sources/MailCLI/AccountCommands.swift`, `Sources/MailCLI/ReadCommands.swift` (`StatusCommand`), `Tests/MailCLITests/`, `Tests/MailCLIIntegrationTests/`, docs/cli.md (the new commands, and `status` with its JSON).
- Depends on: H1. Runs beside I.
- Done check: `scripts/check.sh` passes, and `scripts/integration.sh` passes with `send` from standard input, `reply --all` and `forward` with an attachment checked in bob's INBOX and alice's Sent, and a send refused for good listed by `drafts` and discarded. Pass or fail.

### I. macOS app (after 0026 and 0027)

- Outcome: a compose window (To, Cc, Bcc, Subject, the account to send from, attachments), Reply, Reply All and Forward on the reading view, drafts saved as the user types and restored after a relaunch, an outbox showing waiting messages with the last error and "may have been sent" asking the user, returned messages opening as drafts, the Sent settings, outgoing settings in the add-account flow, and account removal asking before discarding unsent mail.
- Touches: `Sources/MailAppModel/` (new compose and outbox models), `Sources/MailAppUI/` (new views), `Tests/MailAppModelTests/`, `Tests/MailAppUITests/`, `App/` if the target needs anything.
- Depends on: H1. Runs beside H2.
- Done check: `scripts/check.sh` passes with new `MailAppModelTests` (which run on Linux too) for at least: a draft restored after the model is rebuilt over the same store (a relaunch); the autosave written after a change, driven by a manual clock; the "may have been sent" prompt offering Send again and Mark as sent; Send refused over the known size limit, naming it; a refused message reopened as a draft naming the refused address; account removal with unsent mail asking first. The CI `app` job builds the app. Pass or fail.

### J. Close the stage

- Outcome: docs/known-limitations.md, README and docs/cli.md say what is true; this plan and the evaluation are deleted; the coordinator rewrites the roadmap.
- Depends on: every other piece.
- Done check: `scripts/check.sh` passes and `git ls-files docs/plans` prints nothing. Pass or fail.

## Order (at most three at once)

1. B1 and D (before acceptance); A as soon as 0025 is accepted (A and D share no file).
2. C (after A and D), F1 and B2 (once 0026 and 0027 are accepted).
3. E (after C and F1) and G1 together.
4. F2 as soon as E is done (beside G1 if it is still running), and G2 once E and G1 are (F2 edits `Sources/MailEngine/`, `Sources/MailCLI/` and docs/cli.md, G1 `Sources/MailStore/` and `Sources/MailModel/`, G2 only `Sources/MailSync/`).
5. H1.
6. H2 and I together, then J.

## Test strategy

- Unit, in the fast check: the MIME writer by round trips through our parser; the SMTP client against a scripted server for every reply at every step, STARTTLS injection included, with timeouts driven by an injected clock; the outbox and Sent copies through the fake provider, with a crash simulated after each saved step; the engine, the app's models and the command-line client against the fake provider.
- Real server, in `scripts/integration.sh`: Dovecot's submission service through the harness's relay into LMTP, read back over IMAP; plaintext and behind the TLS proxy.
- Manual, by the owner on real accounts before the stage is called done: one send each through Gmail, iCloud, Yandex, Mail.ru and Fastmail with an app password, checking that the Sent copy appears once, that `EHLO [127.0.0.1]` is accepted, and that the presets' outgoing servers work. Results go into docs/known-limitations.md.

## Risks

- A provider files a Sent copy where we expect none, or none where we expect one: a doubled or a missing Sent copy (never a lost message); the per-account setting corrects it.
- A provider refuses the address-literal EHLO, a From it does not consider the account's, or a large message without saying so before the data.
- Users whose network blocks ports 465 and 587; Microsoft 365 tenants with SMTP AUTH disabled (0005 already names Graph for them).
- Unverified: Microsoft is retiring basic authentication for SMTP (Outlook.com and Exchange Online), so Microsoft accounts may not be able to send with a password before OAuth arrives in stage 5.
- A message with more recipients than the server takes per transaction cannot be sent in this stage; it returns to the user naming the limit, or how many recipients were accepted when the server names none.
- The outbox's crash points are many; a missed one is a duplicate or a loss. G2's tests enumerate the saved steps.
- Submission servers add a `Received` header with the user's IP address; the client cannot prevent it (to be listed in docs/known-limitations.md).

## Questions for the owner

1. Build our own SMTP client on SwiftNIO rather than use a library? Recommended: yes ([0025](../decisions/0025-smtp-client.md)); no library passes the checklist.
2. When the server refuses a recipient, send to nobody rather than to the others? Recommended: yes ([0026](../decisions/0026-sending-mail.md)): refused for good, the message returns as a draft naming the address, since a partial send followed by a corrected resend would give the others a duplicate. Refused for now, it is retried, but not for ever: after the bound above, which counts only failures the server answered, the message returns to the user. This includes a server that takes fewer recipients per transaction than the message has (452, or 552 after a recipient was accepted): such a message cannot be sent in this stage and comes back naming the limit, or how many recipients were accepted, because splitting it over several transactions is left out (0027). Being offline never counts: a message that cannot reach the server waits, shown with the last error, for as long as it takes.
3. When the answer is lost after the whole message went out, never resend automatically and ask the user? Recommended: yes (0026). This differs on purpose from 0020, which repeats a lost move: a duplicate move is invisible to others, a duplicate message is not.
4. Sent copies: skip our own copy for providers known to file one (by provider kind: Gmail, Microsoft, Fastmail), append it for all others, with a per-account setting to correct either way or turn copies off? Recommended: yes (0026).
5. A Sent copy the server refuses for good (over quota, too large) is never removed locally: it stays in Sent marked as kept on this device only, is reported, and can be retried. This departs from accepted 0020, which drops a refused operation and undoes its local effect, and would here delete the user's only record of a sent message. Accept the departure? Recommended: yes (0026).
6. Write the Date header in UTC, so messages do not reveal the user's time zone? Recommended: yes (0026).
7. Store a different outgoing password, where a server needs one, as a second Keychain item of the account? Recommended: yes (0026, under 0012's rules).
8. Plain text only (format=flowed, a 7-bit body on the wire), with no HTML part even when replying to HTML? Recommended: yes ([0027](../decisions/0027-composing-and-drafts.md)); rich text is a stage of its own.
9. Drafts on this device only in this stage, nothing written to the server's Drafts mailbox? Recommended: yes (0027); drafts across devices come with the iPhone stage.
10. One sender identity per account, aliases later? Recommended: yes (0026).

## Record housekeeping

Open points in accepted records that stage 2 settled or narrowed. Accepted records are not edited to change a decision; this list is for the owner, who may add links to where each point was settled (allowed by the records' rules) or let a later record mention them.

- 0019, "the Observation module on Linux ... has not run in this project's Linux job yet": settled. `MailAppModel` (Observation, no SwiftUI) is built and tested in the Linux job (`swift:6.2`) since stage 2.
- 0019, "ad hoc signatures change with every build, so the Keychain ... and perhaps macOS's protection of app containers may ask again after each rebuild": narrowed. Relaunching a rebuilt app on an existing container showed no prompt; the Keychain prompt is still unchecked (docs/known-limitations.md, "Keychain prompts after a rebuild are unchecked").
- 0019, app group with a free personal team: still open (waits for the owner's developer account).
- 0021, "SwiftSoup's speed on very large newsletters is unmeasured": settled. The sanitiser was measured on 1 MB, 5 MB and 9 MB newsletters and hostile shapes, and limits were set (10 MB, 400,000 nodes; docs/known-limitations.md, "Very large or deeply nested HTML is simplified"; the opt-in measurement in CLAUDE.md).
- 0021, "its own Linux CI runs Swift 6.0 and 6.1, not 6.2": settled for this project. Our Linux job builds and tests SwiftSoup with `swift:6.2`.
- 0021, "which multi-byte charsets Foundation decodes on Linux": narrowed. On Apple platforms they are decoded with the system's converters since stage 2; the Linux decoder, and so this question, moved to the Linux stage (docs/known-limitations.md, "Japanese, Chinese and Korean charsets are decoded on Apple platforms only").
- Also found, outside 0019 and 0021: 0020's open point on whether `show` marks a message read was settled by the owner (it does not; docs/cli.md), and 0016's open point on NIOSSL or Network.framework is answered for now by 0017.
