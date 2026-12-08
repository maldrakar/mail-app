# Performance

Measurements of the sync core, kept so later changes can be compared with them. The budgets of [0028](decisions/0028-performance-budgets.md) are based on these numbers.

The current numbers below were taken on 2026-12-08 between 04:33 and 05:16, on the code of #98, one measurement at a time. Machine: Apple M4 Pro (14 cores, 48 GB), macOS 27.2.1, Swift 6.4.2, release builds, Homebrew Dovecot 2.4.3 on localhost. Each run started once the 1-minute load average was below 3 and no build or test of another project was running, or after waiting 20 minutes for that. Two runs started after those 20 minutes, with an `xcodebuild test-without-building` run of another project still active (seen with `ps` during the runs, not kept in the raw files); they are marked below. The load average is given before → after each run.

## First sync

### Current numbers

One INBOX of 50,000 generated messages (205.1 MB of Maildir: one to three recipients, every 50th message with 150-300 recipients, every 5th subject non-ASCII, some threads with References, some multipart messages, dates over three years; see the comment at the top of `scripts/measure-first-sync.sh`), headers only: `scripts/measure-first-sync.sh` (load 1.23 → 3.68; an `xcodebuild test-without-building` run of another project was active when the run started).

| | Wall time | Rate | Peak memory |
|---|---|---|---|
| First sync | 5.38 s | 9,293 messages/s | 51.3 MB |
| Second sync, no changes | 0.12 s | | 30.9 MB |

Database after the first sync: 52.6 MB. `verify --deep` matched every mailbox. Against the 2026-12-02 baseline below (second sync 0.05 s and 18 MB, first sync peak 41 MB), the second sync now takes 0.12 s and 30.9 MB and the first sync's peak memory is 51.3 MB; the five-mailbox runs of 2026-12-07 already took 0.14 to 0.16 s and 31 MB for the second sync. The cause was not investigated.

The same message shapes in five mailboxes, with bodies: `scripts/measure-first-sync.sh COUNT --mailboxes 5 --bodies`. INBOX holds half of the messages, Sent, Archive, Lists and Receipts the rest in the ratio 4 : 3 : 2 : 1 (at 50,000: 25,000, 10,000, 7,500, 5,000 and 2,500). The 50,000-message profile ran twice; both values are given. The 5,000 and 20,000 figures here, and the one-INBOX figures above, are single runs.

| Messages | First sync | Second sync | Database | `sync --bodies`, retention `all` | Bodies' peak memory | Load |
|---|---|---|---|---|---|---|
| 5,000 | 0.54 s, 9,259 messages/s, 38.7 MB | 0.04 s, 24.5 MB | 5.35 MB | 3.22 s, 1,552 bodies/s, 1.60 MB/s | 31.6 MB | 1.74 → 2.07 |
| 20,000 | 2.03 s, 9,852 messages/s, 46.8 MB | 0.07 s, 28.7 MB | 20.9 MB | 13.53 s, 1,478 bodies/s, 1.53 MB/s | 38.9 MB | 2.07 → 2.25 |
| 50,000 | 5.06 s and 5.05 s, 9,881 and 9,901 messages/s, 52.6 and 52.7 MB | 0.12 s, 30.9 and 31.0 MB | 52.3 and 52.4 MB | 33.69 s and 33.53 s, 1,484 and 1,491 bodies/s, 1.54 and 1.55 MB/s | 41.1 MB | 2.25 → 2.32, 1.47 → 1.97 |

Every run verified: `verify --deep` matched every mailbox, and every message's body was stored (at 50,000: 51.9 and 52.0 MB of raw messages, 205.1 MB of disk in the bodies directory, one small file per body). The body rate at 20,000 messages is 95.2% of the rate at 5,000, at 50,000 95.5 to 96.0%.

### How the body download got here

Each of these was measured on 2026-12-07 while other builds ran on the machine, with the five-mailbox profile:

