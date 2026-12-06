# Stage 3: how the core sends mail (evaluation)

Written 2026-12-06 at the start of stage 3. It answers two questions: which code speaks SMTP for the core, and what the stage's integration tests send through. Decision record [0025](../decisions/0025-smtp-client.md) (Proposed) states the conclusion; this file holds the evidence and is deleted with the stage plan when the stage ends.

## Candidates

| Candidate | Version read | Licence | Built on |
|---|---|---|---|
| Own client on SwiftNIO, sharing the IMAP client's TLS code (learning from apple/swift-nio-examples `NIOSMTP`) | spike, below | ours (Apache-2.0); SwiftNIO Apache-2.0 | swift-nio, swift-nio-ssl (already pinned) |
| sersoft-gmbh/swift-smtp | 2.19.0 (2026-09-24) | Apache-2.0 | swift-nio, swift-nio-ssl, swift-nio-extras, swift-algorithms |
| Cocoanetics/SwiftMail (its SMTP half) | 1.18.0 (2026-11-21) | BSD-2-Clause | swift-nio, swift-nio-ssl, swift-nio-imap by revision |
| PerfectlySoft/Perfect-SMTP | 6.0.1 (2026-10-26) | Apache-2.0 | swift-nio, swift-crypto, own DNS resolver |
| Kitura/Swift-SMTP | 6.0.0 (2021-12-31) | Apache-2.0 | BlueSocket, BlueSSLService (not NIO) |

Dropped at the first look: Joannis/SMTPKitten (no licence file, so no permission to use it; 1.0.0-beta.1), Mikroservices/Smtp (MIT, needs Vapor 4), BinaryBirds/swift-nio-smtp (MIT, 1.0.0-beta.1, no users, AUTH LOGIN only), onevcat/Hedwig (MIT, a Swift 3 manifest, unmaintained), and several GPL-3.0 projects found by the same search (excluded by 0003).

## How it was evaluated

- Libraries: the tagged sources were downloaded as tarballs into a temporary directory and read; project health comes from GitHub's API (stars, last push, release dates, contributors). Nothing of theirs was built or run: each was excluded by its source before a build would have told more.
- Own client: a throwaway spike (about 170 lines of Swift on swift-nio 2.105.3, the version this package pins) in a temporary directory outside the repository, removed afterwards. It sends one message: EHLO, AUTH PLAIN, MAIL FROM with SIZE and BODY=8BITMIME, RCPT per recipient, DATA streamed from a file in 64 KB chunks through `NIOAsyncChannel` (which waits while the socket is not writable), with dot-stuffing and bare-LF-to-CRLF conversion done chunk by chunk, and classifies a failure by whether the end-of-data terminator had been written.
- Servers, all run as the current user on free localhost ports, each under a time limit, and stopped afterwards: Homebrew Dovecot 2.4.3 (already installed for the IMAP tests) with its submission service; a 70-line standard-library Python relay that hands Dovecot's submission output to Dovecot's own LMTP, so mail is delivered into a local mailbox; and a 40-line Python server that reads a message and closes without answering. No mail went to any real server.

## Checklist

"Own" means what the spike showed or what a production client must add; "no" names the source line that shows the gap.

