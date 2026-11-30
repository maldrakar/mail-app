# Roadmap

## How to read this

- Stages are outcomes a user (or a test) can observe, not designs.
- No library names, file names or implementation detail belong here. The reasons behind choices live in [docs/decisions/](docs/decisions/README.md).
- This file is rewritten after each iteration. Finished stages collapse to one line.
- If this file contradicts an accepted decision record, the decision record wins.

## Stages

| # | Outcome | Status |
|---|---------|--------|
| 0 | Foundations: decisions accepted; repository, check script and CI in place | done |
| 1 | Sync core: IMAP accounts sync into a local store (multi-account model), proven by automated tests against a local test mail server | next |
| 2 | Read mail on macOS | not started |
| 3 | Compose and send | not started |
| 4 | Smart inbox v1: built-in groups from rule-based signals | not started |
| 5 | Sign-in for Google and Microsoft (OAuth), provider verification | not started |
| 6 | Several accounts in one unified inbox | not started |
| 7 | iPhone and iPad; settings and groups sync between the user's devices | not started |
| 8 | User-defined groups (on-device ML) | not started |
| 9 | Search, notifications polish | not started |
| 10 | Apple Watch | not started |
| 11 | Cosmetic purchases, App Store release | not started |

## Open questions

- Working name is `mail-app`; it may change.
- Apple Developer account and domain: the owner will set these up.
- The order of stages after 3 may change.
