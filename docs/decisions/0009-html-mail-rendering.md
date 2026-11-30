# 0009. HTML mail rendering

- Status: Proposed
- Date: 2026-11-30

## Context

Most mail is HTML written by untrusted senders. Rendering it can run scripts, load tracking pixels, leak the reader's IP address and open phishing pages. With no server (0001), remote images cannot be proxied.

## Decision

Render HTML mail in WKWebView, configured as follows:

- JavaScript disabled.
- Non-persistent website data store, so no cookies or storage survive.
- A content rule list that blocks all remote loads; only cid: (inline attachments) and data: URLs load.
- HTML is sanitised before rendering.
- Every link navigation is cancelled in the web view and opened externally, in the user's browser.
- Remote images are off by default, with a per-sender opt-in. The UI must say that loading them reveals the user's IP address to the sender, because no image proxy is possible without a server.

## Consequences

- Strong default privacy and a small attack surface, using the system web engine.
- Some newsletters will look broken until images are allowed.
- Sanitising needs a maintained allow-list; its implementation and any library for it are decided when stage 2 starts.

## Revisit when

A rendering bypass is found that these layers do not stop, or Apple provides a safer built-in way to display untrusted HTML.