| Item | Own client on SwiftNIO | swift-smtp | SwiftMail | Perfect-SMTP | Kitura Swift-SMTP |
|---|---|---|---|---|---|
| Licence (0003) | Apache-2.0 | Apache-2.0 | BSD-2-Clause | Apache-2.0 | Apache-2.0 |
| Resolves beside our pins | yes (no new package) | yes, adds swift-nio-extras and swift-algorithms | **no**: pins swift-nio-imap by revision `14ad3887` (Package.swift:62), 22 commits away from our exact 0.5.0, and SwiftPM refuses a revision dependency under a versioned package | yes, adds swift-crypto, own DNS and DKIM code | yes, adds BlueSocket |
| Linux (0017) | yes (NIO) | yes | yes | yes | yes |
| iOS and watchOS | as the IMAP client | unverified | unverified | **no**: "iOS, tvOS and watchOS are not supported: this is a server-side package" (README.md:70) | iOS yes, watchOS unverified |
| Custom trust roots (tests, self-hosted servers) | yes, the IMAP client's code | **no**: one shared `NIOSSLContext(configuration: .makeClientConfiguration())` (Mailer.swift:15) | yes, `.customRoots(_, includeSystemRoots:)` (MailTransportSecurity.swift:47) | no TLS settings in its relay configuration (RelayTransport.swift) | own BlueSSLService settings |
| Server name checked as the IMAP client does | yes, shared | system default only | own policy | default | BlueSSLService |
| Timeouts: connect and inactivity | yes, with an injected clock as in IMAP | connect only (`connectionTimeOut`, Mailer.swift:91) | connect and whole-submission | yes | socket timeouts |
| Cancellation | yes (structured concurrency, as the IMAP client) | no: an `EventLoopFuture` API | yes (async) | yes (async) | no |
| Streams a large message, held once at most | yes: 30 MB sent with 1.4 MB peak memory footprint (below) | **no**: the whole message is one `ByteBuffer`, dot-stuffed into a second one (SMTPRequestEncoder.swift:24-31) | **no**: `sendRawMessage(_: Data, ...)` (SMTPServer+Send.swift:132) | unverified | no |
| AUTH PLAIN, LOGIN | yes (PLAIN run, LOGIN trivial) | LOGIN only (SMTPRequestEncoder.swift:41) | yes (PlainAuthCommand.swift:55, LoginAuthCommand.swift:40) | yes | yes |
| AUTH XOAUTH2 (stage 5) | to write, as IMAP's | no | yes (XOAuth2AuthCommand.swift:24) | yes (SASLMechanism.swift) | yes (AuthMethod.swift:28) |
| Implicit TLS (465) and STARTTLS (587) | to write; STARTTLS refused unless offered, never downgraded | both, but `.ifAvailable` sends in clear when the server does not offer STARTTLS (Configuration.swift:115) | both | both | both |
| Reads EHLO capabilities | yes | **no**: continuation lines are dropped (`case (_, "-"): break`, SMTPResponseDecoder.swift:17), so no SIZE, 8BITMIME or SMTPUTF8 | yes (SMTPServer+Capabilities.swift) | yes (Capabilities.swift:52-55) | yes |
| SIZE | yes: declared in MAIL FROM; Dovecot refused `SIZE=2000000` over its 1 MB limit with `552 5.2.3` | no | yes | yes | no |
| 8BITMIME | yes (`BODY=8BITMIME` sent, 8-bit body delivered intact; our composed messages need it only with a non-ASCII address, beside SMTPUTF8, 0025) | no | yes | yes | no |
| SMTPUTF8 (non-ASCII addresses) | to write, only when an address needs it | no | not found | no: "Non-ASCII addresses are rejected" (AddressSyntax.swift:26) | no |
| Enhanced status codes | yes (`5.7.8`, `5.1.1`, `5.2.3` read) | no | not found | yes | no |
| Temporary, permanent and authentication failures told apart | yes, by reply class and the command that failed | **no**: every non-2xx/3xx is `ServerError(serverMessage:)` (SMTPResponseDecoder.swift:18) | yes (`SMTPSendError`, with retryable / permanent / unsafeToRetry) | yes | partly |
| A refused recipient reported apart from the others | yes (each RCPT answer kept) | no: the first refusal fails the send | no: the first RCPT refusal aborts | yes (`DeliveryResult` per recipient) | no |
| "May have been sent" (no answer after the terminator) told apart from "not sent" | yes, both seen (below) | no | yes (`ambiguous`, SMTPSendError.swift:75) | yes (`ambiguous`, DeliveryResult.swift:34) | no |
| EHLO name leaks nothing | yes: an address literal `[127.0.0.1]` | **no**: sends the server's host name as its own | yes: `[127.0.0.1]` (SMTPServer.swift:64) | "localhost" (RelayTransport.swift:41) | "localhost" (SMTP.swift:71) |
| Adds no identifying headers | ours to decide | builds its own `Message-ID` from the send time (Email+MIME.swift:286) | can send raw bytes | can send raw bytes | builds headers |

### Project health

