# 0027. Composing: format, replies, attachments, drafts

- Status: Accepted
- Date: 2026-12-06

## Context

Stage 3 lets the user write new messages, reply, reply to all and forward, in the macOS app and the command-line client (0014). The core reads MIME already (0021) but writes none. A message being written must not be lost to a crash or a quit (0015 promises offline depth), and the user may later have several devices (stage 7), where drafts on the server are the usual way to continue on another device, at the price of conflicts between devices. Rich text editing is a large piece of work of its own. This record states rules; the mechanisms belong to the stage plan.

## Decision

- Plain text only. A message is UTF-8 text as format=flowed (RFC 3676, DelSp=no). Its body is always 7-bit: text that is not 7-bit is quoted-printable and attachments base64. Only a message to or from a non-ASCII address has 8-bit bytes, its headers in UTF-8 (RFC 6532), and needs SMTPUTF8 (0025); every other message suits any server. No HTML part, also in replies to HTML mail.
- Every message is built by one portable builder in the core, used by the app and the command-line client alike; it writes the message to a file, attachments encoded as they are read, never the whole message in memory. Header text and file names outside ASCII are encoded (RFC 2047, RFC 2231).
- Reply goes to the original's Reply-To, else its From. Reply to all adds its To and Cc, without the account's own address and without duplicates. Subjects gain one "Re:" or "Fwd:", not a stack.
- The original is quoted as text below an attribution line ("On <date>, <name> wrote:"), one level deeper than it was: a line starts with one ">" per level and a space (">> text", not "> > text": RFC 3676 4.5 counts the ">"). An HTML-only original is quoted from its plain rendering (as `show` makes it). The quote is editable like the rest of the text.
- Forward is inline: a header block of the original (From, Date, Subject, To, Cc), its text, and its attachments attached again. A body or attachment not stored on this device is fetched first; while offline the forward cannot be sent and says why.
- The user can attach files. Type comes from a table of our own (portable), defaulting to application/octet-stream. Attachments are copied into the store with the draft, so moving or deleting the original file later changes nothing.
- Drafts are local: a message being written is saved to the store a few seconds after each change and when its window closes, and survives a crash and a quit. Drafts are per device; nothing is written to the server's Drafts mailbox in this stage. A draft is deleted once its message enters the outbox.
- Drafts that other clients left in the server's Drafts mailbox are shown as any mailbox's messages; "Edit as new" opens one as a local draft and leaves the server's copy alone.
- Composing never sends anything by itself: no read receipts, no delivery requests, no remote content fetched for quoting.
- Out of scope for this stage: rich text and HTML composition, signatures, several identities or aliases per account, undo send, scheduled send, S/MIME and PGP, read receipts, forwarding as an attachment, drafts on the server, sending a whole message given as raw bytes (`send --raw`), splitting a message over several transactions for servers that limit recipients per transaction, and address completion beyond the addresses already in the local store.

## Consequences

- One builder serves both clients and is unit-tested in the fast check on Linux; parsing what it builds with our own parser (0021) is a cheap round-trip test.
- Plain text keeps composing simple and safe, but replies to HTML mail lose the original's layout in the quote.
- A draft started on one device is invisible on another until drafts on the server arrive; with one device per user today this costs little.
- Local drafts live in the store, which is not encrypted by the app (0022).
- Open: the attribution line's language (the app's language is expected; the command-line client has no translations); how long a quoted thread may grow before older levels are cut.

## Revisit when

Users ask for rich text, signatures or aliases, or the iPhone stage makes drafts across devices necessary (then drafts on the server get their own record: last writer wins or a conflict copy).
