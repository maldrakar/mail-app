# 0006. Local store on SQLite

- Status: Proposed
- Date: 2026-11-30

## Context

The app keeps a local copy of mail for speed, offline reading, on-device classification (0007) and search. Sync writes many rows at once; search needs full-text indexing.

## Decision

- Metadata and indexes live in SQLite in WAL mode, accessed through GRDB.
- Full-text search uses SQLite FTS5.
- Message bodies and attachments are stored as files, referenced from the database, not as database blobs.
- SwiftData is rejected: it has no full-text search and is weak at bulk writes.

## Consequences

- Mature, well-understood storage with concurrent readers and one writer, suited to sync running alongside the UI.
- We write and migrate the schema ourselves.
- GRDB becomes a key dependency (its licence must pass the check required by 0003).
- Keeping files and rows consistent is our responsibility, including cleanup after deletes and crashes.

## Revisit when

Stage 1 or stage 9 (search) shows that this store cannot meet sync or search performance targets.
