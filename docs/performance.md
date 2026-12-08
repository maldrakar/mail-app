# Performance

Measurements of the sync core, kept so later changes can be compared with them. No target number is set yet.

## First sync of 50,000 messages

Run on 2026-12-02 on an Apple M4 Pro (macOS), with a local Dovecot 2.4 reached over plaintext on localhost and a release build of the command-line client. One INBOX of 50,000 generated messages (205 MB of Maildir: one to three recipients, every 50th message with 150-300 recipients, every 5th subject non-ASCII, some threads and multipart messages). Headers only: the background download of message bodies did not exist yet when this was measured.

| | Wall time | Rate | Peak memory |
|---|---|---|---|
| First sync | 5.9 s | 8,500 messages/s | 41 MB |
| Second sync, no changes | 0.05 s | | 18 MB |

Database after the first sync: 49 MB. `verify --deep` matched every mailbox.

### Several mailboxes, with bodies

Run on 2026-12-07 on the same Apple M4 Pro (macOS 27.2.1, 48 GB), Dovecot 2.4.3 over plaintext on localhost, release build: `scripts/measure-first-sync.sh 50000 --mailboxes 5 --bodies`. The same 50,000 message shapes (205 MB of Maildir) in five mailboxes: INBOX 25,000, Sent 10,000, Archive 7,500, Lists 5,000, Receipts 2,500. Not over TLS: the client cannot be told to trust the test server's certificate (see below). Other builds and tests ran on the machine at the same time, so the times are noisy and are to be measured again on a quiet machine.

| | Wall time | Rate | Peak memory |
|---|---|---|---|
| First sync, before | 6.9 s | 7,300 messages/s | 54 MB |
| First sync, after | 7.38 s | 6,775 messages/s | 55 MB |
| Second sync, no changes | 0.16 s | | 31 MB |
| `sync --bodies`, retention `all`, before (2026-12-07) | 2,423 s | 21 bodies/s, 0.02 MB/s | 40 MB |
| `sync --bodies`, retention `all`, after (2026-12-07) | 152 s | 329 bodies/s, 0.34 MB/s | 41 MB |
| `sync --bodies`, retention `all`, one mailbox at a time (2026-12-07) | 35.6 s | 1,405 bodies/s, 1.46 MB/s | 41 MB |

"Before" is the run before the change to the body download described below, "after" the same run with it, and "one mailbox at a time" a later run after the download's order changed too (each mailbox finished before the next, see the last paragraphs; that run: first sync 5.69 s, 8,787 messages/s, 53 MB; second sync 0.14 s, 31 MB; database 52.4 MB); the second sync's row is from the run before (after: 0.14 s, 31 MB). Database after the first sync: 51 MB before, 52.4 MB after. The change adds an index of the queued bodies, which gains an entry for every synced header: about 4.6 µs per message in a synthetic measurement, about 3% of a first sync, less than single runs of the first sync vary. `verify --deep` matched every mailbox. All 50,000 bodies stored: 52 MB of raw messages, 205 MB of disk in the bodies directory (one small file per body).

The same profile with fewer messages, `sync --bodies` only (all on 2026-12-07, every run verified):

| Messages | Before | After | One mailbox at a time |
|---|---|---|---|
| 5,000 | 24 s, 209 bodies/s | 5.6 s, 898 bodies/s | 3.53 s, 1,416 bodies/s |
| 10,000 | 94 s, 107 bodies/s | | |
| 20,000 | 378 s, 53 bodies/s | 46 s, 436 bodies/s (a second run: 39 s, 515 bodies/s) | 14.0 s, 1,428 bodies/s |

Before, the time grew with about the square of the number of bodies. A profile of a real run (20,000 messages) confirmed three causes, each paid once per body and growing with the mailbox or the queue:

- Choosing the next body sorted every body still queued, as the query's order could not use an index. It now reads the newest few queued bodies of each mailbox through an index of the queued bodies, and sorts only those.
- Recording a stored body read every message of its mailbox to release refused bodies. It now reads only that mailbox's refused bodies, through an index of its own.
- The unexplained part was the server: the client opened the mailbox again (EXAMINE) before every body, and Dovecot answers that by scanning the whole Maildir directory, a cost that grows with the mailbox. In an isolated test EXAMINE and the fetch took 12 to 14 ms per body in a mailbox of 12,000 messages appended over IMAP, and about 300 ms with 12,000 messages written straight into the Maildir; a second test measured EXAMINE at 171 ms on a freshly written Maildir of 10,000 messages. A body fetch in the mailbox already open now refreshes it with NOOP, which costs Dovecot nothing measurable (0.1 ms per fetch after NOOP in the first test, 0.09 ms for NOOP in the second).