- Before #95 the time of `sync --bodies` grew with about the square of the number of bodies: 24 s at 5,000 messages, 378 s at 20,000 and 2,423 s (21 bodies/s) at 50,000. A profile showed three costs paid per body that grew with the mailbox or the queue: choosing the next body sorted every queued body (now an index of the queued bodies, read a few per mailbox), recording a body read every message of its mailbox (now an index of the refused bodies), and the client opening the mailbox again (EXAMINE) before every body, which Dovecot answers by scanning the whole Maildir (171 ms on a fresh Maildir of 10,000 messages in an isolated test). A fetch in the mailbox already open now refreshes it with NOOP (about 0.1 ms). After the change: 5.6 s at 5,000, 46 s and 39 s at 20,000, 152 s (329 bodies/s) at 50,000. The index of the queued bodies costs about 4.6 µs per synced header, about 3% of a first sync.
- Still, the order took the inbox first and then the newest body of all other mailboxes, so outside the inbox about 70% of the bodies (with the generated data) came from another mailbox than the one before, and each switch cost Dovecot a scan of that mailbox. Since #97 the download finishes each mailbox before it takes the next: 3.53 s at 5,000, 14.0 s at 20,000 and 35.6 s (1,405 bodies/s) at 50,000.

The order since #97: the inbox first, then the other mailboxes in the order a pass syncs them, junk, trash and all mail last; newest first within each mailbox. A run switches mailboxes about once per mailbox, plus when a pass or a body opened on demand comes in between, so on a real provider the round trip of a selection is paid about once per mailbox rather than for most bodies. Dates are compared only within a mailbox: every queued body of a mailbox comes before any body of the next, however much older it is, so all the queued bodies of the sent, drafts, archive and flagged mailboxes come before any of the user's own folders, even those months or years older (as far back as the retention period reaches).

Bodies over the size limit and bodies set aside for a retry stay in the index of the queued bodies, so each read of the queue passes over them (23 ms per read with 20,000 such rows among 200,000 messages, measured on 2026-12-07); with the default limit of 25 MB they are few.

The first baseline, on 2026-12-02 before bodies were downloaded at all (load not recorded): first sync of the one-INBOX profile 5.9 s, 8,500 messages/s, 41 MB; second sync 0.05 s, 18 MB; database 49 MB.

## How to repeat it

```sh
scripts/measure-first-sync.sh [count] [--mailboxes N] [--bodies] [--tls] [--json PATH]   # default count: 50,000
```

The script needs Homebrew Dovecot (`brew install dovecot`). It starts a throwaway Dovecot on localhost, writes `count` generated messages into one INBOX, builds the command-line client in release mode, adds the account, times a first and a second (no-change) one-pass `sync`, runs `verify --deep`, prints wall time, rate, peak memory and database size, and removes everything it created, also when it fails or is interrupted. It is heavy: run it on request only, never from `scripts/check.sh` or `scripts/integration.sh` (see [CLAUDE.md](../CLAUDE.md)). Without options it does exactly what it did for the 2026-12-02 baseline.

