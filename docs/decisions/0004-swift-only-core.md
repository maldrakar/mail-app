# 0004. Swift-only core

- Status: Proposed
- Date: 2026-11-30

## Context

All target platforms are Apple platforms (0002) and there is no web version. The core (mail protocols, sync, local store, classification) must be shared by four apps.

## Decision

Write everything in Swift: one shared Swift package holds the core (protocols, sync, store, classification), and each platform has a thin SwiftUI app on top of it.

## Alternatives considered

Rust core exposed to Swift through UniFFI. Rust has mature mail crates (async-imap; Stalwart's mail-parser, mail-builder and jmap-client). Its main advantage was that the same core could run in a future web build, which is now out of scope. Its costs are FFI complexity, a second toolchain and harder debugging across the language boundary.

## Consequences

- One language and toolchain; simpler builds, debugging and contribution.
- Main risk: Swift mail libraries are young.
  - apple/swift-nio-imap: version 0.x, an IMAP parser/encoder plus channel handlers rather than a full client; Apache-2.0; requires iOS 18 / macOS 15.
  - Cocoanetics/SwiftMail: BSD-2, a higher-level IMAP/SMTP client built on swift-nio-imap, with gaps: partial QRESYNC, no SORT, COMPRESS or Gmail extensions, no tagged releases.
  - We should expect to fill gaps ourselves, and possibly to own the client layer on top of swift-nio-imap.
- Which of these libraries to use, if any, is decided during stage 1, not here.

## Revisit when

Stage 1 shows that the Swift IMAP stack cannot sync reliably against real servers.