| | Last release | Last push | Stars | Maintainers |
|---|---|---|---|---|
| swift-smtp | 2.19.0, 2026-09-24 | 2026-12-04 | 51 | one (73 commits; the rest dependabot) |
| SwiftMail | 1.18.0, 2026-11-21 | 2026-12-01 | (not recorded) | one |
| Perfect-SMTP | 6.0.1, 2026-10-26 (a from-scratch rewrite) | (not recorded) | (not recorded) | mainly one |
| Kitura Swift-SMTP | 6.0.0, 2021-12-31 | 2025-04 | (not recorded) | community, dormant |

## Spike results

Dovecot 2.4.3 submission, plaintext on localhost, `submission_max_mail_size = 100M` (1M for the size checks):

- Before login, EHLO advertised `8BITMIME, AUTH PLAIN LOGIN, BURL imap, CHUNKING, ENHANCEDSTATUSCODES, SIZE, PIPELINING`; after login the same set without AUTH mechanisms. No SMTPUTF8.
- Wrong password: `535 5.7.8 Authentication failed.` Right password: `235 2.7.0 Logged in.`
- A message of 31,457,557 bytes with LF line ends, a line starting with a dot every 100 lines, and no final line end: streamed as 31,895,437 bytes of DATA, accepted with `250 2.0.0 ... Saved` in 1.6 s. The whole process: 9.9 MB maximum resident set, **1.4 MB peak memory footprint** (`/usr/bin/time -l`). The delivered copy had CRLF line ends, its 4,336 dot lines un-stuffed exactly once, 8-bit UTF-8 intact, and the last line closed with CRLF.
- Two recipients, one unknown: `250 2.1.5 OK` for one, `550 5.1.1 <nobody@localhost> User doesn't exist` for the other; the message then went to the accepted one only. So a refused recipient does not stop the server from accepting the message for the others: the client must decide what to do (see 0026).
- `MAIL FROM ... SIZE=2000000` over a 1 MB limit: `552 5.2.3 Message size exceeds administrative limit` before any data was sent. The same message without SIZE: refused with the same reply after the data, so declaring SIZE saves the upload.
- A server that reads the whole message and closes without answering: the client saw the connection close while waiting for the reply to end of data, with the terminator already written: **outcome unknown**, never safe to resend silently. A server that closes after 1 MB of data: the next write failed (`I/O on closed channel`) before the terminator: **not sent**, safe to retry. The difference is exactly whether the terminator was handed to the socket, which the client knows.
- Dovecot's submission service put no copy in the sender's Sent mailbox (0 messages), so with this server the client must append one.
- The delivered message gained two `Received:` headers from the servers, the first naming the client's address (`from [127.0.0.1] ([127.0.0.1])`). A real submission server adds the user's IP address the same way; the client cannot stop it.

## Recommendation

Own SMTP client on SwiftNIO, in a new portable module, with the TLS, trust, server-name check and timeout code shared with the IMAP client rather than copied (0025). It is the only option that streams a message from disk, accepts custom trust roots, runs on every target platform, tells "may have been sent" from "not sent", and adds no dependency. The protocol is small: apple/swift-nio-examples' `NIOSMTP` does a whole send in about 340 lines (encoder 69, decoder 81, handler 192), and the spike covered the hard parts in 170. Production work that remains: STARTTLS with no downgrade (discarding anything received before TLS is up, reading the capabilities again after it), implicit TLS, AUTH LOGIN and XOAUTH2, SMTPUTF8 when an address needs it, bounded reply lines, a scripted-server test suite like the IMAP client's.

SwiftMail's error model (phase, acceptance, retry disposition) is the best design reference found and is worth copying in spirit. It cannot be used as a dependency while it pins swift-nio-imap by revision, and its single product brings its whole IMAP client along.

### Risks of the recommendation

- We own one more protocol client; servers differ (for example in how they answer a pipelined or malformed command). Mitigated by a scripted-server suite and the real-server integration tests.
- The spike did not run TLS: STARTTLS and implicit TLS are untested in this evaluation, though the TLS code is the IMAP client's, which is tested.

## Integration tests: what they send through

