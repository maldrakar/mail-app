import GRDB

/// The database schema as a list of versioned migrations.
///
/// A migration is immutable once merged: never edit one, add a new one instead. Migrations are
/// written in plain SQL so that what they do cannot change with a library upgrade.
enum Schema {
  static var migrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1", migrate: v1)
    return migrator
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