After the change the client's own cost per body stays the same through a run (its query, its record and its file). What still grew in the "after" runs was the server's cost of switching mailboxes: the order then took the inbox first and then the newest body of all the other mailboxes, so outside the inbox about 70% of the bodies (with the generated data) were in another mailbox than the one before, and each switch cost Dovecot a scan of that mailbox (about 2 ms per body at 20,000 messages). In the 20,000-message run the inbox's 10,000 bodies came at about 1,400 per second and the other 10,000 at about 350.

The download now finishes each mailbox before it takes the next (the inbox first, then the other mailboxes in the order a pass syncs them, junk, trash and all mail last; newest first within each mailbox). A run switches mailboxes about once per mailbox, plus when a pass or a body opened on demand comes in between, so the switches no longer grow with the number of bodies: the rate stays at about 1,400 bodies/s from 5,000 to 50,000 messages (20,000 at 101% of the rate at 5,000), and on a real provider the round trip of a selection is paid about once per mailbox rather than for most bodies. Dates are compared only within a mailbox: every queued body of a mailbox comes before any body of the next mailbox of its group, however much older it is, so all the queued bodies of the sent, drafts, archive and flagged mailboxes come before any of the user's own folders, even those months or years older (as far back as the retention period reaches).

Bodies over the size limit and bodies set aside for a retry stay in the index of the queued bodies, so each read of the queue passes over them (23 ms per read with 20,000 such rows among 200,000 messages); with the default limit of 25 MB they are few.

## How to repeat it

```sh
scripts/measure-first-sync.sh [count] [--mailboxes N] [--bodies] [--tls] [--json PATH]   # default count: 50,000
```

The script needs Homebrew Dovecot (`brew install dovecot`). It starts a throwaway Dovecot on localhost, writes `count` generated messages into one INBOX, builds the command-line client in release mode, adds the account, times a first and a second (no-change) one-pass `sync`, runs `verify --deep`, prints wall time, rate, peak memory and database size, and removes everything it created, also when it fails or is interrupted. It is heavy: run it on request only, never from `scripts/check.sh` or `scripts/integration.sh` (see [CLAUDE.md](../CLAUDE.md)). Without options it does exactly what it did for the 2026-12-02 baseline.

- `--mailboxes N` spreads the messages over N mailboxes of uneven size: INBOX gets half, the other N-1 (Sent, then Archive, Lists, Receipts, ...) share the rest in the ratio N-1 : N-2 : ... : 1, each with dates over the same three years.
- `--bodies` then sets the account's body retention to `all` (the generated dates span three years, the default keeps 90 days; no generated message comes near the 25 MB that leaves a body for on demand), times a one-pass `sync --bodies`, and prints bodies per second, MB per second, peak memory, the bodies' raw size and the disk use of the bodies directory. The run fails unless that sync exits 0 and `status` and `mailboxes` show a stored body for every message of every mailbox, with none queued, left for on demand or failed.
- `--json PATH` (default: the environment variable `MAIL_MEASURE_OUTPUT`) appends one JSON object per line for each number, only when the whole run succeeded: `{"name":"sync.c50000.m1.first.wall","value":5.9,"unit":"s"}`, units `s`, `MB`, `MB_per_s`, `per_s` and `count`. The names are `sync.c<count>.m<N>.` followed by one of `server.messages`, `server.mailboxes`, `server.maildir`, `first.wall`, `first.rate`, `first.peak_memory`, `second.wall`, `second.peak_memory`, `database.size`, `stored.messages`, and with `--bodies` `bodies.wall`, `bodies.rate` (bodies per second), `bodies.mb_rate` (`MB_per_s`), `bodies.peak_memory`, `bodies.downloaded`, `bodies.downloaded_size` (raw, as `status` reports it) and `bodies.directory` (disk use): runs with another message count or number of mailboxes are not comparable, so they never share a name (the run in the table above writes `sync.c50000.m5.first.wall`, `sync.c50000.m5.bodies.rate` and so on). `--bodies` changes none of the header numbers, so it adds no part to their names. The numbers are written with a decimal point whatever the locale.

## What it shows and what it does not

