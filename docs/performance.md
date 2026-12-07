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
| First sync | 6.9 s | 7,300 messages/s | 54 MB |
| Second sync, no changes | 0.16 s | | 31 MB |
| `sync --bodies`, retention `all` | 2,423 s | 21 bodies/s, 0.02 MB/s | 40 MB |

Database after the first sync: 51 MB. `verify --deep` matched every mailbox. All 50,000 bodies stored: 52 MB of raw messages, 205 MB of disk in the bodies directory (one small file per body).

The body download slows down as the mailbox grows: the same profile took 24 s for 5,000 messages (209 bodies/s) and 94 s for 10,000 (107 bodies/s), so its time grows with about the square of the number of bodies. The likely cause, not yet confirmed: choosing each next body looks over every body still queued; the transfer itself is not what takes the time.

## How to repeat it

```sh
scripts/measure-first-sync.sh [count] [--mailboxes N] [--bodies] [--json PATH]   # default count: 50,000
```

The script needs Homebrew Dovecot (`brew install dovecot`). It starts a throwaway Dovecot on localhost, writes `count` generated messages into one INBOX, builds the command-line client in release mode, adds the account, times a first and a second (no-change) one-pass `sync`, runs `verify --deep`, prints wall time, rate, peak memory and database size, and removes everything it created, also when it fails or is interrupted. It is heavy: run it on request only, never from `scripts/check.sh` or `scripts/integration.sh` (see [CLAUDE.md](../CLAUDE.md)). Without options it does exactly what it did for the 2026-12-02 baseline.

- `--mailboxes N` spreads the messages over N mailboxes of uneven size: INBOX gets half, the other N-1 (Sent, then Archive, Lists, Receipts, ...) share the rest in the ratio N-1 : N-2 : ... : 1, each with dates over the same three years.
- `--bodies` then sets the account's body retention to `all` (the generated dates span three years, the default keeps 90 days; no generated message comes near the 25 MB that leaves a body for on demand), times a one-pass `sync --bodies`, and prints bodies per second, MB per second, peak memory, the bodies' raw size and the disk use of the bodies directory. The run fails unless that sync exits 0 and `status` and `mailboxes` show a stored body for every message of every mailbox, with none queued, left for on demand or failed.
- `--json PATH` (default: the environment variable `MAIL_MEASURE_OUTPUT`) appends one JSON object per line for each number, only when the whole run succeeded: `{"name":"sync.first.wall","value":5.9,"unit":"s"}`, units `s`, `MB`, `per_s` and `count`. The names are `sync.`, then `mailboxes.` when N is more than 1 (those numbers are not comparable with one INBOX), then one of `server.messages`, `server.mailboxes`, `server.maildir`, `first.wall`, `first.rate`, `first.peak_memory`, `second.wall`, `second.peak_memory`, `database.size`, `stored.messages`, and with `--bodies` `bodies.wall`, `bodies.rate` (bodies per second), `bodies.mb_rate` (MB per second), `bodies.peak_memory`, `bodies.downloaded`, `bodies.downloaded_size` (raw, as `status` reports it) and `bodies.directory` (disk use). `--bodies` changes none of the header numbers, so it adds no part to their names. The message count is not part of the names: compare runs of the same command.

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
