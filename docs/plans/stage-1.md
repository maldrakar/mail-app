# Stage 1 plan: sync core

Approved by the owner on 2026-12-01. This is the working plan of the stage; it is deleted when the stage ends (see CLAUDE.md). Conclusions that must outlast the stage go into decision records.

## Outcome

Several IMAP accounts sync into a local store on the device. This is proven by automated tests against a local test mail server, and by a run on the owner's real Gmail mailbox through the command-line client (0014).

## Architecture

- Apps and the command-line client call one facade, `MailEngine`. The facade starts sync, and reads and observes the store.
- One sync actor per account asks a provider interface "what changed" and writes the answer to the store in batches.
- The IMAP provider is the first implementation of the provider interface (0005).
- Credentials come from a credential store backed by the Keychain (0012).
- The store is SQLite, multi-account from the start (0006, 0011); bodies are files (0006, 0015).
- **Rule: apps never talk to a mail server directly.** They read the local store and observe its changes. Only sync talks to servers.

```
 macOS app (stage 2+)    command-line client
           \                  /
            v                v
              MailEngine (facade)
             /                \
   starts sync                 reads / observes
           v                         v
  sync actor (one per account) --> local store (SQLite + body files)
        |              |            writes in batches
        v              v
  provider interface   credential store (Keychain)
        |
  IMAP provider --> mail server
```

## How one mailbox syncs

1. Connect and read the server's capabilities.
2. List mailboxes and their roles (inbox, sent, drafts, trash, archive, junk).
3. Check UIDVALIDITY; if it changed, rebuild the local mailbox from scratch.
4. Fetch new messages (headers, flags, structure) in batches, newest first.
5. Fetch flag changes: with CONDSTORE when the server has it, otherwise by re-reading flags.
6. Detect removed messages: with QRESYNC when available, otherwise by comparing UID sets.
7. Save progress after every batch, so an interrupted sync resumes where it stopped.
8. Bodies follow 0015: the last 90 days (a per-account setting) download in the background; older ones on demand.

## Pieces

One pull request per piece. Pieces 3a and 4 always get a reviewer (concurrency, public interface); so does 3b (public interface).

| # | What | Done check | Depends on | Status |
|---|------|------------|------------|--------|
| 0L | Linux CI job: the core builds and passes its unit tests on Linux (0017) | CI runs build and unit tests on a Linux runner on every pull request | none | done |
| 1 | Test mail server harness; evaluation of three IMAP libraries: apple/swift-nio-imap used directly, Cocoanetics/SwiftMail, and one Rust library | Harness starts and stops a local server in tests; evaluation ends in decision record 0016 | none | done: see [0016](../decisions/0016-imap-client-library.md) and the [evaluation](stage-1-imap-evaluation.md) |
| 2 | Data model and SQLite store with migrations, multi-account | Unit tests on an in-memory database cover the schema, migrations and several accounts | none | done |
| 3a | IMAP client layer on swift-nio-imap (0016): connection, TLS, authentication, streaming fetches, timeouts, cancellation, response size limits | Unit tests, and server-backed tests against the local test server | 1 | done |
| 3b | Provider interface; IMAP provider mapping onto the model; credential store interface with a Keychain implementation | Provider tests pass against the local test server | 2, 3a | done |
| 4 | Sync engine: first and repeated sync, new mail, flags, removals, mailbox reset, resume after interruption, several accounts at once | All sync scenarios pass against a scripted fake provider and against the test server | 2, 3b | done |
| 5 | Message bodies on demand and background download per 0015, stored as files | Tests cover the retention period, on-demand fetch and the download queue | 4 | not started |
| 6 | Command-line client; acceptance on the owner's Gmail with an app password; speed measurement on a 50,000-message mailbox | Owner's Gmail syncs and per-mailbox counts match the server; first-sync time recorded | 4 | done except the owner's Gmail acceptance (`mail-app verify --deep`); see [docs/cli.md](../cli.md) and the measurement below |

Pieces 5 and 6 run in parallel.

## Portability

- Per 0017, every piece's code must build and pass its unit tests on Linux as well as on macOS.
- Apple-only code (the Keychain credential store, and later Network.framework, iCloud, on-device ML and UI) sits behind an interface, with the Apple implementation in Apple-only code.
- The network transport is SwiftNIO with swift-nio-ssl on all platforms for now.

## Tests

- **Fast unit tests**, no network, inside `scripts/check.sh`: the store on an in-memory database, and the sync engine against a scripted fake provider.
- **Integration tests** against a real local IMAP server, in a separate script and a separate CI job that runs on every pull request (owner's decision). They never go into `scripts/check.sh`.
  - The server is Dovecot run as an ordinary user process. No Docker: GitHub's macOS runners have none.
  - Each run uses a free port and its own temporary directory, so parallel runs do not collide.
  - Fixtures must include messages with very long header and structure lines (hundreds of recipients, deep MIME trees), longer than swift-nio-imap's default 8,192-byte line limit.

## Exit criteria

- All sync scenarios pass in CI against the test server.
- Two accounts sync at once, and a failure of one does not stop the other.
- An interrupted sync resumes and reaches the same result as an uninterrupted one.
- The owner's Gmail syncs through the command-line client, and per-mailbox message counts match the server.
- First-sync speed is measured on 50,000 messages. The target number is set after the first measurement.

## First-sync measurement

`scripts/measure-first-sync.sh 50000`, run on 2026-12-02 on an Apple M4 Pro (macOS, local Dovecot 2.4 over plaintext on localhost, release build of the command-line client). One INBOX of 50,000 generated messages (205 MB of Maildir: one to three recipients, every 50th message with 150-300 recipients, every 5th subject non-ASCII, some threads and multipart messages), headers only (bodies come with piece 5):

| | Wall time | Rate | Peak memory |
|---|---|---|---|
| First sync | 5.9 s | 8,500 messages/s | 41 MB |
| Second sync, no changes | 0.05 s | | 18 MB |

Database after the first sync: 49 MB. `verify --deep` matched every mailbox. The first sync includes Dovecot building its own index of the mailbox. A real provider over the internet will be slower (latency, TLS, server limits); the owner's Gmail run gives that number. No target is set yet.

## Not in stage 1

- Graphical UI.
- Sending.
- OAuth sign-in for Google and Microsoft (stage 5). Gmail is reached with an app password for now.
- Instant notifications.
- Changes from the device to the server (read, move, delete): stage 2.
- Search.
- Classification.
