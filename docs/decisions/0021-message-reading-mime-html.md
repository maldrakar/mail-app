# 0021. Reading a message: MIME parsing and HTML sanitising

- Status: Accepted
- Date: 2026-12-04

## Context

Bodies are stored as raw RFC 5322 files (0018). To show one, the app must find its text and HTML parts, decode transfer encodings (base64, quoted-printable) and charsets, resolve inline images named by `cid:`, and list attachments. 0009 renders HTML in a locked-down web view and leaves open how HTML is sanitised and with which library. The core already decodes header text and the common single-byte charsets without Apple APIs, inside the IMAP module; nothing parses a body yet, and the command-line client's `show` writes raw bytes only.

## Decision

- Our own MIME parser, in a new portable module of the core (no Apple API, built and tested on Linux), reading the stored file mapped rather than loaded. The charset and header-text decoding move into it from the IMAP module, and the MIME structure type moves to the model.
- It produces a readable message: decoded headers; the body to show (the HTML part of an alternative when there is one, else the text part, with format=flowed); inline parts by Content-ID; attachments with name, type and size, decoded only when opened or saved. Nested messages are shown as attachments that can be opened.
- Malformed input never fails the whole message: limits on nesting depth, number of parts and header size, and anything unreadable is shown as plain text or listed as an attachment. Charsets beyond the built-in tables go through an interface with an Apple implementation now and a Linux one with the Linux stage.
- HTML is sanitised with SwiftSoup (MIT, pure Swift, built and tested on Linux by its authors) and an allow-list of our own: a fixed set of tags and attributes, styles kept but stripped of anything that loads, links only to http, https and mailto, images from `cid:` and `data:`. The sanitiser lives in the same portable module; the web view of 0009 stays Apple-only UI code. SwiftSoup is pinned to a version and upgraded deliberately, like the IMAP library (0016).
- The sanitiser takes the remote-image choice of 0009 as input. Off (the default, and for every sender not opted in): remote image addresses are removed and their places marked, so the UI can say images were blocked. On for this sender: images from http and https addresses are kept, and nothing else that loads; the web view then allows remote images for that message only, as 0009's opt-in requires, and still blocks every other remote load.
- The command-line client gains the same reading: the text of a message, its sanitised HTML (remote images removed unless asked for), and listing, opening and saving attachments.

## Consequences

- Linux and the command-line client read mail exactly as the app does, and every rule is unit-tested in the fast check.
- We write and maintain a MIME parser; real mail is messy, so it needs a corpus of odd messages in its tests.
- Sanitising is the second line of defence: scripts are off and remote loads blocked by 0009 whatever the sanitiser misses, so a difference between SwiftSoup's parsing and WebKit's cannot run code, and cannot leak the IP address while remote images are off for that sender. Once the user allows them for a sender, that sender learns the address by design (0009).
- Where there is no web view (the command-line client, and later Linux), the sanitiser is the only layer: it removes remote images unless asked for, and nothing catches what it misses.
- Open: SwiftSoup's speed on very large newsletters is unmeasured in this project, and its own Linux CI runs Swift 6.0 and 6.1, not 6.2.
- Open: which multi-byte charsets (Japanese, Chinese, Korean) Foundation decodes on Linux.
- Rejected: MimeFoundation (MIT, a port of MimeKit) for now: young, one contributor, no tagged release, no Linux CI. Worth another look for S/MIME. DOMPurify needs JavaScript, which 0009 turns off, and does not run on Linux.

## Revisit when

The parser costs more to maintain than a maintained Swift MIME library would, SwiftSoup stalls or proves too slow, or a sanitiser bypass is found.
