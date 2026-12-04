# 0020. Changes made by the user: local first, through a queue

- Status: Accepted
- Date: 2026-12-04

## Context

Stage 2 sends the user's changes to the server: marking read or unread, flagging, moving and deleting; sending follows in stage 3. Today everything is read-only: the provider interface has no write operation, the IMAP client opens mailboxes read-only, and the sync engine makes the store equal to the server, replacing flags and deleting removed messages on every pass. A pass also skips a mailbox whose change cursor, next identifier and count are unchanged, and fetches new mail only above the next identifier it stored, so it does not see again a message the store no longer holds. The app must feel instant and work offline (0015), several accounts sync independently (0011), and the command-line client gains every capability the core gains (0014).

## Decision

- Local first. An action changes the store at once and, in the same transaction, adds an operation to a durable queue of pending operations in the database, per account. The syncing process sends the queue to the server in order, as soon as it can and before each pass; the queue survives being offline, quitting and crashes. Opening a message marks it read at once (the owner's choice; a delay may become a setting later).
- Operations are keyed by the store's own message id, not by the server's identifier, and each records the local state it changed: the mailbox, the identifier with its mailbox validity, and the previous value of each flag it set.
- The store shows the server's state with pending operations applied on top. Whenever sync writes what the server says about a message that has pending operations, it applies them again in the same transaction, so a pass never undoes a change not yet sent. An operation leaves the queue only once the server has confirmed it.
- Flag changes are sent as additions and removals, not as a whole new set, so other clients' changes to other flags survive. Several actions on one flag of one message merge into the user's last action, which is always sent, even when it matches what the server last reported: read then unread offline still sends "unread", because another client may have marked it read meanwhile.
- A moved message keeps its row and body and has no identifier in its new mailbox until the server gives one (the move's answer, or a search of the target by Message-ID). That identifier is stored only with the validity it was reported for; if that is not the target's stored validity, the target's next sync finds the message instead. Actions on a message whose new identifier is not known yet wait in the queue behind the move.
- Every operation can be repeated safely or resumed step by step, its progress saved after each step. A move without MOVE is COPY, then marking the copied messages deleted, then UID EXPUNGE of those messages only; the identifiers COPY returned are saved before the next step, so a restart continues instead of copying twice. An operation whose answer was lost (connection dropped after sending) is checked before it is sent again: a move counts as done when the target holds the message, found by Message-ID.
- Delete moves the message to the account's Trash, the mailbox the server marks as Trash (SPECIAL-USE, today the only source of mailbox roles); deleting in Trash removes it for good after the user confirms. Where no mailbox has that role, delete never quietly becomes removal for good: the app asks the user to pick the account's Trash (a setting) or to confirm removal for good, and the command-line client refuses unless told which.
- Gmail: removing a message from a folder over IMAP (marking it deleted and expunging) drops that label and, from the last folder that shows it, archives it, moves it to Trash or deletes it for ever depending on the user's Gmail setting (ImapSettings.expungeBehavior: archive, trash, deleteForever). So delete is always an explicit move to `[Gmail]/Trash`, which means the same whatever that setting says and takes the message out of every label (to confirm on a real account). Taking a message out of one label, and archiving, are separate actions.
- Failures: one that may pass keeps the operation and retries with sync's usual backoff; one that needs the user (a rejected password) keeps it and waits. Every other failure drops the operation, and dropping never relies on the next pass: in the same transaction it undoes the operation's local effect from what the operation recorded, and marks the messages concerned for a targeted re-fetch of their headers and flags that ignores the unchanged-mailbox shortcut and the new-mail floor.
  - Refused by the server: the row, its mailbox, identifier and flags are restored and re-fetched, and the failure is reported to the user with the message it concerned.
  - Message gone from the server (another client deleted it): its row, or the placeholder of a move, is removed; a moved message that did reach the target is found there by the target's sync.
  - Target mailbox gone: a moved message goes back to its source and is re-fetched there. Source mailbox gone, or reset (new validity): the row is removed, and the reset's full re-fetch brings the message back if it still exists.
- The provider interface gains, in terms that are not IMAP's: change the flags and keywords of messages (add and remove), move messages to another mailbox (returning their new identifiers when the backend reports them), find messages by Message-ID, and remove messages for good. Each takes the mailbox validity, as reads do.
- The command-line client gains the same actions (mark, move, delete) with the same meaning: they record the operation, and send it at once when no other process is syncing. `status` shows pending and failed operations.

## Consequences

- Actions are instant and work offline; a change can be visible locally for a while before the server has it, and another device sees it only once it is sent.
- Every write path of sync must respect pending operations, and every way of dropping one must restore the store; this needs careful tests (a pass between action and send, a crash after each step, a lost answer, a refusal, a message deleted elsewhere, a mailbox reset).
- The store must allow a message without an identifier in its mailbox, and keep what each operation changed: a schema change.
- On IMAP: a session that writes opens the mailbox read-write; moving without MOVE, and removing for good only the chosen messages, need UIDPLUS; a server with neither keeps such messages marked deleted rather than expunging other clients' deleted mail.

## Revisit when

A backend arrives whose model does not fit these operations (labels in the Gmail API, Microsoft Graph), or users report changes lost or applied twice.
