# 0012. Credential storage

- Status: Proposed
- Date: 2026-11-30

## Context

The app holds passwords, app passwords and OAuth tokens for several accounts (0005, 0011). There is no project server to keep them (0001). Users with several devices expect an account added on one device to appear on the others (0010), but credentials are the most sensitive data the app has.

## Decision

- Passwords, app passwords and OAuth tokens are stored only in the system Keychain.
- They are never written to the database, files, logs, or iCloud key-value or CloudKit records.
- They sync between the user's devices through iCloud Keychain (synchronizable Keychain items) when the user has it enabled, so an account added on one device can appear on the others.
- If iCloud Keychain is not enabled, the user signs in to each account on each device.

## Consequences

- Credentials get the system's encryption and access control, and the project never sees them.
- Account settings (synced through 0010) and credentials (synced through iCloud Keychain) can arrive on a device at different times; the app must handle an account whose credentials are not there yet by asking the user to sign in.
- Open: whether OAuth refresh tokens can be shared across devices, or each device must run its own sign-in, depends on the provider and is not verified. Where sharing is not allowed or does not work, that provider's tokens stay device-only.

## Revisit when

A provider's terms or behaviour forbid sharing tokens between devices.
