# 0025. SMTP client

- Status: Accepted
- Date: 2026-12-06

## Context

Stage 3 sends mail. 0005 makes IMAP and SMTP the first backend; 0016 builds the IMAP client on SwiftNIO with a client layer we own; 0017 keeps the core portable to Linux with SwiftNIO and swift-nio-ssl on every platform. Nothing in the core speaks SMTP yet. Four Swift SMTP libraries and an own client were checked against the same list (licence, platforms, custom trust, timeouts, cancellation, streaming, authentication, extensions, error classes); the evidence is in [docs/plans/stage-3-smtp-evaluation.md](https://github.com/maldrakar/mail-app/blob/d8c25a060d8ebb2ab15a3136b998017abcfe26f5/docs/plans/stage-3-smtp-evaluation.md).

## Decision

- Our own SMTP submission client on SwiftNIO and swift-nio-ssl, in a new portable module of the core, built and tested on Linux. No SMTP library is added.
- The TLS setup, trust roots (the system's or given ones), server-name check and timeout handling are shared with the IMAP client, not copied: one tested implementation for both protocols.
- Connection security: implicit TLS (port 465) and STARTTLS (port 587). With STARTTLS configured, a server that does not offer it, or a failed upgrade, ends the session; nothing is ever sent in clear instead. Bytes received before TLS is up beyond the reply to STARTTLS are discarded, and the capabilities are read again after TLS, the earlier ones thrown away (RFC 3207 4.2). Plaintext only to a loopback address, for tests, as for IMAP.
- Authentication: PLAIN and LOGIN with a password; XOAUTH2 (and OAUTHBEARER where offered) with stage 5's tokens.
- Extensions used when the server offers them: SIZE (declared before any data, so an oversized message is refused before upload), ENHANCEDSTATUSCODES, and SMTPUTF8 only for a message to or from a non-ASCII address, whose headers are UTF-8 (RFC 6532) and so 8-bit; it also declares 8BITMIME where offered. Every other message we compose is 7-bit (0027) and declares neither. A message that needs an extension the server lacks is refused before sending, never altered silently.
- The message is streamed from a file with bounded memory, dot-stuffed and given CRLF line ends on the way; it is never held whole in memory.
- Every wait has a timeout taken from an injected clock (unit tests never wait for wall-clock time); every send can be cancelled.
- Failures are classified, not passed on as text: authentication rejected; temporary (a 4xx answer, or a network failure or timeout with no answer) or permanent (5xx), each with the step it failed at and the enhanced code when there is one; per recipient; and, distinct from all of them, "may have been accepted": any failure after the end-of-data terminator was handed to the network and before the server's answer.
- The EHLO name is the address literal `[127.0.0.1]`, never the machine's host name or its address. This departs on purpose from RFC 5321 4.1.4 (the host name if possible, else the client's own address). It hides only what the client would say: the server still sees the user's IP address and records it in its Received header.

## Consequences

- No new dependency; one client stack for both protocols; Linux, iOS and watchOS get the same code.
- We write and maintain a second protocol client. The protocol is small (Apple's example sends mail in about 340 lines; the spike streamed 30 MB with a 1.4 MB peak), but servers differ, so it needs a scripted-server suite like the IMAP client's (STARTTLS response injection included) and real-server tests (Dovecot's submission service).
- Rejected: swift-smtp (no custom trust, capabilities never read, all errors one text, message held twice), SwiftMail (pins swift-nio-imap by revision, which our exact pin cannot resolve; whole message in memory; its error model is the best reference found), Perfect-SMTP (server-side only, no iOS or watchOS), Kitura Swift-SMTP (not NIO, unmaintained since 2021). SMTPKitten has no licence.
- PIPELINING, CHUNKING and BURL are not used at first; a send is a few round trips.
- Open: whether every provider accepts an address literal in EHLO; STARTTLS in the integration tests (Dovecot there runs without TLS behind a proxy).

## Revisit when

A maintained Swift SMTP library offers custom trust, streaming and classified errors, or a backend arrives that sends without SMTP (Microsoft Graph, JMAP).
