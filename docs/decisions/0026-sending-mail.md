# 0026. Sending mail: outbox, outcome, Sent copy, identity

- Status: Accepted
- Date: 2026-12-06

## Context

Stage 3 sends mail from the app and the command-line client. Changes to existing mail go local first through a durable queue (0020), but an outgoing message has no message on the server and no row in the store, so it does not fit that queue as it stands. A sent message reaches other people: a duplicate cannot be undone and a loss may go unnoticed. SMTP cannot be asked whether a message was accepted, so an answer lost after the message's end leaves the outcome unknown (0025). Some providers file a copy in Sent themselves; others leave it to the client. Accounts store an outgoing server; the credential store holds one secret per account (its code, not 0012, sets that). This record states rules; the mechanisms belong to the stage plan.

## Decision

- Local first. Send writes the finished message (headers fixed, Message-ID and Date included, its body 7-bit as 0027 requires; only a non-ASCII address makes its headers UTF-8, sent with SMTPUTF8, 0025) and its envelope to a durable outbox per account, in one transaction; the window closes at once, offline too. The syncing process (0024) sends each outbox oldest first, as soon as it can and before each pass; it survives being offline, quitting and crashes. Every attempt sends the same bytes.
- A message in backoff, returned to the user, or waiting for the user's decision does not hold back the account's later messages; a rejected password holds the whole account, since nothing can be sent.
- "Sent" means the server accepted the message for every recipient: a 2xx answer to the end of data. Only then does it leave the outbox.
- A recipient refused before the data aborts the attempt, so nothing is sent to anyone: refused for good, the message returns to the user as a draft naming the address; refused for now (452 too many recipients included), the attempt counts as a temporary failure. A 552 or 5.5.3 (too many recipients) after a recipient was accepted is the server's recipient limit, not a bad address, and counts as 452 does (RFC 5321 4.5.3.1.10). Splitting a message over several transactions is not done in this stage.
- Failures before the end of data are proven unsent. One before any answer from the server (no network, no connection, no TLS, a timeout or a dropped connection with no reply) is being offline: the message waits, retried with sync's backoff for as long as it takes, and is shown waiting with the last error. Temporary refusals the server answered (a 4xx at any step, a recipient refused for now) are retried too, but not for ever: after a bound set in the stage plan, counted on the sync clock and counting only such answers, the message returns to the user as a draft with the last reason. A rejected password waits for the user. A permanent refusal (5xx, too large, an extension missing) returns the message as a draft with the reason. Nothing leaves the outbox without the user knowing.
- Never sent twice silently. Progress is saved before the end of data is written; a failure after that point, or a crash with that mark set, leaves the message "may have been sent". It is never resent automatically: the user chooses Send again or Mark as sent. Where the provider files sent mail, a copy with its Message-ID found in Sent is shown as evidence, not acted on.
- Sent copy. After acceptance, a copy goes to the account's Sent mailbox (the one the server marks Sent), unless the provider files one itself. The default follows the account's provider kind (Gmail, Microsoft and Fastmail file their own); a per-account setting chooses provider files, we append, or no copy. Our copy is local first: it appears in Sent at once and is appended through the 0020 queue. Departing from 0020's drop rule, a copy the server refuses for good is never removed locally: it stays in Sent marked as kept on this device only, is reported, and the user can retry it or let it be. The Sent copy keeps the Bcc header; the transmitted message never has it. Where no mailbox is marked Sent, the user chooses one once (a setting) or turns copies off; until then the copy waits locally. A copy never causes a resend.
- Removing an account whose outbox holds unsent messages is refused unless the user confirms discarding them; a send in progress is finished or cancelled first.
- Identity: one sender per account, its address and display name in From and in the envelope. A reply or forward is sent from the account that holds the original. Aliases are out of scope.
- Headers we generate: Message-ID `<random 128-bit value @ the From address's domain>`; Date when Send is pressed, in UTC; In-Reply-To and References (RFC 5322 3.6.4); MIME headers. No User-Agent, X-Mailer or other header naming the app, its version, the device or the host. Bcc recipients are in the envelope only.
- Outgoing credentials: the account's secret serves both servers by default; a different outgoing username or password is a second Keychain item of the account, under every rule of 0012.
- Provider interface, in terms that are not SMTP's: submit a message (a file of bytes, a sender, recipients), answering accepted, refused per recipient, not sent (temporary, needs the user, permanent) or may have been accepted; check the outgoing server without sending; add a message to a mailbox, with flags; and whether the provider files sent mail itself.
- Size: when the server's limit is known, a message over it is refused at Send with the limit named.
- The command-line client gains `send` (headers by flags, the body from standard input or a file, attachments by path), `reply [--all]`, `forward`, `outbox` (list, send again, mark as sent, discard, retry a Sent copy kept on this device only), `drafts` (list, show, send, discard; a draft's text is not edited there), account settings for the outgoing server, the Sent mailbox and the Sent-copy mode, and a flag for `account remove` to discard unsent mail; all with `--json`, recording first and sending at once when no other process is syncing.

## Consequences

- Sending is instant and offline-safe; a lost answer costs the user one decision instead of a duplicate or a loss. A schema change: an outbox beside the 0020 queue, with a saved step per attempt, tested by a crash and a lost answer at every step.
- UTC dates hide the time zone; recipients' clients show local times anyway.
- The provider defaults for Sent copies come from reports, not checks; a wrong one doubles or omits a Sent copy, never loses a message, and the setting corrects it.
- A message with more recipients than the server takes per transaction comes back naming the limit, or how many recipients were accepted when the server names none.
- Open: real providers' Sent behaviour; whether some refuse a From other than the account address.

## Revisit when

A backend arrives whose sending model differs (Graph and JMAP file the copy and can be asked about a submission), users ask for aliases or many-recipient sends, or users report duplicates or lost messages.