- It shows how fast the core fetches and stores headers, and how cheap a repeated sync of an unchanged mailbox is, when the server costs almost nothing; with `--mailboxes`, the same spread over several mailboxes; with `--bodies`, how fast the background download stores bodies, with how much memory and disk.
- The server is local and the connection is plaintext: there is no network latency and no provider limits. A real provider over the internet will be slower; no such measurement is recorded here yet.
- No TLS, even though the test server serves it: the command-line client trusts only the system's certificate authorities and cannot be told to trust the test server's per-run certificate (the integration tests pass it to the library directly), and trusting it in the Keychain would change the machine's settings. A trust setting for the test build of the client would close this gap.
- The first sync includes Dovecot building its own index of the mailboxes.
- The client is a release build; a debug build was not measured.
- Without `--bodies`, headers only: a one-pass `sync` ends when the headers are stored.
- The generated bodies are small (about 1 KB of raw message each on average, no attachments), so the body numbers show the cost of each body (its fetch, its file and its record), not the throughput for large messages; large and on-demand bodies are not measured.
- Generated messages in at most 50 mailboxes; real mailboxes have other message shapes and mailbox counts.
- The repeated sync finds no change; syncing new messages, flag changes and expunges is not measured.

## Local store and message list

Run on 2026-12-07 on an Apple M4 Pro (14 cores, 48 GB, macOS 27.2), release build, while other builds ran on the same machine (load average 6 to 8): the numbers are noisy and should be taken again on a quiet machine before budgets are set from them.

```sh
MAIL_STORE_MEASURE=1 MAIL_MEASURE_OUTPUT=store.jsonl \
  swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement
```

