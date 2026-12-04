# 0020. Changes made by the user: local first, through a queue

- Status: Proposed
- Date: 2026-12-04

## Context

Stage 2 sends the user's changes to the server: marking read or unread, flagging, moving and deleting; sending follows in stage 3. Today everything is read-only: the provider interface has no write operation, the IMAP client opens mailboxes read-only, and the sync engine makes the store equal to the server, replacing flags and deleting removed messages on every pass. A pass also skips a mailbox whose change cursor, next identifier and count are unchanged, and fetches new mail only above the next identifier it stored, so it does not see again a message the store no longer holds. The app must feel instant and work offline (0015), several accounts sync independently (0011), and the command-line client gains every capability the core gains (0014).

## Decision

This record states the rules any implementation must satisfy; the mechanisms that meet them belong to the stage plan and to the code with its tests.

- Local first. An action changes the store at once and, in the same transaction, adds an operation to a durable queue of pending operations in the database, per account. The syncing process sends the queue to the server in order, as soon as it can and before each pass; the queue survives being offline, quitting and crashes. Opening a message in the app marks it read at once (the owner's choice; a delay may become a setting later).
- Operations are keyed by the store's own message id, not by the server's identifier, and each records the local state it changed: the mailbox, the identifier with its mailbox validity, and the previous value of each flag it set.
- The store shows the server's state with pending operations applied on top. Whenever sync writes what the server says about a message that has pending operations, it applies them again in the same transaction, so a pass never undoes a change not yet sent. An operation leaves the queue only once the server has confirmed it.
- Flag changes are sent as additions and removals, not as a whole new set, so other clients' changes to other flags survive. Several actions on one flag of one message merge into the user's last action, which is always sent, even when it matches what the server last reported.
- A moved message keeps its row and body and has no identifier in its new mailbox until one is proven (next rule). An identifier is stored only with the validity it was reported for. Actions on a message whose new identifier is not known yet wait in the queue behind the move. A moved message is never left hidden or shown twice for ever: the target's sync resolves it.
- Proof before removal. A step that removes mail from the server (marking the source deleted and expunging it) is taken only on proof that the message is in the target: the server's own answer naming the new identifiers, or a match that cannot be an older message (an identifier at or above the target's next identifier recorded before sending). A Message-ID match alone is never proof: one mailbox often holds two copies with one Message-ID, and some messages have none; a search may serve as a hint only.
- Lost answers. Every operation can be repeated safely or resumed step by step, its progress saved after each step. After a lost answer to a server-side move, the source decides: each message is either moved or untouched (RFC 6851), so a message still in the source was not moved. When the outcome cannot be proven, the operation is repeated: a duplicate is acceptable, a loss is not.
- Delete moves the message to the account's Trash, the mailbox the server marks as Trash (SPECIAL-USE, today the only source of mailbox roles); deleting in Trash removes it for good after the user confirms. Where no mailbox has that role, delete never quietly becomes removal for good: the app asks the user to pick the account's Trash (a setting) or to confirm removal for good, and the command-line client refuses unless told which.
- Gmail: removing a message from a folder over IMAP drops that label and, from the last folder that shows it, archives it, moves it to Trash or deletes it for ever depending on the user's Gmail setting (ImapSettings.expungeBehavior). So delete is always an explicit move to `[Gmail]/Trash`, which takes the message out of every label (to confirm on a real account). Taking a message out of one label, and archiving, are separate actions.
- Failures: one that may pass keeps the operation and retries with sync's usual backoff; one that needs the user (a rejected password) keeps it and waits. Every other failure drops the operation, and dropping never relies on the next pass: in the same transaction it undoes the operation's local effect from what the operation recorded, and marks the messages concerned for a targeted re-fetch that ignores the unchanged-mailbox shortcut and the new-mail floor. A refused change is restored; a message gone from the server, or whose source mailbox is gone or reset, loses its row (a reset's full re-fetch brings it back if it still exists); a move whose target is gone goes back to its source.
- Dropping an operation drops every later queued operation on the same message with it: they are undone newest first, in the same transaction, and reported together.
- Every user action that is undone is reported to the user with the message it concerned, whatever the cause: a refusal, a message or mailbox gone, or a mailbox reset.
- The provider interface gains, in terms that are not IMAP's: change the flags and keywords of messages (add and remove), move messages to another mailbox (returning their new identifiers when the backend reports them), and remove messages for good. Each takes the mailbox validity, as reads do.
- The command-line client gains the same actions (mark, move, delete) with the same meaning: they record the operation, and send it at once when no other process is syncing. `status` shows pending and failed operations.

## Consequences

- Actions are instant and work offline; a change can be visible locally for a while before the server has it, and another device sees it only once it is sent. After a lost answer a message may be copied twice; it is never lost.
- Every write path of sync must respect pending operations, and every way of dropping one must restore the store; this needs careful tests (a pass between action and send, a crash after each step, a lost answer, two copies with one Message-ID, a refusal, a chain of operations on one message, a message deleted elsewhere, a mailbox gone or reset).
- The store must allow a message without an identifier in its mailbox, and keep what each operation changed: a schema change.
- On IMAP: a session that writes opens the mailbox read-write; moving without MOVE, and removing for good only the chosen messages, need UIDPLUS; a server with neither keeps such messages marked deleted rather than expunging other clients' deleted mail.
- Open: whether the command-line client's `show` marks a message read is decided with that command (the app marks read on opening).

## Revisit when

A backend arrives whose model does not fit these operations (labels in the Gmail API, Microsoft Graph), or users report changes lost or applied twice.
