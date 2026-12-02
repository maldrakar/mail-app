# Known limitations

What the sync core and the command-line client knowingly leave open at the end of stage 1. Each item was checked against the code when this list was written. Remove an item when it is fixed; add one when a limitation is accepted on purpose.

## Sync

- **Two syncing engines on one store.** The core does not prevent two started sync engines on the same database and bodies directory; each would tidy the bodies as if it were alone, and bodies would be downloaded twice. The command-line client prevents it with a lock on the data directory, and every app built on the core must do the same (decision 0018).
- **Gmail stores some messages twice.** The store keeps one copy per mailbox, so a message that Gmail shows in a label's folder and in All Mail has two header rows and, once downloaded, two body files. The same holds for any server that shows one message in several folders.
- **Per-pass limits can starve late mailboxes.** A pass goes through the mailboxes in the order of the mailbox list and ends after 3 mailboxes in a row, or 5 in all, fail with a failure that may pass. If mailboxes early in the list keep failing, the ones after them are not synced until those stop failing.
- **An unreadable header is skipped, and its mailbox never looks unchanged.** A message whose header cannot be read even at the minimal detail level is not stored and not recorded anywhere. Its mailbox's stored message count then never equals the server's, so every pass does a change fetch for that mailbox instead of skipping it as unchanged.
- **A server that drops the connection on a message stops that mailbox at the same point.** When the server closes the connection while sending a message it cannot read itself, the failure is not tied to that message: the mailbox fails for the pass, and the next pass resumes from what is stored and fails on the same message again.
- **One server path is tested only below the engine.** For a server with change tracking (CONDSTORE) but without quick resynchronisation (QRESYNC), as Gmail is, the provider has tests against a real local server, but the sync engine has none. It is covered so far by a manual acceptance run against a real Gmail account, in which `mail-app verify --deep` reported every mailbox matching.

## Message bodies

- **Five or more failing bodies delay the rest.** A background download run ends as failed after it has lost 5 sessions. Bodies that each break the session for reasons of their own therefore end the run when there are five or more of them, and the rest of the queue waits for the backoff (5 seconds, doubling up to 15 minutes) until those bodies are set aside.
- **A residual window between two processes.** Between the syncing process's clean-up checking that a file name still names the file it locked and deleting it (microseconds), another process can rename a newly fetched body into place under that name. That body is then lost: its record says stored but its file is missing, so it is not served; an on-demand request fetches it again, and the next start's reconciliation records it as not stored.
- **No limit on the bytes a body streams.** The background download skips bodies whose declared size is over 25 MB, but nothing limits how many bytes a body actually sends, so a server that understates a message's size can make the download store any amount.
- **An on-demand fetch does not reset the background download's backoff.** A body fetched on demand proves that the connection works, but the background download still waits out its backoff after earlier failed runs.

## IMAP and TLS

- **No STARTTLS.** Connections use implicit TLS (usually port 993) or, for a local test server only, no encryption. A server that offers only STARTTLS cannot be used.
- **No internationalised server names in the TLS name check.** The client's own check of the certificate's DNS names compares the host name as given, lower-cased; a host name in Unicode is not converted to its ASCII (punycode) form, so it never matches the certificate.
- **TLS errors in the middle of a session are reported as a certificate problem.** Any TLS error after the handshake (other than an unclean shutdown, which counts as a closed connection) is reported as a failed TLS handshake, which the command-line client shows as a certificate error needing attention (exit status 2) rather than as a network failure that may pass.
- **An unbounded map in header fetches.** During a header fetch, the IMAP client keeps the messages whose data has arrived only in part (a server may split one message over several responses) in a map by UID. Nothing bounds the number of entries, so a server that sends partial data for many messages and never completes them makes it grow until the command ends.
- **A server that trickles bytes keeps a one-pass sync alive.** Commands are bounded by an inactivity timeout (60 seconds without a byte), not by a deadline. A server that sends a byte now and then keeps a command, and with it a one-pass `sync`, running indefinitely.

## Command-line client

- **`sync --watch` holds the data-directory lock for as long as it runs.** Other commands that change the data (`account add`, `account remove`, `account set-password`, `account set-retention`, another `sync`) fail with `busy` until it is stopped.
- **An interrupted `sync` can stay blocked on its output.** When standard output is a pipe that nobody reads, an interrupted `sync` stays blocked writing to it and does not exit until the reader reads or goes away.
- **The Gmail outgoing-server preset is unconfirmed.** The preset stores Gmail's documented outgoing server, but nothing sends mail yet, so it has never been used.

## Credentials

- **The Keychain's synchronizable and data-protection paths have never run.** Decision 0012's defaults (items synchronised through iCloud Keychain, in the data protection keychain) need a signed app with a keychain access group entitlement. The command-line client uses the file-based login keychain with local items only, and the opt-in Keychain tests, run unsigned, only check that the other paths fail with a clear missing-entitlement error; they will first run for real in a signed app.
- **A rejected password is remembered for the life of one process only.** A `sync --watch` stops signing in after a rejection, but each new run of `mail-app` signs in once more; a one-pass `sync` scheduled unattended tries the rejected password again on every run, and providers lock accounts after repeated failed sign-ins (see [docs/cli.md](cli.md)).
- **Short secrets are over-redacted in error text.** Error text from the server is cleaned by replacing every occurrence of the secret (and its encoded forms), with no minimum length, so a short password also blanks out unrelated parts of the message that happen to contain the same characters.

## Local data

- **Opening the database can block the calling thread.** Opening the database is synchronous and waits up to 5 seconds while another process writes (SQLite's busy timeout). An app must not open it on its main thread.
- **Local data is not encrypted by the app.** The database and the body files are protected by file permissions only (owner-only), so other programs running as the same user can read them until the apps run sandboxed. Whether to encrypt the local store is an open decision for a later stage and needs a decision record.

## Code structure

- **The store's schema is shaped by IMAP.** Mailbox sync state is stored in IMAP's terms (UID validity, next UID, highest modification sequence), and messages are keyed by mailbox and UID, rather than in terms that do not depend on the provider.
- **The MIME structure type lives in the IMAP module.** The provider-neutral MIME structure that the store keeps as an opaque blob is defined in the IMAP client module, not in the model.
- **Two clock abstractions.** The sync engine waits on its own clock (`SyncClock`), and the IMAP client has a separate one for its connection timeouts (`TimeoutClock`).
- **Several test-server wrappers.** The IMAP, provider and engine integration tests each read the local test server's settings with a wrapper of their own.

## Decision records

- **0001 and 0010.** 0001's decision says the app talks only to the user's mail providers, while 0010 adds the user's own iCloud account as a second network destination; 0001 points to 0010 only in its consequences.
- **0007 and 0010.** 0007 describes a user-defined group as a name, a description and a few example messages, while 0010 syncs groups, their examples included, through iCloud and forbids mail content there, so it keeps examples only "as references or small features", a form 0007 does not mention and 0010 leaves to be designed.
