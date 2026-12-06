# 0018. Body download defaults

- Status: Superseded by 0024
- Date: 2026-12-02

## Context

0015 sets how much mail is kept on the device: all headers, and the bodies of the last 90 days, downloaded in the background. It leaves open whether large attachments follow the same policy or are always fetched on demand. Stage 1 built the background download and had to choose defaults for that question and for a few others 0015 does not cover: how long a body the user opened is kept, how the download treats a body that keeps failing, and how bodies are stored. This record states those choices so the owner can confirm or change them. It refines 0015 and does not supersede it.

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
- The command-line client refuses a second syncing process on the same data directory; the core does not enforce this itself, so every app built on it must.

## Revisit when

- Search is built.
- Disk-use measurements on real mailboxes are available.
- A provider is supported where the same message in several folders dominates disk use.
