# 0015. Offline depth

- Status: Accepted
- Date: 2026-12-01

## Context

The local store (0006) keeps a copy of mail for speed, offline reading, classification (0007) and search. Mailboxes can hold tens of thousands of messages and many gigabytes of bodies. Downloading everything costs disk space and first-sync time; downloading only headers makes offline reading and full-text search weak. The sync core (stage 1) needs to know how much to keep.

## Decision

- Headers of all messages are always stored on the device.
- Message bodies of the last 90 days are downloaded in the background; older bodies are fetched on demand when opened.
- The period is a setting, up to "keep everything".

## Consequences

- Full-text search (a later stage) covers only downloaded bodies; users who want complete search choose "keep everything".
- Disk use stays bounded by default.
- The sync core needs a per-account retention setting and a background body-download queue.
- Open: whether large attachments follow the same policy or are always fetched on demand.

## Revisit when

Search is built, or disk-use measurements on real mailboxes contradict the default.
