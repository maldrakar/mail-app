import GRDB

/// The database schema as a list of versioned migrations.
///
/// A migration is immutable once merged: never edit one, add a new one instead. Migrations are
/// written in plain SQL so that what they do cannot change with a library upgrade.
///
/// A table that an observation reads must have a rowid: observations learn of changes through
/// the transaction observer of `StoreObservations`, and SQLite reports no change to a
/// `WITHOUT ROWID` table, so an observation would never see its changes. The
/// `WITHOUT ROWID` tables (`remoteImageSender`, `refetchRequest`) are read by no observation;
/// `ObservedTablesTests` fails when that changes or another one is added.
enum Schema {
  static var migrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1", migrate: v1)
    migrator.registerMigration("v2", migrate: v2)
    migrator.registerMigration("v3", migrate: v3)
    migrator.registerMigration("v4", migrate: v4)
    migrator.registerMigration("v5", migrate: v5)
    migrator.registerMigration("v6", migrate: v6)
    migrator.registerMigration("v7", migrate: v7)
    migrator.registerMigration("v8", migrate: v8)
    migrator.registerMigration("v9", migrate: v9)
    migrator.registerMigration("v10", migrate: v10)
    return migrator
  }

  /// Indexes that keep the cost of each body the background download stores independent of the
  /// number of messages (0015). Additive: no table or row changes, so existing stores keep
  /// working, and observations see the same tables.
  /// - `message_body_queue`: the bodies still wanted of each mailbox, by date: the queue reads
  ///   the newest of each mailbox from it instead of sorting every queued body.
  /// - `message_body_refused`: the few bodies set aside after a refusal (`bodyRefused` 1), by
  ///   mailbox: recording a stored body releases those of its mailbox without reading every
  ///   message of the mailbox.
  private static func v10(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE INDEX message_body_queue ON message(mailboxId, receivedDate)
          WHERE bodyState = 'notDownloaded' AND bodyFailure IS NULL;
        CREATE INDEX message_body_refused ON message(mailboxId) WHERE bodyRefused = 1;
        """)
  }

  /// The evidence for a message that may have been sent (0026): what the last look in its
  /// account's Sent mailbox found. Additive: three columns of `outboxEntry`, `NULL` in every
  /// existing row (no look made).
  /// - `sentCopyCheckedAt`: when the sync of Sent that the last look read began.
  /// - `sentCopyFoundAt`: when the sync of Sent that found a message with the entry's
  ///   `Message-ID` began; `NULL` while none was found.
  /// - `sentCopyMessageId`: that message's row, while it is stored (forgotten when it is
  ///   deleted). No message content is stored.
  private static func v9(_ db: Database) throws {
    try db.execute(
      sql: """
        ALTER TABLE outboxEntry ADD COLUMN sentCopyCheckedAt INTEGER;
        ALTER TABLE outboxEntry ADD COLUMN sentCopyFoundAt INTEGER;
        ALTER TABLE outboxEntry ADD COLUMN sentCopyMessageId INTEGER
          REFERENCES message(id) ON DELETE SET NULL;
        CREATE INDEX outboxEntry_sentCopyMessage ON outboxEntry(sentCopyMessageId);
        """)
  }

  /// `accountSending` is rebuilt as a table with a rowid, so that the observations that read it
  /// (an account's Sent settings; its outbox, with the hold on its sending) see its changes: v7
  /// made it `WITHOUT ROWID`, and SQLite reports no change to such a table. Its columns,
  /// constraints, foreign keys and rows are kept; no other table, index or trigger names it.
  private static func v8(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE accountSending_v8 (
          accountId TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          sentMailboxId INTEGER REFERENCES mailbox(id) ON DELETE SET NULL,
          sentCopyMode TEXT CHECK (sentCopyMode IN ('providerFiles', 'append', 'none')),
          outgoingSizeLimit INTEGER CHECK (outgoingSizeLimit > 0),
          holdReason TEXT,
          holdSince INTEGER,
          CHECK ((holdReason IS NULL) = (holdSince IS NULL))
        );
        INSERT INTO accountSending_v8 (accountId, sentMailboxId, sentCopyMode, outgoingSizeLimit,
          holdReason, holdSince)
        SELECT accountId, sentMailboxId, sentCopyMode, outgoingSizeLimit, holdReason, holdSince
        FROM accountSending;
        DROP TABLE accountSending;
        ALTER TABLE accountSending_v8 RENAME TO accountSending;
        """)
  }

  /// Sending (0026) and local drafts (0027).
  ///
  /// New tables (dates are integer milliseconds since 1970; address lists and references JSON
  /// arrays, `NULL` for empty; a failure (`SendFailure`) is a JSON object):
  /// - `accountSending`: an account's settings and state for sending, one row at most per
  ///   account (none: every default). `sentMailboxId` is the Sent the user chose (forgotten
  ///   when its mailbox's row is deleted); `sentCopyMode` the user's choice of who files sent
  ///   mail (`providerFiles`, `append`, `none`; `NULL`: the default by provider kind, decided
  ///   outside the store); `outgoingSizeLimit` the last size the outgoing server announced;
  ///   `holdReason` and `holdSince` the hold a rejected password put on the account's sending.
  /// - `outboxEntry`: the outbox, per account in `id` order (oldest first). Each row names its
  ///   message's files (`fileName`, as sent; `sentCopyFileName`, with its Bcc header, when it
  ///   differs) beside the bodies, its envelope and a summary of its header, and the state of
  ///   its sending: `state` (see `OutboxState`), the attempts begun, the failures the server
  ///   answered that count towards the bound with the time of the first, the last failure, when
  ///   it is due again, and for a Sent copy waiting for a mailbox when it was accepted. Its
  ///   account cannot be deleted while it exists (`RESTRICT`): removing an account settles its
  ///   outbox first.
  /// - `draft`, `draftAttachment`: local drafts with their attachments' files; a draft returned
  ///   from the outbox keeps the reason (`returnReason`) and the message as it was written
  ///   (`returnedFileName`).
  /// - `sentCopy`: a Sent copy this device stored, from when the server accepted the message
  ///   until the server holds the copy: its file (which serves as its local message's body), what
  ///   its list and a new local message need, and its local message (`messageId`, in a Sent
  ///   mailbox, without a UID until the append names one). It does not depend on that message:
  ///   when the message's row is deleted (its mailbox gone), the copy stays. `keptReason` is set
  ///   when it is kept on this device only (`refused`, `failed`, `sentMailboxGone`), with the
  ///   server's answer and when, if known; the trigger `sentCopy_messageGone` keeps a copy whose
  ///   message's row is deleted as `sentMailboxGone` (an answer it had stays), so that no path
  ///   that deletes messages loses one. Deleted with its account, or when the server holds it, or
  ///   when the user discards it.
  ///
  /// File names are the store's own (32 hexadecimal digits) and never reused; a file is the
  /// store's while a row names it, and deleted when none does.
  ///
  /// `pendingOperation` is rebuilt (SQLite cannot change a `CHECK` in place) to take a fourth
  /// kind, `append`: a Sent copy to append to `mailboxId`, always without a UID (its row gets
  /// the one the server names). Its rows, indexes and `AUTOINCREMENT` high-water mark are kept,
  /// so an operation identifier is still never reused.
  private static func v7(_ db: Database) throws {
    let sequence = try Int64.fetchOne(
      db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'pendingOperation'")
    try db.execute(
      sql: """
        CREATE TABLE pendingOperation_v7 (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE RESTRICT,
          kind TEXT NOT NULL CHECK (kind IN ('flag', 'move', 'remove', 'append')),
          mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE RESTRICT,
          uid INTEGER CHECK (uid BETWEEN 1 AND 4294967295),
          uidValidity INTEGER CHECK (uidValidity BETWEEN 0 AND 4294967295),
          flag TEXT CHECK (flag IN ('isSeen', 'isAnswered', 'isFlagged', 'isDraft')),
          value BOOLEAN,
          previousValue BOOLEAN,
          targetMailboxId INTEGER REFERENCES mailbox(id) ON DELETE RESTRICT,
          revision INTEGER NOT NULL DEFAULT 0,
          progress TEXT,
          heldUid INTEGER CHECK (heldUid BETWEEN 1 AND 4294967295),
          heldUidValidity INTEGER
            CHECK ((heldUid IS NULL) = (heldUidValidity IS NULL)
              AND (heldUidValidity IS NULL OR heldUidValidity BETWEEN 0 AND 4294967295)),
          CHECK ((uid IS NULL) = (uidValidity IS NULL)),
          CHECK ((kind = 'flag')
            = (flag IS NOT NULL AND value IS NOT NULL AND previousValue IS NOT NULL)),
          CHECK ((kind = 'move') = (targetMailboxId IS NOT NULL)),
          CHECK (kind <> 'append' OR uid IS NULL)
        );
        INSERT INTO pendingOperation_v7 (id, accountId, messageId, kind, mailboxId, uid,
          uidValidity, flag, value, previousValue, targetMailboxId, revision, progress, heldUid,
          heldUidValidity)
        SELECT id, accountId, messageId, kind, mailboxId, uid, uidValidity, flag, value,
          previousValue, targetMailboxId, revision, progress, heldUid, heldUidValidity
        FROM pendingOperation;
        DROP TABLE pendingOperation;
        ALTER TABLE pendingOperation_v7 RENAME TO pendingOperation;
        CREATE INDEX pendingOperation_account ON pendingOperation(accountId);
        CREATE INDEX pendingOperation_message ON pendingOperation(messageId);
        CREATE INDEX pendingOperation_mailbox ON pendingOperation(mailboxId, uid);
        CREATE INDEX pendingOperation_target ON pendingOperation(targetMailboxId);
        CREATE UNIQUE INDEX pendingOperation_flag ON pendingOperation(messageId, flag)
          WHERE kind = 'flag';

        CREATE TABLE accountSending (
          accountId TEXT PRIMARY KEY NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          sentMailboxId INTEGER REFERENCES mailbox(id) ON DELETE SET NULL,
          sentCopyMode TEXT CHECK (sentCopyMode IN ('providerFiles', 'append', 'none')),
          outgoingSizeLimit INTEGER CHECK (outgoingSizeLimit > 0),
          holdReason TEXT,
          holdSince INTEGER,
          CHECK ((holdReason IS NULL) = (holdSince IS NULL))
        ) WITHOUT ROWID;

        CREATE TABLE outboxEntry (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE RESTRICT,
          state TEXT NOT NULL CHECK (state IN ('queued', 'waiting', 'sending', 'awaitingAnswer',
            'mayHaveBeenSent', 'sentCopyWaiting')),
          fileName TEXT NOT NULL UNIQUE,
          fileSize INTEGER NOT NULL CHECK (fileSize >= 0),
          sentCopyFileName TEXT UNIQUE,
          sentCopyFileSize INTEGER CHECK (sentCopyFileSize >= 0),
          kind TEXT NOT NULL CHECK (kind IN ('new', 'reply', 'replyAll', 'forward')),
          sender TEXT NOT NULL,
          recipients TEXT NOT NULL,
          requiresUtf8 BOOLEAN NOT NULL DEFAULT 0,
          messageIdHeader TEXT NOT NULL,
          inReplyTo TEXT,
          referencesHeader TEXT,
          subject TEXT,
          fromAddresses TEXT,
          toAddresses TEXT,
          ccAddresses TEXT,
          bccAddresses TEXT,
          sentDate INTEGER NOT NULL,
          originalMessageId INTEGER REFERENCES message(id) ON DELETE SET NULL,
          queuedAt INTEGER NOT NULL,
          attemptCount INTEGER NOT NULL DEFAULT 0,
          attemptStartedAt INTEGER,
          failureCount INTEGER NOT NULL DEFAULT 0 CHECK (failureCount >= 0),
          firstFailureAt INTEGER,
          lastError TEXT,
          lastErrorAt INTEGER,
          retryAfter INTEGER,
          sentAt INTEGER,
          CHECK ((sentCopyFileName IS NULL) = (sentCopyFileSize IS NULL)),
          CHECK ((failureCount = 0) = (firstFailureAt IS NULL)),
          CHECK ((lastError IS NULL) = (lastErrorAt IS NULL)),
          CHECK ((state = 'sentCopyWaiting') = (sentAt IS NOT NULL))
        );
        CREATE INDEX outboxEntry_account ON outboxEntry(accountId, id);
        CREATE INDEX outboxEntry_original ON outboxEntry(originalMessageId);

        CREATE TABLE draft (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          kind TEXT NOT NULL CHECK (kind IN ('new', 'reply', 'replyAll', 'forward')),
          originalMessageId INTEGER REFERENCES message(id) ON DELETE SET NULL,
          inReplyTo TEXT,
          referencesHeader TEXT,
          toAddresses TEXT,
          ccAddresses TEXT,
          bccAddresses TEXT,
          subject TEXT,
          body TEXT NOT NULL DEFAULT '',
          createdAt INTEGER NOT NULL,
          updatedAt INTEGER NOT NULL,
          returnReason TEXT,
          returnedAt INTEGER,
          returnedFileName TEXT UNIQUE,
          returnedFileSize INTEGER CHECK (returnedFileSize >= 0),
          returnedMessageIdHeader TEXT,
          CHECK ((returnReason IS NULL) = (returnedAt IS NULL)),
          CHECK ((returnedFileName IS NULL) = (returnedFileSize IS NULL)),
          CHECK (returnedFileName IS NULL OR returnReason IS NOT NULL)
        );
        CREATE INDEX draft_account ON draft(accountId, updatedAt);
        CREATE INDEX draft_original ON draft(originalMessageId);

        CREATE TABLE draftAttachment (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          draftId INTEGER NOT NULL REFERENCES draft(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          mediaType TEXT NOT NULL,
          fileName TEXT NOT NULL UNIQUE,
          fileSize INTEGER NOT NULL CHECK (fileSize >= 0)
        );
        CREATE INDEX draftAttachment_draft ON draftAttachment(draftId);

        CREATE TABLE sentCopy (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          messageId INTEGER UNIQUE REFERENCES message(id) ON DELETE SET NULL,
          fileName TEXT NOT NULL UNIQUE,
          fileSize INTEGER NOT NULL CHECK (fileSize >= 0),
          messageIdHeader TEXT NOT NULL,
          inReplyTo TEXT,
          referencesHeader TEXT,
          subject TEXT,
          fromAddresses TEXT,
          toAddresses TEXT,
          ccAddresses TEXT,
          bccAddresses TEXT,
          sentDate INTEGER NOT NULL,
          sentAt INTEGER NOT NULL,
          keptReason TEXT CHECK (keptReason IN ('refused', 'failed', 'sentMailboxGone')),
          serverAnswer TEXT,
          keptAt INTEGER,
          CHECK (keptReason IS NOT NULL OR (serverAnswer IS NULL AND keptAt IS NULL))
        );
        CREATE INDEX sentCopy_account ON sentCopy(accountId);
        CREATE TRIGGER sentCopy_messageGone AFTER UPDATE OF messageId ON sentCopy
        WHEN NEW.messageId IS NULL AND OLD.messageId IS NOT NULL
        BEGIN
          UPDATE sentCopy SET keptReason = 'sentMailboxGone' WHERE id = NEW.id;
        END;
        """)
    if let sequence {
      try db.execute(
        sql: """
          INSERT INTO sqlite_sequence (name, seq) SELECT 'pendingOperation', 0
          WHERE NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'pendingOperation')
          """)
      try db.execute(
        sql: "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'pendingOperation'",
        arguments: [sequence])
    }
  }

  /// The Trash the user chose for an account whose server marks no mailbox as Trash (0020):
  /// `account.trashMailboxId`, one of the account's mailboxes or `NULL`. Forgotten (`NULL`)
  /// when that mailbox's row is deleted (the mailbox is gone from the server, or the account).
  private static func v6(_ db: Database) throws {
    try db.execute(
      sql: """
        ALTER TABLE account ADD COLUMN trashMailboxId INTEGER
          REFERENCES mailbox(id) ON DELETE SET NULL;
        """)
  }

  /// A message of a move's target that the sending side keeps from being stored as a row of its
  /// own while the move is resolved (a proven copy whose source is still to be removed, or a
  /// match held back until the source decides): `pendingOperation.heldUid` with the target's
  /// validity it belongs to (`heldUidValidity`), both set or both `NULL`. When the move is
  /// dropped, the store asks for that message to be fetched again, so that it is shown.
  ///
  /// Moves a v4 build left under way are filled in from the sending side's progress, which
  /// already named that message: the new UID of a `copied` move, or else the `heldUID`, at
  /// `targetValidity`. A progress that cannot be read, or names none, holds nothing.
  private static func v5(_ db: Database) throws {
    try db.execute(
      sql: """
        ALTER TABLE pendingOperation ADD COLUMN heldUid INTEGER
          CHECK (heldUid BETWEEN 1 AND 4294967295);
        ALTER TABLE pendingOperation ADD COLUMN heldUidValidity INTEGER
          CHECK ((heldUid IS NULL) = (heldUidValidity IS NULL)
            AND (heldUidValidity IS NULL OR heldUidValidity BETWEEN 0 AND 4294967295));

        CREATE TEMPORARY TABLE heldByProgress AS
          SELECT id,
            CASE json_extract(progress, '$.step')
              WHEN 'copied' THEN json_extract(progress, '$.newUID')
              ELSE json_extract(progress, '$.heldUID')
            END AS uid,
            json_extract(progress, '$.targetValidity') AS validity
          FROM pendingOperation
          WHERE kind = 'move' AND CASE WHEN json_valid(progress) THEN 1 ELSE 0 END;
        UPDATE pendingOperation
          SET heldUid = (SELECT uid FROM heldByProgress WHERE heldByProgress.id = pendingOperation.id),
            heldUidValidity = (
              SELECT validity FROM heldByProgress WHERE heldByProgress.id = pendingOperation.id)
          WHERE id IN (
            SELECT id FROM heldByProgress
            WHERE typeof(uid) = 'integer' AND uid BETWEEN 1 AND 4294967295
              AND typeof(validity) = 'integer' AND validity BETWEEN 0 AND 4294967295);
        DROP TABLE heldByProgress;
        """)
  }

  /// The user's actions on messages, applied locally at once and queued for the server (0020).
  ///
  /// `message` is rebuilt (SQLite cannot drop its `NOT NULL` from `uid` in place), in one pass
  /// inside the migration's transaction; its indexes and the body triggers are recreated as v1
  /// and v2 wrote them, and the trigger on `mailbox` that names it is dropped and recreated so
  /// that the rename cannot fail on it. Changes to `message`:
  /// - `uid` may be `NULL`: a message the user moved has no UID in its new mailbox until one
  ///   is proven. Several such rows may share a mailbox (`UNIQUE` lets `NULL`s repeat).
  /// - `uidValidity`: the mailbox validity the UID was reported for; set exactly when `uid`
  ///   is. Existing rows take their mailbox's. Rows of a mailbox that has none (never
  ///   synchronised; a sync deletes them on its first pass anyway) are deleted first, so their
  ///   body files are listed for deletion.
  /// - `isRemoved`: 1 while the user's removal for good waits to be sent; the row is hidden
  ///   from lists and counts, and kept so that a refused removal can be undone.
  /// - `id` keeps its values and its `AUTOINCREMENT` high-water mark, so an identifier is still
  ///   never reused (body files are named by it).
  ///
  /// New tables:
  /// - `pendingOperation`: the queue, per account in `id` order. Each row records what it
  ///   changed: `mailboxId`, `uid` and `uidValidity` (where the message was when the action
  ///   was taken; `uid` `NULL` when it had no UID there yet), and for a flag action the column
  ///   (`flag`), the value set (`value`) and the value before (`previousValue`). `kind` is
  ///   `flag`, `move` (to `targetMailboxId`) or `remove`. `revision` grows with each action
  ///   merged into the row; `progress` is the sending side's own record of the steps taken.
  ///   At most one flag row per message and column. Its message and mailboxes cannot be deleted
  ///   while it exists (`RESTRICT`): every path that deletes them drops it first and reports.
  /// - `undoneAction`: the user's actions that were undone, for the report, with what the
  ///   user needs to recognise the message after its row is gone. No foreign key to `message`.
  /// - `refetchRequest`: messages whose server state must be fetched again, ignoring the
  ///   unchanged-mailbox shortcut and the new-mail floor: one UID (with its validity), or with
  ///   `uid` 0 every message of the mailbox.
  private static func v4(_ db: Database) throws {
    let sequence = try Int64.fetchOne(
      db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'message'")
    try db.execute(
      sql: """
        DELETE FROM message
        WHERE mailboxId IN (SELECT id FROM mailbox WHERE uidValidity IS NULL);

        DROP TRIGGER mailbox_bodies_deleted;

        CREATE TABLE message_v4 (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
          uid INTEGER CHECK (uid BETWEEN 1 AND 4294967295),
          uidValidity INTEGER CHECK (uidValidity BETWEEN 0 AND 4294967295),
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
          bodySize INTEGER,
          bodyDownloadedAt INTEGER,
          bodyOpenedAt INTEGER,
          bodyFailure TEXT,
          bodyAttempts INTEGER NOT NULL DEFAULT 0,
          bodyRetryAfter INTEGER,
          bodyNoByteFailures INTEGER NOT NULL DEFAULT 0,
          bodyRefused INTEGER NOT NULL DEFAULT 0,
          isRemoved BOOLEAN NOT NULL DEFAULT 0,
          CHECK ((uid IS NULL) = (uidValidity IS NULL)),
          UNIQUE (mailboxId, uid)
        );

        INSERT INTO message_v4 (id, mailboxId, uid, uidValidity, messageIdHeader, inReplyTo,
          referencesHeader, subject, fromAddresses, toAddresses, ccAddresses, bccAddresses,
          replyToAddresses, sentDate, receivedDate, size, isSeen, isAnswered, isFlagged,
          isDeleted, isDraft, keywords, bodyStructure, bodyState, bodySize, bodyDownloadedAt,
          bodyOpenedAt, bodyFailure, bodyAttempts, bodyRetryAfter, bodyNoByteFailures,
          bodyRefused)
        SELECT message.id, message.mailboxId, message.uid, mailbox.uidValidity,
          message.messageIdHeader, message.inReplyTo, message.referencesHeader, message.subject,
          message.fromAddresses, message.toAddresses, message.ccAddresses, message.bccAddresses,
          message.replyToAddresses, message.sentDate, message.receivedDate, message.size,
          message.isSeen, message.isAnswered, message.isFlagged, message.isDeleted,
          message.isDraft, message.keywords, message.bodyStructure, message.bodyState,
          message.bodySize, message.bodyDownloadedAt, message.bodyOpenedAt, message.bodyFailure,
          message.bodyAttempts, message.bodyRetryAfter, message.bodyNoByteFailures,
          message.bodyRefused
        FROM message JOIN mailbox ON mailbox.id = message.mailboxId;

        DROP TABLE message;
        ALTER TABLE message_v4 RENAME TO message;

        CREATE INDEX message_mailbox_date ON message(mailboxId, receivedDate);
        CREATE INDEX message_mailbox_unread ON message(mailboxId) WHERE isSeen = 0;
        CREATE INDEX message_body_wanted ON message(receivedDate)
          WHERE bodyState = 'notDownloaded' AND bodyFailure IS NULL;
        CREATE INDEX message_body_stored ON message(mailboxId, receivedDate)
          WHERE bodyState = 'downloaded';
        -- The few rows hidden by a pending removal, so that a mailbox's counts stay covered by
        -- the indexes above: all rows minus these.
        CREATE INDEX message_removed ON message(mailboxId) WHERE isRemoved = 1;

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

        CREATE TRIGGER mailbox_bodies_deleted BEFORE DELETE ON mailbox
          BEGIN
            INSERT INTO bodyGarbage (accountId, messageId)
            SELECT old.accountId, id FROM message
            WHERE mailboxId = old.id AND bodyState = 'downloaded';
          END;

        CREATE TABLE pendingOperation (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE RESTRICT,
          kind TEXT NOT NULL CHECK (kind IN ('flag', 'move', 'remove')),
          mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE RESTRICT,
          uid INTEGER CHECK (uid BETWEEN 1 AND 4294967295),
          uidValidity INTEGER CHECK (uidValidity BETWEEN 0 AND 4294967295),
          flag TEXT CHECK (flag IN ('isSeen', 'isAnswered', 'isFlagged', 'isDraft')),
          value BOOLEAN,
          previousValue BOOLEAN,
          targetMailboxId INTEGER REFERENCES mailbox(id) ON DELETE RESTRICT,
          revision INTEGER NOT NULL DEFAULT 0,
          progress TEXT,
          CHECK ((uid IS NULL) = (uidValidity IS NULL)),
          CHECK ((kind = 'flag')
            = (flag IS NOT NULL AND value IS NOT NULL AND previousValue IS NOT NULL)),
          CHECK ((kind = 'move') = (targetMailboxId IS NOT NULL))
        );
        CREATE INDEX pendingOperation_account ON pendingOperation(accountId);
        CREATE INDEX pendingOperation_message ON pendingOperation(messageId);
        CREATE INDEX pendingOperation_mailbox ON pendingOperation(mailboxId, uid);
        CREATE INDEX pendingOperation_target ON pendingOperation(targetMailboxId);
        CREATE UNIQUE INDEX pendingOperation_flag ON pendingOperation(messageId, flag)
          WHERE kind = 'flag';

        CREATE TABLE undoneAction (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
          operationId INTEGER NOT NULL,
          droppedOperationId INTEGER NOT NULL,
          messageId INTEGER NOT NULL,
          kind TEXT NOT NULL,
          flag TEXT,
          value BOOLEAN,
          targetPath TEXT,
          reason TEXT NOT NULL,
          mailboxPath TEXT NOT NULL,
          subject TEXT,
          fromAddresses TEXT,
          receivedDate INTEGER NOT NULL
        );
        CREATE INDEX undoneAction_account ON undoneAction(accountId);

        CREATE TABLE refetchRequest (
          mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
          uid INTEGER NOT NULL CHECK (uid BETWEEN 0 AND 4294967295),
          uidValidity INTEGER,
          CHECK ((uid = 0) = (uidValidity IS NULL)),
          PRIMARY KEY (mailboxId, uid)
        ) WITHOUT ROWID;
        """)
    if let sequence {
      try db.execute(
        sql: """
          INSERT INTO sqlite_sequence (name, seq) SELECT 'message', 0
          WHERE NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'message')
          """)
      try db.execute(
        sql: "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'message'",
        arguments: [sequence])
    }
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
