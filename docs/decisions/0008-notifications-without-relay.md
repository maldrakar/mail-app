# 0008. Notifications without a push relay

- Status: Accepted
- Date: 2026-11-30

## Context

Instant new-mail notifications on iOS normally need a server that watches the mailbox and sends a push through Apple's service. That server would hold credentials or tokens, which 0001 rules out.

## Decision

- macOS: instant notifications through a persistent IMAP IDLE connection.
- iOS and iPadOS while the app is open: instant notifications through IMAP IDLE.
- iOS and iPadOS in the background: best-effort system background refresh, which fetches new mail and posts local notifications.
- No push relay.

## Consequences

- The app cannot choose how often background refresh runs. The system schedules it, commonly every few tens of minutes to several hours depending on usage and battery, and never after the user force-quits the app or turns Background App Refresh off.
- On iPhone and iPad, notifications for mail that arrives while the app is in the background will often be late. This must be stated plainly to users, not hidden.
- No credentials or tokens ever leave the device for notifications.

## Revisit when

Users ask for timely background notifications strongly enough to justify an optional, stateless, self-hostable relay. That would also require a fresh look at 0001.