- `--mailboxes N` spreads the messages over N mailboxes of uneven size: INBOX gets half, the other N-1 (Sent, then Archive, Lists, Receipts, ...) share the rest in the ratio N-1 : N-2 : ... : 1, each with dates over the same three years.
- `--bodies` then sets the account's body retention to `all` (the generated dates span three years, the default keeps 90 days; no generated message comes near the 25 MB that leaves a body for on demand), times a one-pass `sync --bodies`, and prints bodies per second, MB per second, peak memory, the bodies' raw size and the disk use of the bodies directory. The run fails unless that sync exits 0 and `status` and `mailboxes` show a stored body for every message of every mailbox, with none queued, left for on demand or failed.
- `--tls` connects over implicit TLS (the test server's IMAPS port) instead of plaintext and adds the connection to the printed result. The client verifies the server's per-run certificate as its only trust root, through a setting that only the test build of the client has; verification is never turned off.
- `--json PATH` (default: the environment variable `MAIL_MEASURE_OUTPUT`) appends one JSON object per line for each number, only when the whole run succeeded: `{"name":"sync.c50000.m1.first.wall","value":5.9,"unit":"s"}`, units `s`, `MB`, `MB_per_s`, `per_s` and `count`. The names are `sync.c<count>.m<N>.`, with `--tls` `sync.c<count>.m<N>.tls.`, followed by one of `server.messages`, `server.mailboxes`, `server.maildir`, `first.wall`, `first.rate`, `first.peak_memory`, `second.wall`, `second.peak_memory`, `database.size`, `stored.messages`, and with `--bodies` `bodies.wall`, `bodies.rate` (bodies per second), `bodies.mb_rate` (`MB_per_s`), `bodies.peak_memory`, `bodies.downloaded`, `bodies.downloaded_size` (raw, as `status` reports it) and `bodies.directory` (disk use): runs with another message count or number of mailboxes are not comparable, so they never share a name (the 50,000-message run with five mailboxes writes `sync.c50000.m5.first.wall`, `sync.c50000.m5.bodies.rate` and so on). `--bodies` changes none of the header numbers, so it adds no part to their names; `--tls` changes all of them, so its runs never share a name with plaintext runs (`sync.c50000.m1.tls.first.wall`). The numbers are written with a decimal point whatever the locale.

## What it shows and what it does not

- It shows how fast the core fetches and stores headers, and how cheap a repeated sync of an unchanged mailbox is, when the server costs almost nothing; with `--mailboxes`, the same spread over several mailboxes; with `--bodies`, how fast the background download stores bodies, with how much memory and disk.
- The body rate no longer depends on the number of bodies: 1,478 to 1,552 bodies/s from 5,000 to 50,000 messages.
- The server is local and the connection is plaintext: there is no network latency and no provider limits. A real provider over the internet will be slower; no such measurement is recorded here yet.
- No TLS: every number recorded here was taken over plaintext, and no TLS number is recorded yet. `--tls` measures the same over implicit TLS. The test server terminates TLS in a proxy in front of Dovecot (Python's ssl module, see `scripts/mail-test-server.sh`), so its numbers include that proxy's cost, which a real server's TLS does not have.
- The first sync includes Dovecot building its own index of the mailboxes.
- The client is a release build; a debug build was not measured.
- Without `--bodies`, headers only: a one-pass `sync` ends when the headers are stored.
- The generated bodies are small (about 1 KB of raw message each on average, no attachments), so the body numbers show the cost of each body (its fetch, its file and its record), not the throughput for large messages; large and on-demand bodies are not measured.
- Generated messages in at most 50 mailboxes; real mailboxes have other message shapes and mailbox counts.
- The repeated sync finds no change; syncing new messages, flag changes and expunges is not measured.

## Local store and message list

```sh
MAIL_STORE_MEASURE=1 MAIL_MEASURE_OUTPUT=store.jsonl \
  swift test -c release -Xswiftc -enable-testing --filter StoreMeasurement
```

The test builds a store of 100,000 generated messages through the write sync uses (batches of 500 headers): two accounts, 60,000 messages in the first account's inbox, the rest in ten mailboxes of 400 to 12,000 messages across both accounts (the unified inbox holds 68,000). Headers are shaped like real mail: 400 senders, subjects of varying length (replies, forwards, some not in English, a few very long), one to three recipients and some copies, thread references, dates over six years, old mail almost all read and recent mail 40% unread, a few flagged and answered, a body structure of 150 to 450 bytes. Then it times each step below with the app's own code: the open the app uses, the store's reads, and, for the writes, the app's message list (`MessageList`) of the large inbox, built as the app builds it on macOS (with the system's charset decoder), with 1, 10 or 50 pages of 200 loaded by scrolling, and both accounts' sidebar observations. "Commit" is until the write returns; "settled" until the list and the sidebar show its result. The new headers are written with one list kept open, as the app keeps it; the flag changes with a list opened afresh; the batch of 1,000 is two writes of 500, as sync stores them, each batch with a list opened afresh. Each number is the median and the 95th percentile of 50 repetitions of each read (20 of opening the store), 30 of each single write and 10 of each batch: the median is the lower median (the ⌈n/2⌉th smallest of n samples) and the 95th percentile the nearest rank (the ⌈0.95 n⌉th smallest, so with 10 samples the largest). The processor time is that of the whole process per write, averaged over the 30 writes.

With `MAIL_MEASURE_OUTPUT` every number is appended to that file as one JSON object per line, `{"name":"store.c100000.first_page.median","value":2.06,"unit":"ms"}`. Every name starts with `store.c<count>.` (`count` is `MAIL_STORE_MEASURE_COUNT`, default 100,000: runs with another number of messages are not comparable, so they never share a name). A timing gives two lines, its name followed by `.median` and `.p95`; the other numbers one line, their name as is. Units are `ms`, `MB`, `per_s` and `count`. After the prefix come:

- the store and its reads: `messages`, `generate.rate`, `generate.batch_500` (timing), `database.size`, `peak_memory.generated`, `open`, `first_page`, `first_page_1200`, `deep_page` (timings), `deep_page.position`, `sidebar`, `unified_first_page` (timings), `peak_memory.read` and, last, `peak_memory`;
- the header, flag and batch writes, for each `<open>` of `pages_0` (nothing open), `sidebar`, `pages_1`, `pages_10` and `pages_50`: `write.header.<open>.` and `write.flag.<open>.` followed by `processor`, `commit` and `settled` (timings); `write.batch_1000.<open>.` followed by `commit`, `settled` (timings) and `rate`, and, only for `pages_1`, `pages_10` and `pages_50`, `first_page_restarts`;
- the stored bodies, only for `<open>` of `pages_1`, `pages_10` and `pages_50`: `write.body.<open>.` followed by `processor`, `main_actor`, `rebuilds`, `page_updates` (per body), `commit` and `settled` (timings); `write.bodies_1000.<open>.` followed by `commit` (each write), `writes` (the 1,000 writes together) and `settled` (timings), `rate`, `processor`, `main_actor` (per body), `rebuilds` and `page_updates` (per run of 1,000).

Before 2026-12-08 the names had no count (`store.first_page.median`) and there were no stored-body names.

The same generated store, without the measurement's writes, is built and kept by `MAIL_STORE_FIXTURE=<directory> swift test -c release -Xswiftc -enable-testing --filter StoreFixture` (`MAIL_STORE_MEASURE_COUNT` messages, default 100,000), for measurements that open a store as the app does. It writes no JSON lines.

### Current numbers

Two runs: the first with load 2.88 → 4.14, with an `xcodebuild test-without-building` run of another project active when it started (seen with `ps` during the run, not kept in the raw files: an iOS simulator test run whose `xcodebuild`, app under test and simulator log process each used 8.9 to 10.8% of one core), the second with load 2.04 → 1.47. Both loads include building the tests before the measurement: 105 s in the first run (whose measurement took 20 s), 1.8 s in the second, so the difference between them is not the other work's load alone. Where they differ, the table gives the range of the two, times rounded outwards (the lower bound down, the upper bound up) and rates rounded down. Another run, the second of three in time, started as the load jumped to 31 and is not used.

| Step | Median | p95 |
|---|---|---|
| Building the store (sync's write path only) | 77,100 to 86,400 messages/s | |
| One write of 500 headers while building | 4.89 to 5.43 ms | 12.0 to 12.8 ms |
| Database size | 74.2 MB | |
| Opening the store (schema check included) | 1.05 to 1.17 ms | 1.25 to 1.27 ms |
| First page of the large inbox (200 messages) | 2.06 to 2.73 ms | 2.16 to 2.84 ms |
| The first page's range after a batch of 1,000 above it (1,200 messages) | 12.2 to 13.9 ms | 12.7 to 16.3 ms |
| A page 50,000 messages deep | 2.03 to 2.90 ms | 2.12 to 5.75 ms |
| Sidebar of the large account (6 mailboxes, 85,600 messages) | 2.09 to 2.80 ms | 2.18 to 7.72 ms |
| First page of the unified inbox | 2.13 to 2.91 ms | 2.23 to 7.23 ms |

Except for opening the store, each read's lower median and p95 are from the quiet run; the first run's other reads were 14 to 42% slower, and its p95s of the deep page, the sidebar and the unified inbox 2.0 to 2.8 times its medians.

Sync-like writes to the large inbox, median, commit / settled, and the processor time per write (header / flag change). The two runs' medians differ by more than 30% in these cells: the commit of a new header with the sidebars or 10 pages, and of a flag change with nothing, the sidebars, 10 or 50 pages; with nothing open, the flag change's settled time, the batch's commit, settled time and rate, and both processor times; with the sidebars open, the batch's commit, settled time and rate; with 1 page, both processor times. The writes' p95s are not given because they varied up to 3.8 times between the runs.

| Open while writing | One new header | One flag change | Batch of 1,000 new headers | Batch rate (settled) | Processor time per write |
|---|---|---|---|---|---|
| Nothing | 0.32–0.39 / 0.41–0.45 ms | 0.11–0.29 / 0.12–0.30 ms | 8.97–12.1 / 8.98–12.3 ms | 81,500–111,300 /s | 0.40–0.60 / 0.17–0.48 ms |
| Both sidebars | 0.12–0.39 / 3.07–3.75 ms | 0.08–0.20 / 2.85–3.33 ms | 9.13–15.8 / 11.6–20.9 ms | 47,800–85,700 /s | 4.93–5.08 / 4.15–5.11 ms |
| Sidebars and 1 page | 0.12–0.15 / 2.88–3.01 ms | 0.09–0.10 / 2.89–3.08 ms | 9.64–11.8 / 27.3–30.7 ms | 32,600–36,600 /s | 6.45–8.74 / 6.14–8.54 ms |
| Sidebars and 10 pages | 0.13–0.18 / 3.00–3.23 ms | 0.09–0.20 / 3.09–3.68 ms | 10.5–11.4 / 27.9–31.0 ms | 32,200–35,700 /s | 6.88–8.85 / 7.60–9.32 ms |
| Sidebars and 50 pages | 0.116 / 3.60–3.76 ms | 0.09–0.15 / 4.83–5.25 ms | 10.0–10.6 / 28.7–30.3 ms | 33,000–34,700 /s | 9.48–9.63 / 10.7–11.1 ms |

In both runs each batch made the first page's query start again once. Peak memory of the process: 57.0 to 57.7 MB after building and reading the store, 139.1 to 149.5 MB at the end (the lists of 10,000 loaded messages and their first pages grown by the batches).

Bodies stored by the background download with the list open, measured on 2026-12-08 in two runs, one before and one after the list learned to update a page in place (see below): before at 07:35 (load 7.32 → 3.19, with Spotlight indexing the disk during it), after at 07:47 (load 1.16 → 1.93). These numbers are for comparing the setups and the two runs with each other, not with the table above. Each body is recorded as stored in its own write, as the download records it (only the record: no file is written), newest first, as the download takes the inbox: the bodies of the messages the list has loaded. "One body" is 30 bodies one at a time, each timed until the list shows it; the main actor's time is the processor time of the main thread per body (the list taking the page's rows, the sidebars taking their values and the measurement's own waiting). "1,000 in a row" is 1,000 bodies stored back to back (about 7,200 to 8,700 a second, five times the download's rate against the local Dovecot), three times, each with a list opened afresh and timed until the list shows every loaded one of them; "list updates" counts how many times the list joined all its pages' rows into its messages (rebuilds) and, after, how many times it replaced one page's rows in place. Medians, before → after.

| Open while writing | One body: commit / settled | Processor time per body | Main actor per body | 1,000 in a row: writes / settled | List updates (rebuilds / in place) | Main actor per body |
|---|---|---|---|---|---|---|
| Sidebars and 1 page | 0.096 / 2.66 → 0.091 / 2.55 ms | 3.85 → 3.28 ms | 0.166 → 0.133 ms | 120 / 120 → 124 / 124 ms | 9 / 0 → 0 / 9 | 0.002 → 0.002 ms |
| Sidebars and 10 pages | 0.094 / 2.92 → 0.098 / 2.86 ms | 4.08 → 3.96 ms | 0.450 → 0.156 ms | 135 / 138 → 133 / 136 ms | 46 / 0 → 0 / 44 | 0.021 → 0.005 ms |
| Sidebars and 50 pages | 0.110 / 3.32 → 0.091 / 2.69 ms | 4.86 → 3.92 ms | 1.41 → 0.152 ms | 111 / 115 → 130 / 133 ms | 37 / 0 → 0 / 36 | 0.064 → 0.005 ms |

Each stored body of a loaded message changes its page, so that page's query runs again and the list takes its rows on the main actor. Before, the list then rebuilt all its loaded messages: with 50 pages a body cost the main actor 8.5 times what it cost with one page. Now a page whose rows are the same messages in the same order as before (a body stored, a flag changed) has only its changed rows replaced, in place: a body costs the main actor 0.133 to 0.156 ms whatever the number of pages (1.14 times with 50 pages what it costs with one), and in the same run a flag change with 50 pages settled after 3.50 ms instead of 4.90 ms before. Stored back to back, the bodies' writes come faster than the page's fetches, so one fetch takes many of them and the list updates only 9 to 46 times for 1,000 bodies.

### How the writes got here

Each of these was measured while other builds ran on the machine, so the figures are noisy:

- Until #93 GRDB fetched every observation again on the writing connection before the write returned, so a write's commit grew with what was open: with 50 pages a new header committed in 133 ms and the batch rate was 2,400 /s; with nothing open a write took about 3.2 ms (2026-12-07, load 6 to 8). Since #93 the store's observations fetch on reader connections after the commit, and a write no longer reads the mailbox's whole date index when no flag operation is pending: 0.27 ms commit and 46 ms settled with 50 pages, 0.09 ms with nothing open, 7,600 /s for the batch with 50 pages (2026-12-07, load about 4 to 6). The same run with one reader connection instead of five settled after 127 ms with 50 pages instead of 51 ms.
- Until #98 every loaded page fetched again at every write to the messages, and the first page doubled its limit step by step as new mail arrived above it: with 50 pages a new header cost 225 ms of processor time and settled after 44 ms, and the batch settled after 146 ms (6,800 /s). Since #98: 7.9 ms, 4.0 ms and 32 ms (31,400 /s) in the same run (2026-12-08, load 20 to 34).

## What these show and what they do not

- Reads are fast and do not depend on how deep the page is: a page costs 2.0 to 2.1 ms on the quiet machine, of which SQLite's query is about 0.2 ms (its plan follows the inbox's date index, also for a cursor deep in the mailbox) and the rest is turning 200 rows into messages, about 10 µs each (the split was measured on 2026-12-07).
- Writes do not wait for the store's observations, and their commit does not grow with what is open: back to back, a new header commits in 0.11 to 0.39 ms and a flag change in 0.08 to 0.29 ms whatever is open. With nothing open a new header's commit took 0.32 to 0.39 ms, more than with one or more pages open (0.116 to 0.18 ms); the cause was not measured.
- A page of the message list fetches again only after a write that can have changed what it shows. The store notes which message rows each write inserted, updated or deleted (up to 1,000 rows), reads where those rows now are (their mailbox and place in the order) once per write, and each page compares them with what its last fetch read: its mailbox, the part of the order it covers and the rows it read. A new header or a flag change runs one page's query, not one per page. Before the list updated a page in place, with 50 pages loaded it cost 9.48 to 11.1 ms of processor time and settled after 3.60 to 5.25 ms, 1.09 to 1.82 times what it costs with one page (each run's figure against the same run's). Every page still fetches again after a write of more than 1,000 message rows, a write to another table its query reads (adding or removing a mailbox, or changing its role or delimiter; a mailbox listing that changes nothing writes nothing), and a write that lands while its fetch runs and changes something that fetch read. Other observations (the sidebar's, the unified inbox's) still fetch again at every write that touches their tables. Before the list updated a page in place, with 50 pages a flag change settled 1.57 to 1.82 times later than with one (4.83 to 5.25 ms against 2.89 to 3.08 ms, measured on 2026-12-08 before that change); the likely cause was that the list rebuilt its 10,000 messages on the main actor when one page changed. In one pair of runs since (see the bodies' table), the first under load 7 with Spotlight indexing, the flag change's settled time with 50 pages went from 4.90 to 3.50 ms after the list stopped rebuilding, which agrees with that cause but does not settle it.
- New mail above an open list makes the first page hold more than a page; the first page then asks for its whole range at once (restarting its query once) and from then on reads all of it, a page and the new mail above it, at each write that changes it.
- Between the fetch and the settled list, the list decodes the stored headers' charsets in the new rows away from the main actor, then the main actor takes the rows and rebuilds the list's messages: about 0.3 ms with one page, and with 50 pages (10,000 messages) loaded a few milliseconds (1.6 to 4 ms for a new header and 6 to 11 ms for a flag change, measured before #98). Since 2026-12-08 a page whose rows keep their messages and order (a flag changed, a body stored) has only its changed rows replaced, in time linear in the page (for what that did to the flag change with 50 pages, one pair of runs, see the bullet above). A page whose messages change (new mail, a message removed or moved, a date changed) still makes the list rebuild all its messages.
- The sidebar's counts read the account's indexes in full (2.09 to 2.80 ms for 85,600 messages) at every write to the account's messages; they do not hold up the write, but they are most of the settled time with nothing else open (3.07 to 3.75 ms settled for a new header with only the sidebars open).
- A batch of 1,000 new messages above an open list grows its first page to 1,200 rows in one step (its query restarts once). The list still settles 2.6 to 2.9 times later than the batch commits (27.3 to 31.0 ms against 9.64 to 11.8 ms): after the batch the first page reads its 1,200 rows again, which takes 12.2 to 13.9 ms on its own, besides the sidebars' fetches. Reading only the rows above the page's first message would remove most of it. With a list open the batch rate (32,200 to 36,600 /s) is the same however many pages are loaded, but stays below the rate with nothing open (81,500 to 111,300 /s).
- Not measured: drawing the list and the sidebar in the app's views, the reading view, bodies' files and their download (only the records of stored bodies are measured), search, a mailbox shown while its first sync runs, a debug build, a slower Mac or disk, more than 100,000 messages, and stores grown over time (deleted rows, fragmentation).
- The generated mail has no pending user actions; with many pending, the writes cost more.

## HTML sanitiser

```sh
MAIL_SANITIZER_MEASURE=1 MAIL_MEASURE_OUTPUT=sanitizer.jsonl \
  swift test -c release -Xswiftc -enable-testing --filter SanitizerMeasurementTests
```

No numbers are recorded here yet. With `MAIL_MEASURE_OUTPUT` every number is appended to that file as one JSON object per line, in the store measurement's form; every name starts with `sanitizer.`:

- `newsletter.mb1` and `newsletter.mb5` (timings of five runs, so `.median` and `.p95`, ms): sanitising the generated newsletter of 1 MB and 5 MB;
- `hostile.<shape>.x<repetitions>` (ms, one run): each hostile shape at each repetition count of `MAIL_SANITIZER_MEASURE_COUNTS`, the shape's name in lower case with `_` between words and the actual count in the name (`sanitizer.hostile.nested_tables.x40000`), so that inputs of another size never share a name;
- with `MAIL_SANITIZER_MEASURE_MEMORY=shape:size`, `memory.<shape>.size_<size>.` (and `limit_<limit>.` after it when `MAIL_SANITIZER_MEASURE_LIMIT` is set) followed by `peak_memory` and `peak_memory.before` (MB), `nodes` (count) and `bytes_per_node` (bytes).

The generated newsletter is shared with the reading measurement below (`GeneratedNewsletter` in the measurements' support code), so both measure the same HTML.

## Reading a message

```sh
MAIL_READING_MEASURE=1 MAIL_MEASURE_OUTPUT=reading.jsonl \
  swift test -c release -Xswiftc -enable-testing --filter ReadingMeasurement
```

The test opens messages in the reading view's model as the app does: the app's model (with the system's charset decoder on macOS) syncs an inbox from an in-process fake server into a store in a temporary directory, sync is stopped, and each message is shown in the reader until it has the document. The inputs are the sanitiser's generated newsletter of 1 MB and 5 MB (one 8-bit HTML part), 100 KB of plain text, and a short HTML part showing four images of 256 KB each from the message itself (`cid:`, base64). Every message is older than the retention period, so no body is stored until it is opened: each input is first opened in six copies, each body fetched on demand from the fake server and stored as a file (the first not counted), then the first copy is opened eleven times from its file in the store (the first not counted). The times are the reader's and the engine's own trace marks, recorded in memory: `message.read` (the whole read, off the main actor), `body.fetch` (the body found and its file mapped, or fetched first), `message.parse`, `html.sanitize` and `document.build`. A run takes about 20 seconds once built.

No numbers are recorded here yet. With `MAIL_MEASURE_OUTPUT` every number is appended to that file as one JSON object per line, in the store measurement's form; every name starts with `reading.`, then the input's name, `newsletter_mb1`, `newsletter_mb5`, `plain_kb100` or `inline_images_4_kb256`, then:

- from the store: `read`, `fetch`, `parse`, `sanitize` (HTML only) and `build` (timings of ten reads, so `.median` and `.p95`, ms): `reading.newsletter_mb1.read.median`, `reading.newsletter_mb1.sanitize.median`;
- fetched on demand: the same after `on_demand.` (timings of five reads): `reading.newsletter_mb1.on_demand.read.median`;
- `body_bytes`, `html_bytes` (HTML only: what the sanitiser was given) and `document_bytes` (bytes);

then `reading.peak_memory` (MB, the process's); and last the hang watchdog's counts: `reading.hangs.over_100ms` and `reading.hangs.over_250ms` (count) and `reading.hangs.longest` (ms).

The main actor must stay responsive while a message is read: the work is done off it, and a 5 MB newsletter takes most of a second. A hang watchdog (every 50 ms it times how long the main actor takes to run an empty job) watches from just before the first measured read to just after the last. Its window holds every read and, between reads, only the test's own checks of each read and, after each input's reads, that input's rows of the report (microseconds); the test's setup (generating the inputs, the first sync, loading the list) comes before it, and the peak memory and hang rows, the table and the output file after it. A wait of 100 ms or more is a long wait, printed after the table with the reads it overlapped; a wait of 250 ms or more is a hang, and the run fails on one, naming how many and the longest (the numbers are still written). When a read fails, its error ends the run, but the long waits before it are still printed and a hang among them still named. `reading.hangs.longest` is the longest wait of all, long or not. A probe starts every 50 ms, so a block of the main actor shows up to 50 ms shorter than it lasted (a 400 ms block was seen as 354 ms).

The reads from the store are warm: each opens a body file written moments before, so the operating system already holds it in memory. A body stored long ago may have to come from disk, which this does not measure. The file is mapped, not read, at `fetch`, so that cost would show mostly in `parse` (which first touches its pages) and in `read`, not in the `on_demand.` names. With ten and five samples, `.p95` is the slowest sample: the 95th percentile is the sample at rank ⌈0.95 × n⌉ in ascending order, the last one for any n under 20.

Not covered: the web view's load of the document (until `didFinish`, with the content rules and the `cid:` images it asks for), so `message.open` is not measured and nothing is drawn; marking the message read, which selecting it in the list also does; a real network (the fake server answers in the process: a fetch on demand costs no round trip, TLS or IMAP parsing); quoted-printable or base64 HTML, whose decoding would add to `parse` (the parser decodes the HTML part).

## Checking the ratio budgets

The ratio budgets of [0028](decisions/0028-performance-budgets.md) are listed in [performance-budgets.txt](performance-budgets.txt), each with the two JSON names it divides, its bound and the record's row. To compare measurements with them:

```sh
swift run performance-budgets store.jsonl sync.jsonl            # every budget
swift run performance-budgets --only store. store.jsonl          # only the store's budgets
```

It prints one line per budget (ratio, bound, PASS or FAIL, and the two numbers) and exits 0 only if every budget checked passed: a number that is missing, or a ratio that cannot be computed, fails too, and unreadable input exits 2. The files are read in order and a name given again takes its last line, so a re-measure appended to the same file, or given in a later file, is the one compared. `--failed PATH` writes the ids of the budgets that did not pass, and `--recheck PATH` then judges only those.

`scripts/performance-budgets.sh store|sync OUTDIR` does what the scheduled workflow (`.github/workflows/performance-budgets.yml`) does for one part, at the record's sizes: `store` runs the store measurement above at 100,000 messages (rows 1 to 3), `sync` runs `scripts/measure-first-sync.sh` with five mailboxes and bodies at 5,000 and at 50,000 messages (row 4, needs Dovecot). It compares the part and, if a budget did not pass, measures the part once more and judges again only what failed: a budget is broken only if it is outside its bound twice. A measurement that exits non-zero, or that reaches its time limit (`MAIL_BUDGETS_MEASURE_LIMIT` seconds, default 1,200 for `store` and 1,800 for `sync`), counts as not passing every budget of its pass, even if it wrote every number. OUTDIR gets the JSON lines, the measurements' output, the comparisons and a `verdict`: `passed`, `broken` (outside twice), `unmeasured` (a measurement failed or numbers were missing), `timeout` or `error` (the comparison could not run). It is heavy: run it on request only, one at a time. In the workflow the store part runs every night on Linux (where the list has no system charset decoder; both sides of each ratio are measured the same way) and the first-sync part once a week on macOS. A scheduled or manual run in which a part does not pass, or ends without a verdict, opens an issue titled "Performance budgets: scheduled check did not pass" that says what happened, or comments on it if it is open; pull requests never do. The absolute budgets are not checked there.