- **Homebrew Dovecot's submission service**, in the throwaway server that `scripts/mail-test-server.sh` already starts (`protocols` gains `submission lmtp`; listeners on free ports; TLS in front through the existing TLS proxy, so both implicit TLS and the plaintext loopback path are exercised; STARTTLS needs a server that speaks it, see below).
- **A small relay in the harness** (standard-library Python, as the existing TLS proxy is), because Dovecot's submission service only relays to another SMTP server and its LMTP refuses EHLO (`500 5.5.1 Unknown command` when pointed at LMTP directly). The relay translates EHLO into LHLO, passes MAIL and RCPT through so recipient refusals are real, and after DATA reads one LMTP reply per accepted recipient. It must hide `CHUNKING` from submission (BDAT is not line-based; with it, the relay hung). Then a test sends through submission and reads the delivered message over IMAP.
- Dovecot needs `auth_username_format = %{user | username | lower}` so that `bob@localhost` finds the passwd-file user `bob`.
- **Failure injection stays in unit tests**: a scripted SMTP server in Swift (like the IMAP client's `ScriptedServer`) for 4xx and 5xx at each step, per-recipient refusals, the answer lost after the terminator, a connection closed during data, slow servers driven by an injected clock.
- **STARTTLS**: Dovecot's submission service speaks it once Dovecot itself has TLS, but the harness keeps Dovecot on plaintext and puts TLS in a proxy for a reason: `scripts/mail-test-server.sh` (lines 9-12) records that Homebrew Dovecot 2.4.3 on macOS drops every TLS session, implicit TLS and STARTTLS, right after login. Giving Dovecot the test certificate for submission is therefore not straightforward and may hit the same fault (untested for submission); otherwise STARTTLS is tested against the scripted server only. Settled by the harness piece (plan, piece D).
- **Nothing new to install**: Homebrew Dovecot and the system's `python3`, `nc` and `openssl` are already required by `scripts/integration.sh`. macOS ships `/usr/sbin/postfix`, but it needs root, so it is not used.

## How to reproduce

The spike's files were removed. To redo it: start Dovecot with `protocols = imap submission lmtp`, `submission_relay_host = 127.0.0.1`, `submission_relay_port = <relay port>`, `submission_relay_trusted = yes`, `submission_max_mail_size`, `auth_username_format` as above, and listeners for `submission-login` and `lmtp`; run a relay as described; send with any SMTP client (the spike used Python's `smtplib` for the protocol probes and a Swift client for streaming).

## Not verified

- Every claim about a library comes from reading its source at the version named; none was built or run.
- Perfect-SMTP's memory use with a large message, and Kitura Swift-SMTP on watchOS.
- Star counts for SwiftMail, Perfect-SMTP and Kitura Swift-SMTP, and Perfect-SMTP's last push, were not recorded.
- iOS and watchOS support of swift-smtp and SwiftMail (not built for those platforms).
- That hiding `CHUNKING` is what cured the relay's hang: the run that hung and the run that passed differed only in that, but the relay's log of the hung run was not examined.
- STARTTLS and implicit TLS with the own client (the spike ran plaintext on localhost only).
- AUTH LOGIN and XOAUTH2 with the own client; SMTPUTF8 (Dovecot does not advertise it).
- That real providers accept `EHLO [127.0.0.1]` (Thunderbird sends an address literal by default; not checked against Gmail, iCloud, Yandex, Mail.ru, Fastmail or Microsoft).
- Which providers put a copy of mail sent by SMTP into Sent themselves. Reported, not checked: Gmail does, and drops a second copy with the same Message-ID ([Mozilla bug 1427619](https://bugzilla.mozilla.org/show_bug.cgi?id=1427619), [GNOME bug 599230](https://bugzilla.gnome.org/show_bug.cgi?id=599230)); Microsoft 365 does since 2018 ([Exchange team blog](https://techcommunity.microsoft.com/blog/exchange/changes-coming-to-the-smtp-authenticated-submission-client-protocol/607825)); Fastmail does by default, configurable ([Fastmail blog](https://fastmail.com/blog/using-the-bcc-and-smtp-copy-features)); iCloud does not ([a user's report](https://gist.github.com/chrisswanda/57fbc7c587f76d8437880657c0893009)); Yandex and Mail.ru unknown.
- The provider presets' outgoing servers (already listed in docs/known-limitations.md for Gmail).
