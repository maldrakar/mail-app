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
