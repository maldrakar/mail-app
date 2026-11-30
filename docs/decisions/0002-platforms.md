# 0002. Platforms

- Status: Accepted for the platform list; the minimum OS version and build order are Proposed
- Date: 2026-11-30

## Context

The goal is a fast, native client for Apple devices. A web version was considered and dropped: browsers cannot speak IMAP or SMTP, and a web app without a server (which 0001 rules out) could reach only the few providers that offer a browser-usable API, about three of them.

## Decision

Accepted (stated by the owner):

- Platforms are macOS, iOS, iPadOS and watchOS.
- There is no web version.

Proposed (coordinator's recommendation, awaiting the owner's approval):

- Minimum OS version 26 on all four platforms. This gives one set of current SwiftUI and system APIs everywhere, covers the requirements of the candidate mail libraries (see 0004), and makes Apple Foundation Models available as an optional layer (see 0007).
- Build order: macOS first, then iOS and iPadOS, watchOS last.

## Consequences

- One codebase family, all Swift and SwiftUI; no browser or cross-platform UI layer.
- Users who cannot install a version 26 OS are excluded. How many people that leaves out was not measured; it is a judgement that a new app launching later benefits more from current APIs than from reach.
- macOS first means a persistent connection and a large screen are available while the sync core is proven; mobile constraints (background limits, memory) are met later and may force changes to the core.

## Revisit when

- Minimum OS: before stage 7 (iPhone and iPad) if the version 26 floor is shown to exclude a large share of likely users.
- Web: if browsers gain a way to reach IMAP/SMTP without a server, which is not expected.
