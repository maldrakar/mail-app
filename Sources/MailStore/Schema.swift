import GRDB

/// The database schema as a list of versioned migrations.
///
/// A migration is immutable once merged: never edit one, add a new one instead. Migrations are
/// written in plain SQL so that what they do cannot change with a library upgrade.
enum Schema {
  static var migrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1", migrate: v1)
    migrator.registerMigration("v2", migrate: v2)
    migrator.registerMigration("v3", migrate: v3)
    return migrator
  }

  /// The senders whose remote images the user allows (0009), across accounts: one row per
  /// sender address, as ``SenderAddress`` normalises it (domain in lower case, local part as
  /// written). `allowedAt` is integer milliseconds since 1970: when the user allowed it. A
  /// setting, not mail data: no foreign key, so it outlives the accounts and messages it came
  /// from.
  private static func v3(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE remoteImageSender (
          address TEXT PRIMARY KEY NOT NULL,
          allowedAt INTEGER NOT NULL
        ) WITHOUT ROWID;
        """)
  }

  /// Message bodies stored as files (0006, 0015): what the database records about each body,
  /// and a list of body files waiting to be deleted.
  ///
  /// - `message.bodySize`: the size of the body file in bytes, while `bodyState` is
  ///   `downloaded`.
  /// - `message.bodyDownloadedAt`, `message.bodyOpenedAt`: integer milliseconds since 1970; when
  ///   the body was stored, and when it was last opened (on demand).
  /// - `message.bodyFailure`: why the background download stopped trying this body for good:
  ///   `permanent` (the server refused it again after its mailbox served another body) or
  ///   `messageTooLarge` (the provider cannot take the response that carries it); `NULL` while
  ///   it is still wanted. An on-demand fetch still tries it.
  /// - `message.bodyAttempts`: failures that may pass or may not be about the body (a dropped
  ///   connection while the body was arriving, a broken session), counted towards the policy's
  ///   limit.
  /// - `message.bodyNoByteFailures`: failures before the body's first byte that counted (with
  ///   evidence that the connection worked), in a row; counted towards the policy's own limit.
  /// - `message.bodyRefused`: 1 when the server refused the body on a session that went on
  ///   (perhaps for the mailbox, not the message); 2 when, since then, the mailbox served another
  ///   body, so a refusal again gives the body up for good; 0 otherwise.
  /// - `message.bodyRetryAfter`: integer milliseconds since 1970; after that many failures, or a
  ///   refusal, the background download sets the body aside until then, and tries it again
  ///   afterwards.
  /// - `bodyGarbage`: body files to delete, one row per message whose stored body stopped
  ///   being valid (the message or its mailbox was deleted, or the body evicted). Triggers add
  ///   the rows in the same transaction as the change, so a crash never loses one; the files
  ///   are deleted afterwards, then the rows. It has no foreign keys: its rows outlive the
  ///   messages they name.
  ///
  /// No body was ever stored before this migration, so a `downloaded` state from v1 is reset.
  private static func v2(_ db: Database) throws {
    try db.execute(
      sql: """
        UPDATE message SET bodyState = 'notDownloaded' WHERE bodyState <> 'notDownloaded';

        ALTER TABLE message ADD COLUMN bodySize INTEGER;
        ALTER TABLE message ADD COLUMN bodyDownloadedAt INTEGER;
        ALTER TABLE message ADD COLUMN bodyOpenedAt INTEGER;
        ALTER TABLE message ADD COLUMN bodyFailure TEXT;
        ALTER TABLE message ADD COLUMN bodyAttempts INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE message ADD COLUMN bodyRetryAfter INTEGER;
        ALTER TABLE message ADD COLUMN bodyNoByteFailures INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE message ADD COLUMN bodyRefused INTEGER NOT NULL DEFAULT 0;

        CREATE INDEX message_body_wanted ON message(receivedDate)
          WHERE bodyState = 'notDownloaded' AND bodyFailure IS NULL;
        CREATE INDEX message_body_stored ON message(mailboxId, receivedDate)
          WHERE bodyState = 'downloaded';

        CREATE TABLE bodyGarbage (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL,
          messageId INTEGER NOT NULL
        );
        CREATE INDEX bodyGarbage_account ON bodyGarbage(accountId);

        CREATE TRIGGER message_body_deleted AFTER DELETE ON message
          WHEN old.bodyState = 'downloaded'
          BEGIN
            INSERT INTO bodyGarbage (accountId, messageId)
            SELECT accountId, old.id FROM mailbox WHERE id = old.mailboxId;
          END;

        CREATE TRIGGER message_body_evicted AFTER UPDATE OF bodyState ON message
          WHEN old.bodyState = 'downloaded' AND new.bodyState <> 'downloaded'
          BEGIN
            INSERT INTO bodyGarbage (accountId, messageId)
            SELECT accountId, old.id FROM mailbox WHERE id = old.mailboxId;
          END;

        -- A mailbox deleted directly or with its account: its messages are deleted by the
        -- foreign key after the mailbox row is gone, so the trigger above cannot name the
        -- account any more.
        CREATE TRIGGER mailbox_bodies_deleted BEFORE DELETE ON mailbox
          BEGIN
            INSERT INTO bodyGarbage (accountId, messageId)
            SELECT old.accountId, id FROM message
            WHERE mailboxId = old.id AND bodyState = 'downloaded';
          END;
        """)
  }

  /// The first schema: accounts, mailboxes with their sync state, and message headers.
  ///
  /// Notes for later migrations:
  /// - `message.id` is an integer primary key that is never reused (`AUTOINCREMENT`), so a
  ///   full-text index can be added as an FTS5 external-content table with
  ///   `content_rowid = id`.
  /// - Dates are integer milliseconds since 1970 (UTC).
  /// - Address lists, references and keywords are JSON arrays; `NULL` means empty.
  /// - `account.bodyRetentionDays` `NULL` means keep every body.
  private static func v1(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE account (
          id TEXT PRIMARY KEY NOT NULL,
          displayName TEXT NOT NULL,
          emailAddress TEXT NOT NULL,
          providerKind TEXT NOT NULL,
          incomingHost TEXT NOT NULL,
          incomingPort INTEGER NOT NULL,
          incomingSecurity TEXT NOT NULL,
          incomingUsername TEXT NOT NULL,
          outgoingHost TEXT NOT NULL,
          outgoingPort INTEGER NOT NULL,
          outgoingSecurity TEXT NOT NULL,
          outgoingUsername TEXT NOT NULL,
          bodyRetentionDays INTEGER DEFAULT 90
            CHECK (bodyRetentionDays IS NULL OR bodyRetentionDays > 0)
        );

        CREATE TABLE mailbox (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          path TEXT NOT NULL,
          delimiter TEXT,
          role TEXT NOT NULL DEFAULT 'none',
          uidValidity INTEGER,
          uidNext INTEGER,
          highestModSeq INTEGER,
          progressCursor TEXT,
          UNIQUE (accountId, path)
        );
        CREATE INDEX mailbox_role ON mailbox(role);

        CREATE TABLE message (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
          uid INTEGER NOT NULL CHECK (uid BETWEEN 1 AND 4294967295),
          messageIdHeader TEXT,
          inReplyTo TEXT,
          referencesHeader TEXT,
          subject TEXT,
          fromAddresses TEXT,
          toAddresses TEXT,
          ccAddresses TEXT,
          bccAddresses TEXT,
          replyToAddresses TEXT,
          sentDate INTEGER,
          receivedDate INTEGER NOT NULL,
          size INTEGER,
          isSeen BOOLEAN NOT NULL DEFAULT 0,
          isAnswered BOOLEAN NOT NULL DEFAULT 0,
          isFlagged BOOLEAN NOT NULL DEFAULT 0,
          isDeleted BOOLEAN NOT NULL DEFAULT 0,
          isDraft BOOLEAN NOT NULL DEFAULT 0,
          keywords TEXT,
          bodyStructure BLOB,
          bodyState TEXT NOT NULL DEFAULT 'notDownloaded',
          UNIQUE (mailboxId, uid)
        );
        CREATE INDEX message_mailbox_date ON message(mailboxId, receivedDate);
        CREATE INDEX message_mailbox_unread ON message(mailboxId) WHERE isSeen = 0;
        """)
  }
}
