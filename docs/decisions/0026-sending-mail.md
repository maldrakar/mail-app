# 0026. Sending mail: outbox, outcome, Sent copy, identity

- Status: Proposed
- Date: 2026-12-06

## Context

Stage 3 sends mail from the app and the command-line client. Changes to existing mail already go local first through a durable queue (0020), but an outgoing message has no message on the server and no row in the store, so it does not fit that queue as it stands. A sent message reaches other people: a duplicate cannot be undone and a loss may go unnoticed. SMTP has no way to ask whether a message was accepted, so an answer lost after the message's end leaves the outcome unknown (0025). Some providers file a copy in Sent themselves; others leave it to the client. Accounts already store an outgoing server, with one secret per account (0012). This record states rules; the mechanisms belong to the stage plan.

## Decision

- Local first. Pressing Send writes the finished message (every header fixed, Message-ID and Date included) and its envelope to the store, in a durable outbox per account, in one transaction; the compose window closes at once, offline too. The syncing process (0024) sends the outbox in order, as soon as it can and before each pass; the outbox survives being offline, quitting and crashes. Every attempt sends the same bytes.
- "Sent" means the server accepted the message for every recipient: a 2xx answer to the end of data. Only then does the message leave the outbox.
- A recipient refused before the data aborts the attempt, so nothing is sent to anyone: permanently refused, the message returns to the user as a draft naming the refused addresses; temporarily refused, it is retried.
- Failures before the end of data are proven unsent and retried with sync's usual backoff when they may pass (4xx, network, timeout); a rejected password waits for the user; a permanent refusal (5xx, too large, an extension missing) returns the message to the user as a draft with the reason. A message is never dropped from the outbox without the user.
- Never sent twice silently. Progress is saved before the end of data is written; a failure after that point, or a crash with that mark set, leaves the message "may have been sent". It is never resent automatically: the user chooses Send again or Mark as sent. Where the provider files sent mail itself, a copy with the message's Message-ID found in Sent is shown as evidence, not acted on.
- Sent copy. After acceptance, a copy goes to the account's Sent mailbox (the one the server marks Sent), unless the provider files one itself: Gmail, Microsoft and Fastmail by default, overridable per account. Our copy is local first: it appears in Sent at once and is appended through the 0020 queue (a duplicate is acceptable, a loss is not). The Sent copy keeps the Bcc header; the transmitted message never has it. Where no mailbox is marked Sent, the user chooses one once (a setting) or turns copies off; until then the copy waits locally. A copy that fails is reported and retried; it never causes a resend.
- Identity: one sender per account, its address and display name in From and in the envelope. A reply or forward is sent from the account that holds the original; a new message from the selected account. Aliases are out of scope.
- Headers we generate: Message-ID `<random 128-bit value @ the From address's domain>`; Date when Send is pressed, in UTC; In-Reply-To and References from the original (RFC 5322 3.6.4); MIME headers. No User-Agent, X-Mailer or other header naming the app, its version, the device or the host. Bcc recipients are in the envelope only.
- Outgoing credentials. The account's secret serves both servers by default. Where the outgoing server needs a different username or password, it is stored as a second Keychain item of the account, under every rule of 0012.
- Provider interface, in terms that are not SMTP's: submit a message (a file of bytes, a sender and recipients), answering accepted, refused with the reason per recipient, not sent (temporary, needs the user, or permanent), or may have been accepted; add a message to a mailbox, with flags; and whether this account's provider files sent mail itself.
- Size: when the server's limit is known, a message over it is refused at Send with the limit named, before it enters the outbox.
- The command-line client gains `send` (headers by flags, the body from standard input or a file, attachments by path), `send --raw` (a whole RFC 5322 message from standard input), `reply [--all]`, `forward`, and `outbox` (list, send again, mark as sent, discard), all with `--json`; like other actions they record first and send at once when no other process is syncing.

## Consequences

- Sending is instant and offline-safe, and a lost answer costs the user one decision instead of a duplicate or a loss.
- A schema change: an outbox, separate from the 0020 queue, with the same durability and ordering rules, and a saved step per attempt; tests for a crash at every step and a lost answer at every step.
- UTC dates hide the time zone; recipients' clients show local times anyway.
- The provider list that files Sent copies is from reports, not checks (evaluation, "Not verified"); a wrong entry means a missing or a doubled Sent copy, never a lost message, and the setting corrects it.
- Open: real providers' Sent behaviour; whether iCloud and others refuse a From that differs from the account address.

## Revisit when

A backend arrives whose sending model differs (Graph and JMAP file the copy and can be asked about a submission), users ask for aliases, or users report duplicates or lost messages.
