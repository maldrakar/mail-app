# 0005. Provider abstraction, IMAP/SMTP first

- Status: Proposed
- Date: 2026-11-30

## Context

The app must work with any mailbox: generic IMAP/SMTP, Gmail, Microsoft, iCloud, Yahoo, Fastmail, Yandex, Mail.ru. Some providers have better native APIs, and some accounts cannot use IMAP at all.

## Decision

- The sync core talks to mailboxes through a provider interface from day one, so other backends can be added without reworking sync or storage.
- First backend: IMAP + SMTP, which covers every listed provider. Authentication: OAuth2 (XOAUTH2) for Google, Microsoft, Yandex and Fastmail; app passwords for iCloud, Mail.ru, and as a fallback for Yahoo.
- Later backends, each only when justified by real need: Microsoft Graph (many Microsoft 365 tenants disable IMAP/SMTP AUTH), JMAP (Fastmail), Gmail API.

## Consequences

- Google: restricted Gmail scopes require verification beyond 100 users (verified domain, privacy policy, demo video). The owner will go through it. See 0001 for why the paid CASA assessment probably does not apply.
- Google's iOS OAuth client type has no client secret and uses PKCE, which suits an app with no server.
- Client IDs belong to this project's registrations; forks must register their own.
- Microsoft: app registration is free, but publisher verification needs an organisation account. Without it, some work or school tenants will require admin consent before users can sign in.
- The interface must be shaped so that IMAP is not the only model it fits; designing it against one backend risks leaking IMAP concepts. This is accepted as a risk to correct when the second backend arrives.

## Revisit when

A provider users need cannot be served adequately over IMAP/SMTP (most likely Microsoft 365 tenants with IMAP disabled), which triggers adding that provider's backend.
