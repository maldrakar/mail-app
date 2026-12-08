# Decision records

This folder holds the project's architectural and key product decisions, one per file. The roadmap says what we build; these records say why it is built that way.

## How they work

- One file per decision, numbered `NNNN-short-title.md` (for example `0004-swift-only-core.md`). Numbers are never reused.
- Each record has these fields:
  - **Status**: Proposed, Accepted, Superseded by NNNN, or Rejected.
  - **Date**: when the record was written.
  - **Context**: the situation and forces that call for a decision.
  - **Decision**: what is decided.
  - **Consequences**: what follows, good and bad, including open uncertainty.
  - **Revisit when**: the condition that should reopen the decision.
- Only the owner moves a record to Accepted (or Rejected). Agents write records as Proposed.
- Accepted records bind all work. Proposed records are recommendations and do not bind.
- A record is never edited to change its decision. To change a decision, write a new record and set the old one's status to "Superseded by NNNN". Fixing typos or adding links is fine.
- Keep each record under about 40 lines. Put long analysis in the pull request that introduces the record.
- Update the index below whenever a record is added or its status changes.

## Index

| # | Title | Status |
|---|-------|--------|
| [0001](0001-pure-client-no-server.md) | Pure client, no project-run server | Accepted |
| [0002](0002-platforms.md) | Platforms | Accepted |
| [0003](0003-free-and-apache-2.md) | Free for everyone, Apache-2.0 | Accepted |
| [0004](0004-swift-only-core.md) | Swift-only core | Accepted |
| [0005](0005-provider-abstraction.md) | Provider abstraction, IMAP/SMTP first | Accepted |
| [0006](0006-local-store-sqlite.md) | Local store on SQLite | Accepted |
| [0007](0007-layered-on-device-classification.md) | Layered on-device classification | Accepted |
| [0008](0008-notifications-without-relay.md) | Notifications without a push relay | Accepted |
| [0009](0009-html-mail-rendering.md) | HTML mail rendering | Accepted |
| [0010](0010-device-sync-via-icloud.md) | Settings sync between devices through the user's iCloud | Accepted |
| [0011](0011-multiple-accounts-unified.md) | Multiple accounts with a unified view | Accepted |
| [0012](0012-credential-storage.md) | Credential storage | Accepted |
| [0013](0013-native-ui-first.md) | Native UI first | Accepted |
| [0014](0014-command-line-client.md) | Command-line client | Accepted |
| [0015](0015-offline-depth.md) | Offline depth | Accepted |
| [0016](0016-imap-client-library.md) | IMAP client library | Accepted |
| [0017](0017-portable-core-linux.md) | Portable core, command-line client on Linux later | Accepted |
| [0018](0018-body-download-defaults.md) | Body download defaults | Superseded by [0024](0024-body-download-defaults-core-lock.md) |
| [0019](0019-macos-app-structure.md) | Structure of the macOS app | Accepted |
| [0020](0020-user-changes-local-first.md) | Changes made by the user: local first, through a queue | Accepted |
| [0021](0021-message-reading-mime-html.md) | Reading a message: MIME parsing and HTML sanitising | Accepted |
| [0022](0022-local-store-encryption.md) | Encryption of the local store | Accepted |
| [0023](0023-xcode-27.md) | Xcode 27 and the JSON project format | Accepted |
| [0024](0024-body-download-defaults-core-lock.md) | Body download defaults, with one syncing process enforced by the core (supersedes 0018) | Accepted |
| [0025](0025-smtp-client.md) | SMTP client | Accepted |
| [0026](0026-sending-mail.md) | Sending mail: outbox, outcome, Sent copy, identity | Accepted |
| [0027](0027-composing-and-drafts.md) | Composing: format, replies, attachments, drafts | Accepted |
| [0028](0028-performance-budgets.md) | Performance budgets | Proposed |
