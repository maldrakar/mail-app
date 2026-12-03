# 0016. IMAP client library

- Status: Accepted
- Date: 2026-12-01

## Context

The IMAP provider (0005) needs an IMAP client library. 0004 keeps the core in Swift, names young Swift mail libraries as its main risk and leaves the choice to stage 1. Three candidates were run through the same checklist against a local Dovecot server: apple/swift-nio-imap used directly, Cocoanetics/SwiftMail, and the Rust crate async-imap behind UniFFI. Evidence and numbers are in [docs/plans/stage-1-imap-evaluation.md](https://github.com/maldrakar/mail-app/blob/8acbc1d56514d7addbfef7c161321a9a90caa880/docs/plans/stage-1-imap-evaluation.md) and the pull request.

## Decision

- Build the IMAP provider directly on apple/swift-nio-imap: its codec (NIOIMAPCore) and channel handler (NIOIMAP), with a client layer we own.
- The client layer owns connections, TLS trust, timeouts, cancellation, reconnect, and fetches that stream results.
- Pin an exact swift-nio-imap version and upgrade deliberately, with the integration tests as the regression check.
- Do not depend on SwiftMail or on a Rust core.

## Consequences

- It was the only candidate to pass every checklist item, alone or with small code of ours. It streams 10,000-message fetches (0.56 s, 17 MB peak) and 20 MB bodies (11 MB peak). QRESYNC/VANISHED, AUTHENTICATE (XOAUTH2) and Gmail extensions are already in the codec.
- Apache-2.0 and maintained by Apple, but 0.x and marked "not yet ready for production". API changes between releases are expected; our client layer contains them.
- We write and test the client layer ourselves (the spike covered the checklist in about 150 lines; a production one is much larger). 0004 already expected this.
- swift-nio-imap's new async client (IMAPCommands) is not used yet: it lacks custom TLS trust and timeouts, and a cancelled fetch ends without an error or the final reply.
- swift-nio-imap refuses response lines over 8,192 bytes by default; a 400-recipient ENVELOPE (about 18 KB) failed the spike's whole fetch. The client layer must set `IMAPClientHandler(maximumBufferSize:)` deliberately, and tests must include long ENVELOPE and BODYSTRUCTURE lines (the 10,000-message measurement used short lines only).
- SwiftMail is rejected: no custom trust roots, no way to send raw commands, bodies collected in memory, misleading errors after a silent reconnect, and partial QRESYNC. Minor: one maintainer, and a dependency by revision until it stops pinning swift-nio-imap by revision.
- The Rust option is rejected: it would supersede 0004 and add a second toolchain, a nightly toolchain for older Apple Watch models, and an XCFramework build step. Cancellation does not cross UniFFI, and async-imap ends a truncated fetch without an error. We would still need our own client layer.
- Open: whether NIOSSL or Network.framework (swift-nio-transport-services) carries TLS on iOS and watchOS. Whether watchOS allows direct IMAP connections at all is unverified for every option. For now, 0017 sets SwiftNIO with swift-nio-ssl on all platforms.

## Revisit when

- swift-nio-imap stalls, or breaks its API so often that keeping up costs more than owning a codec.
- Its IMAPCommands client gains custom TLS trust, timeouts and reliable cancellation; then consider moving the client layer onto it.