The test builds a store of 100,000 generated messages through the write sync uses (batches of 500 headers): two accounts, 60,000 messages in the first account's inbox, the rest in ten mailboxes of 400 to 12,000 messages across both accounts (the unified inbox holds 68,000). Headers are shaped like real mail: 400 senders, subjects of varying length (replies, forwards, some not in English, a few very long), one to three recipients and some copies, thread references, dates over six years, old mail almost all read and recent mail 40% unread, a few flagged and answered, a body structure of 150 to 450 bytes. Then it times each step below with the app's own code: the open the app uses, the store's reads, and, for the writes, the app's message list (`MessageList`) of the large inbox, built as the app builds it on macOS (with the system's charset decoder), with 1, 10 or 50 pages of 200 loaded by scrolling, and both accounts' sidebar observations. "Commit" is until the write returns; "settled" until the list and the sidebar show its result. The new headers are written with one list kept open, as the app keeps it; the flag changes with a list opened afresh; the batch of 1,000 is two writes of 500, as sync stores them, each batch with a list opened afresh. Each number is the median and the 95th percentile of 50 repetitions of each read (20 of opening the store), 30 of each single write and 10 of each batch: the median is the lower median (the ⌈n/2⌉th smallest of n samples) and the 95th percentile the nearest rank (the ⌈0.95 n⌉th smallest, so with 10 samples the largest).

| Step | Median | p95 |
|---|---|---|
| Building the store (sync's write path only) | 68,000 messages/s | |
| Database size | 72 MB | |
| Opening the store (schema check included) | 1.3 ms | 1.6 ms |
| First page of the large inbox (200 messages) | 2.3 ms | 2.5 ms |
| A page 50,000 messages deep | 2.4 ms | 2.5 ms |
| Sidebar of the large account (6 mailboxes, 85,600 messages) | 2.4 ms | 2.5 ms |
| First page of the unified inbox | 2.5 ms | 2.7 ms |

Sync-like writes to the large inbox, median, commit / settled, before the store's observations stopped running inside writes (the run above):

| Open while writing | One new header | One flag change | Batch of 1,000 new headers | Batch rate (settled) |
|---|---|---|---|---|
| Nothing | 3.2 / 3.2 ms | 3.1 / 3.1 ms | 16 / 16 ms | 61,000 /s |
| Both sidebars | 6.1 / 6.2 ms | 6.0 / 6.1 ms | 27 / 27 ms | 37,000 /s |
| Sidebars and 1 page | 10.8 / 11.1 ms | 8.4 / 8.8 ms | 33 / 62 ms | 16,000 /s |
| Sidebars and 10 pages | 32 / 32 ms | 30 / 31 ms | 108 / 128 ms | 7,800 /s |
| Sidebars and 50 pages | 133 / 137 ms | 128 / 139 ms | 403 / 425 ms | 2,400 /s |

Peak memory of the process: 58 MB after building and reading the store, 160 MB at the end (the lists of 10,000 loaded messages and their first pages grown by the batches).

After the store's observations stopped running inside writes, run on 2026-12-07 on the same Mac (load average about 4 to 6), after a run of the code before the change, the same evening, that gave numbers 3 to 12% below the table above. Reads did not change (2.2 to 2.4 ms each). Median, commit / settled:

| Open while writing | One new header | One flag change | Batch of 1,000 new headers | Batch rate (settled) |
|---|---|---|---|---|
| Nothing | 0.09 / 0.10 ms | 0.07 / 0.07 ms | 9.7 / 9.7 ms | 103,000 /s |
| Both sidebars | 0.12 / 2.8 ms | 0.09 / 2.7 ms | 10.2 / 13.0 ms | 77,000 /s |
| Sidebars and 1 page | 0.16 / 5.1 ms | 0.10 / 2.9 ms | 10.6 / 40 ms | 25,000 /s |
| Sidebars and 10 pages | 0.22 / 12.9 ms | 0.20 / 9.2 ms | 11.3 / 56 ms | 17,700 /s |
| Sidebars and 50 pages | 0.27 / 46 ms | 0.19 / 49 ms | 10.8 / 132 ms | 7,600 /s |

Three earlier runs of the same change, before a fix to the order in which observations hand over their values, gave 0.21 to 0.24 ms for a new header's commit with 50 pages (0.085 to 0.09 ms with nothing open), 42 ms settled, and 7,400 to 8,300 /s for the batch rate with 50 pages. Peak memory at the end: 174 MB.

The processor time of the whole process per new header, averaged over the 30 writes and measured apart with the process's resource usage (with half a second's pause before and after them): 0.6 ms with nothing open, 5.3 ms with the sidebars, 11 ms with 1 page, 55 ms with 10 pages and 258 ms with 50 pages, nearly all of it outside the write. The same run with the pool limited to one reader connection (instead of five) gave 131 ms with 50 pages and 33 ms with 10 pages, about what the same fetches cost on the writing connection before, but the list then settled after 127 ms with 50 pages instead of 51 ms.

After a page of the list stopped fetching at writes that cannot change what it shows, and the first page stopped doubling its limit, run on 2026-12-08 on the same Mac under heavy load from other builds (load average 20 to 34), right after a run of the code before the change (same measurement, which now also prints the processor time per write). Reads did not change (2.0 to 2.8 ms each; reading 1,200 rows of the inbox at once, as the first page does after a batch of 1,000 above it, 13.2 ms). Median, commit / settled, then the processor time of the whole process per write (header / flag change), before → after:

| Open while writing | One new header | One flag change | Batch of 1,000 new headers | Batch rate (settled) | Processor time per write |
|---|---|---|---|---|---|
| Nothing | 0.40 / 0.41 → 0.37 / 0.38 ms | 0.36 / 0.38 → 0.20 / 0.27 ms | 9.0 / 9.0 → 11.5 / 11.5 ms | 111,000 → 87,000 /s | 0.6 / 0.5 → 0.4 / 0.3 ms |
| Both sidebars | 0.14 / 3.2 → 0.30 / 3.6 ms | 0.10 / 2.9 → 0.41 / 3.9 ms | 9.5 / 12.1 → 12.1 / 20 ms | 83,000 → 49,000 /s | 5.2 / 5.0 → 4.6 / 5.2 ms |
| Sidebars and 1 page | 0.13 / 4.5 → 0.22 / 3.3 ms | 0.11 / 3.1 → 0.11 / 3.0 ms | 9.9 / 38 → 11.8 / 32 ms | 26,600 → 30,800 /s | 10.4 / 9.1 → 7.0 / 6.2 ms |
| Sidebars and 10 pages | 0.14 / 10.6 → 0.16 / 3.1 ms | 0.12 / 9.1 → 0.12 / 3.3 ms | 11.7 / 53 → 12.3 / 32 ms | 19,000 → 31,500 /s | 45 / 49 → 6.6 / 6.8 ms |
| Sidebars and 50 pages | 0.18 / 44 → 0.19 / 4.0 ms | 0.19 / 45 → 0.12 / 5.4 ms | 13.7 / 146 → 11.1 / 32 ms | 6,800 → 31,400 /s | 225 / 231 → 7.9 / 9.0 ms |

The rows with nothing or only the sidebars open run the same code before and after; their differences (up to 1.7 times for the batch with the sidebars) are the noise of the loaded machine. A second run of the change gave the same picture: with 50 pages, 3.9 ms settled and 9.6 ms of processor time per new header (1 page: 3.5 ms and 8.5 ms), 5.3 ms settled per flag change (1 page: 3.2 ms), and the batch settled after 29 ms with 1 page (commit 10.4 ms) and 33 ms with 50 pages. Each batch made the first page's query start again once. Peak memory at the end: 149 to 157 MB, against 180 MB before.

## What these show and what they do not

- Reads are fast and do not depend on how deep the page is: a page costs about 2.3 ms, of which SQLite's query is about 0.2 ms (its plan follows the inbox's date index, also for a cursor deep in the mailbox) and the rest is turning 200 rows into messages, about 10 µs each.
- Writes no longer wait for the store's observations, and their cost no longer depends on what is open. Before, GRDB fetched every observation again on the writing connection before the write returned (about 2.4 ms per loaded page and as much for the sidebar), and asked each observation about each statement of the write, so that with 50 pages every write waited about 130 ms and sync stored headers 25 times slower than with nothing open. Now one transaction observer notes what each write changed, and each observation whose tables it touched fetches again on a reader connection once the write committed. A write's commit is the same however many pages are open when the machine is otherwise quiet (a new header committed in 0.29 to 0.31 ms with nothing, the sidebars, or 1, 10 or 50 pages open, with 150 ms between writes); back to back, as measured above, the commit with 50 pages costs two to three times as much as with nothing open, because the previous write's 52 fetches still run beside it.
- A page of the message list fetches again only after a write that can have changed what it shows. The store notes which message rows each write inserted, updated or deleted (up to 1,000 rows), reads where those rows now are (their mailbox and place in the order) once per write, and each page compares them with what its last fetch read: its mailbox, the part of the order it covers and the rows it read. A new header or a flag change now runs one page's query, not one per page, so with 50 pages loaded it costs about 8 to 11 ms of processor time and settles after 4 to 5.4 ms, against 225 ms and 45 ms before, and within 1.1 to 1.8 times what it costs with one page. Every page still fetches again after a write of more than 1,000 message rows, a write to another table its query reads (adding or removing a mailbox), and a write that lands while its fetch runs and changes something that fetch read. Other observations (the sidebar's, the unified inbox's) still fetch again at every write that touches their tables. With 50 pages a flag change still settles 1.7 to 1.8 times later than with one; the likely cause, not measured in this run, is that the list rebuilds its 10,000 messages on the main actor when one page changes.
- New mail above an open list makes the first page hold more than a page; the first page then asks for its whole range at once (restarting its query once) and from then on reads all of it, a page and the new mail above it, at each write that changes it.
- Between the fetch and the settled list, the list decodes the stored headers' charsets in the new rows away from the main actor, then the main actor takes the rows and rebuilds the list's messages: about 0.3 ms with one page, and with 50 pages (10,000 messages) loaded a few milliseconds (in the run before the change, 1.6 to 4 ms for a new header and 6 to 11 ms for a flag change).
- Before, even with nothing open, a write to the 60,000-message inbox cost about 3 ms, against 0.3 ms in a 3,000-message inbox: after each write the store applies the pending flag operations again, and its query read the mailbox's whole date index even when no operation was pending. It now reads the pending operations and looks up each one's message, which costs nothing without pending operations.
- The sidebar's counts read the account's indexes in full (about 2.4 ms for 85,600 messages) at every write to the account's messages; they no longer hold up the write, but they are most of the settled time with nothing else open.
- A batch of 1,000 new messages above an open list grows its first page to 1,200 rows in one step (its query restarts once; before, its limit doubled three times). The list still settles 2.8 times later than the batch commits (29 to 32 ms against 10 to 12 ms): after the batch the first page reads its 1,200 rows again, which takes 13 ms on its own, besides the sidebars' fetches. Reading only the rows above the page's first message would remove most of it. With a list open the batch rate (about 31,000 /s) is now the same however many pages are loaded, but stays below the rate with nothing open.
- Not measured: drawing the list and the sidebar in the app's views, the reading view, bodies, search, a mailbox shown while its first sync runs, a debug build, a slower Mac or disk, more than 100,000 messages, and stores grown over time (deleted rows, fragmentation).
- The generated mail has no pending user actions; with many pending, the writes cost more.
