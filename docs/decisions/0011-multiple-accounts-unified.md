# 0011. Multiple accounts with a unified view

- Status: Accepted
- Date: 2026-11-30

## Context

Many people have more than one mailbox, often at different providers (for example a personal Gmail, a work Microsoft account and an old Yandex address). The owner wants one client that brings them together. Retrofitting several accounts onto a design built for one is expensive, because the assumption spreads into storage, sync and the UI.

## Decision

The app supports several mail accounts of any supported provider (0005) at the same time. It offers a unified inbox and unified groups across all accounts, as well as per-account views.

## Consequences

- The data model and the sync core are multi-account from the first stage: every message, folder and sync state belongs to an account, and nothing may assume a single account.
- Classification and groups work across accounts: one group can collect mail from all of them.
- Sending picks the right identity: replies go out from the account (and address) the message was received on, and the user can choose the sending account when composing.
- Accounts sync independently, so one slow or failing provider must not block the others.

## Revisit when

The owner chooses to.
