# 0020. Changes made by the user: local first, through a queue

- Status: Proposed
- Date: 2026-12-04

## Context

Stage 2 sends the user's changes to the server: marking read or unread, flagging, moving and deleting; sending follows in stage 3. Today everything is read-only: the provider interface has no write operation, the IMAP client opens mailboxes read-only, and the sync engine makes the store equal to the server, replacing flags and deleting removed messages on every pass. The app must feel instant and work offline (0015), several accounts sync independently (0011), and the command-line client gains every capability the core gains (0014).

## Decision

- Local first. An action changes the store at once and, in the same transaction, adds an operation to a durable queue of pending operations in the database, per account. The syncing process sends the queue to the server in order, as soon as it can and before each pass; the queue survives being offline, quitting and crashes.
- The store shows the server's state with pending operations applied on top. Whenever sync writes what the server says about a message that has pending operations, it applies them again in the same transaction, so a pass never undoes a change not yet sent; a message with a pending move or delete is not brought back into its old mailbox. An operation leaves the queue only once the server has confirmed it.
- Flag changes are sent as additions and removals, not as a whole new set, so other clients' changes to other flags survive; the last change to one flag wins. Operations that cancel out may be merged before sending.
- Delete moves the message to the account's Trash; deleting in Trash, or where no Trash exists, removes it for good after the user confirms. In Gmail, delete is a move to Trash, which takes the message out of every label (to confirm on a real account), never a removal from the current folder, which only drops one label or archives depending on the user's Gmail settings; taking a message out of one label, and archiving, are separate actions.
- Failures: one that may pass keeps the operation and retries with sync's usual backoff; one that needs the user (a rejected password) keeps it and waits. A message or mailbox that no longer exists, or a mailbox reset, drops the operation silently and the store follows the server. A refusal by the server drops it, the next pass restores the server's state, and the failure is reported to the user with the message it concerned.
- The provider interface gains, in terms that are not IMAP's: change the flags and keywords of messages (add and remove), move messages to another mailbox (returning their new identifiers when the backend reports them, otherwise the next sync finds them), and remove messages for good. Each takes the mailbox validity, as reads do.
- The command-line client gains the same actions (mark, move, delete) with the same meaning: they record the operation, and send it at once when no other process is syncing. `status` shows pending and failed operations.

## Consequences

- Actions are instant and work offline; a change can be visible locally for a while before the server has it, and another device sees it only once it is sent.
- Every write path of sync must respect pending operations; this needs careful tests (a pass between action and send, a crash at each step, a mailbox reset).
- A moved message has no identifier in its new mailbox until the server gives one: the store must allow that, which is a schema change.
- On IMAP: a session that writes opens the mailbox read-write; moving without MOVE, and removing for good only the chosen messages, need UIDPLUS; a server with neither keeps such messages marked deleted rather than expunging other clients' deleted mail.
- Open: whether opening a message marks it read (and after how long) is a product setting decided with the UI.

## Revisit when

A backend arrives whose model does not fit these operations (labels in the Gmail API, Microsoft Graph), or users report changes lost or applied twice.
