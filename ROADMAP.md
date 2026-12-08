# Roadmap

## How to read this

- Stages are outcomes a user (or a test) can observe, not designs.
- No library names, file names or implementation detail belong here. The reasons behind choices live in [docs/decisions/](docs/decisions/README.md).
- This file is rewritten after each iteration. Finished stages collapse to one line.
- If this file contradicts an accepted decision record, the decision record wins.
- The working plan of a stage is written when the stage starts and deleted when it ends (see CLAUDE.md).

## Stages

The command-line client on macOS is a first-class app, not a test tool: it grows with each stage (decision 0014). The shared core is kept buildable and tested on Linux from stage 1 on, so the command-line client can later run there too (decision 0017). Every stage ends with the performance budgets checked: speed and memory measured and within their bounds, or a regression fixed or knowingly accepted in a new decision (decision 0028).

| # | Outcome | Status |
|---|---------|--------|
| 0 | Foundations: decisions accepted; repository, check script and CI in place | done |
| 1 | Sync core: several IMAP accounts and their message bodies sync into a local store, checked against the server through the command-line client | done |
| 2 | Read mail on macOS, and act on it: in the macOS app and the command-line client, the mailboxes of several accounts and each mailbox's messages as a flat list; messages read safely (no code runs, remote content only when allowed), attachments opened and saved; read and unread, flag, move and delete (to the Trash, removal for good only after confirmation) sent to the server | done |
| 3 | Compose and send: in the macOS app and the command-line client, new messages, replies, replies to all and forwards, in plain text with attachments, sent through each account's own outgoing server; drafts kept on the device; an outbox that sends once the server can be reached, never sends a message twice without the user deciding (one that may have been sent waits for "send again" or "mark as sent") and returns a refused message to the drafts with the reason; a copy in the account's Sent mailbox; the original of a reply marked as answered | done |
| 4 | Smart inbox v1: built-in groups from rule-based signals | not started |
| 5 | Sign-in for Google and Microsoft (OAuth), provider verification | not started |
| 6 | Several accounts in one unified inbox | not started |
| 7 | iPhone and iPad; settings and groups sync between the user's devices | not started |
| 8 | User-defined groups (on-device ML) | not started |
| 9 | Search, notifications polish | not started |
| 10 | Apple Watch | not started |
| 11 | Cosmetic purchases, App Store release | not started |
| 12 | Command-line client on Linux | not started |

## Open questions

- Working name is `mail-app`; it may change.
- Apple Developer account and domain: the owner will set these up.
- The order of stages after 3 may change.
- Opening a draft another mail program left on the server as a new local draft (decision 0027) was deferred from stage 3 and is not yet placed in a stage.
