# 0024. Body download defaults, with one syncing process enforced by the core

- Status: Proposed
- Date: 2026-12-06

## Context

0018 set the defaults for downloading message bodies that 0015 left open, and said that one process syncs a given data directory at a time. One of its consequences says that the command-line client refuses a second syncing process and that the core does not enforce this itself, so every app built on it must. That is no longer true. Stage 2 brought a second app on the core, the macOS app, and the lock moved from the command-line client into the core: the mail engine takes a lock on its data directory when it starts sync and fails at once as busy while another process or engine holds it, and the command-line client's commands that change the store outside sync take the same lock. This record restates 0018 with that consequence as it is now. It supersedes 0018 and, like it, refines 0015.

## Decision

- The background download skips messages larger than 25 MB (25 MiB), judged by the size the server reports for the message. They are fetched only when opened. The limit is a policy value ready to become a setting; whether users see it is decided with the settings UI.
- A body the user opened stays for 30 days after it was last opened, even when its message is outside the retention period. Eviction removes bodies only; headers always stay.
- In the background, a body is set aside for 24 hours after 3 failed attempts, after 5 failures before its first byte (the connection dropped or the server went silent) that happen while the connection otherwise works, or when the server refuses it. It is given up for good only when the server refuses it again after its own mailbox served another message, or when the body's own response cannot be taken because it exceeds the client's response limit; every other failing body is tried again after its 24 hours. Opening a message always tries again.
- Bodies are stored as one raw message file per message, under the app's data directory, readable by the owner only, outside the database. The same message in two mailboxes (for example Gmail's All Mail and a label) is stored twice; this is an accepted cost for now.
- One process syncs a given data directory at a time. Other processes may read stored bodies and fetch bodies on demand, but only the syncing process downloads in the background and tidies.

## Consequences

- Large attachments do not fill the disk unasked; opening such a message needs a connection.
- Disk use can exceed what the retention period alone suggests: opened bodies stay for their grace period, and messages in several mailboxes take their space more than once.
- A body that fails for reasons of its own does not block the others and is set aside after a few tries instead of being retried without pause, and a server outage sets nothing aside.
- Bodies sit in files only the user can read; the database holds no message bodies.
- The core enforces one syncing process: a mail engine that starts sync on a data directory holds that directory's lock until it stops, and a second start on it, in any process, fails at once as busy. An app on the core gets this by starting sync through the engine. The lock is an advisory file lock, which holds only on a local disk, and an engine made without a data directory takes none.

## Revisit when

- Search is built.
- Disk-use measurements on real mailboxes are available.
- A provider is supported where the same message in several folders dominates disk use.
