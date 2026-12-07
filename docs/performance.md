# Performance

Measurements of the sync core, kept so later changes can be compared with them. No target number is set yet.

## First sync of 50,000 messages

Run on 2026-12-02 on an Apple M4 Pro (macOS), with a local Dovecot 2.4 reached over plaintext on localhost and a release build of the command-line client. One INBOX of 50,000 generated messages (205 MB of Maildir: one to three recipients, every 50th message with 150-300 recipients, every 5th subject non-ASCII, some threads and multipart messages). Headers only: the background download of message bodies did not exist yet when this was measured.

| | Wall time | Rate | Peak memory |
|---|---|---|---|
| First sync | 5.9 s | 8,500 messages/s | 41 MB |
| Second sync, no changes | 0.05 s | | 18 MB |

Database after the first sync: 49 MB. `verify --deep` matched every mailbox.

## How to repeat it

```sh
scripts/measure-first-sync.sh [count]   # default count: 50,000
```

The script needs Homebrew Dovecot (`brew install dovecot`). It starts a throwaway Dovecot on localhost, writes `count` generated messages into one INBOX, builds the command-line client in release mode, adds the account, times a first and a second (no-change) one-pass `sync`, runs `verify --deep`, prints wall time, rate, peak memory and database size, and removes everything it created. It is heavy: run it on request only, never from `scripts/check.sh` or `scripts/integration.sh` (see [CLAUDE.md](../CLAUDE.md)).

## What it shows and what it does not

- It shows how fast the core fetches and stores headers, and how cheap a repeated sync of an unchanged mailbox is, when the server costs almost nothing.
- The server is local and the connection is plaintext: there is no network latency, no TLS and no provider limits. A real provider over the internet will be slower; no such measurement is recorded here yet.
- The first sync includes Dovecot building its own index of the mailbox.
- The client is a release build; a debug build was not measured.
- Headers only: a one-pass `sync` ends when the headers are stored, so message bodies are not part of the time, also when the script is run today. Bodies download only with `sync --bodies` or `sync --watch`, which the script does not use.
- One mailbox of generated messages; real mailboxes have many mailboxes and other message shapes.

## Local store and message list

Run on 2026-12-07 on an Apple M4 Pro (14 cores, 48 GB, macOS 27.2), release build, while other builds ran on the same machine (load average 6 to 8): the numbers are noisy and should be taken again on a quiet machine before budgets are set from them.

```sh
MAIL_STORE_MEASURE=1 MAIL_MEASURE_OUTPUT=store.jsonl \
  swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement
```

The test builds a store of 100,000 generated messages through the write sync uses (batches of 500 headers): two accounts, 60,000 messages in the first account's inbox, the rest in ten mailboxes of 400 to 12,000 messages across both accounts (the unified inbox holds 68,000). Headers are shaped like real mail: 400 senders, subjects of varying length (replies, forwards, some not in English, a few very long), one to three recipients and some copies, thread references, dates over six years, old mail almost all read and recent mail 40% unread, a few flagged and answered, a body structure of 150 to 450 bytes. Then it times each step below, in the app's own code: the open the app uses, the store's reads, and, for the writes, the app's message list (`MessageList`) of the large inbox with 1, 10 or 50 pages of 200 loaded by scrolling, and both accounts' sidebar observations. "Commit" is until the write returns; "settled" until the list and the sidebar show its result. The batch of 1,000 is two writes of 500, as sync stores them, with a list opened afresh each time. Times are median and 95th percentile; 50 repetitions of each read, 30 of each single write, 10 of each batch.

| Step | Median | p95 |
|---|---|---|
| Building the store (sync's write path only) | 63,000 messages/s | |
| Database size | 72 MB | |
| Opening the store (schema check included) | 1.1 ms | 1.5 ms |
| First page of the large inbox (200 messages) | 2.3 ms | 2.4 ms |
| A page 50,000 messages deep | 2.3 ms | 2.4 ms |
| Sidebar of the large account (6 mailboxes, 85,600 messages) | 2.3 ms | 2.4 ms |
| First page of the unified inbox | 2.5 ms | 2.6 ms |

Sync-like writes to the large inbox, settled (the commit alone is within 0.5 ms of it, except for the batch, which waits for the list to grow its first page):

| Open while writing | One new header | One flag change | Batch of 1,000 new headers | Batch rate |
|---|---|---|---|---|
| Nothing | 3.1 ms | 3.1 ms | 16 ms | 62,000 /s |
| Both sidebars | 6.0 ms | 5.9 ms | 26 ms | 38,000 /s |
| Sidebars and 1 page | 11.5 ms | 10.9 ms | 60 ms (commit 32 ms) | 16,800 /s |
| Sidebars and 10 pages | 31 ms | 31 ms | 122 ms (commit 104 ms) | 8,200 /s |
| Sidebars and 50 pages | 124 ms | 126 ms | 409 ms (commit 390 ms) | 2,400 /s |

Peak memory of the process: 58 MB after building and reading the store, 128 MB at the end (the lists of 10,000 loaded messages and their first pages grown by the batches).

## What these show and what they do not

- Reads are fast and do not depend on how deep the page is: a page costs about 2.3 ms, of which SQLite's query is about 0.2 ms (its plan follows the inbox's date index, also for a cursor deep in the mailbox) and the rest is turning 200 rows into messages, about 10 µs each.
- Every observation of the store runs again inside every write: the store's observations are GRDB value observations whose tracked region may change, and GRDB fetches those again on the writing connection before the write returns. A write therefore costs about 2.3 ms more for each loaded page of the list and for the large account's sidebar, whether or not the write touched what they show (the observations track whole tables, so writes to another mailbox or account run them too; that case was not timed separately). With 50 pages loaded, every write of sync and every action of the user waits about 120 ms, and sync stores headers 25 times slower than with nothing open.
- Even with nothing open, a write to the 60,000-message inbox costs about 3 ms, against 0.3 ms in a 3,000-message inbox: after each write the store applies the pending flag operations again, and its query reads the mailbox's whole date index, even when no operation is pending.
- The sidebar's counts read the account's indexes in full (about 2.3 ms for 85,600 messages) and run again at every write.
- New mail above an open list grows its first page (and restarts that page's query each time its limit doubles): most of the extra time of the batch between the commit and the settled list.
- Not measured: drawing the list and the sidebar in the app's views, the reading view, bodies, search, a mailbox shown while its first sync runs, a debug build, a slower Mac or disk, more than 100,000 messages, and stores grown over time (deleted rows, fragmentation).
- The generated mail has no pending user actions; with many pending, the writes cost more.
