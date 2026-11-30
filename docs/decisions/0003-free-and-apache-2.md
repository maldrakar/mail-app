# 0003. Free for everyone, Apache-2.0

- Status: Accepted
- Date: 2026-11-30

## Context

The owner wants a client anyone can use without paying and anyone can read, build and fork. The app will be distributed through the App Store, which constrains which open-source licences can be used.

## Decision

- All functionality is free for everyone, forever. No subscriptions, no feature tiers, no ads.
- The only paid items may be cosmetics (for example an alternate app icon or themes), sold for a fixed one-time price.
- The project is licensed under Apache License 2.0.
- No GPL or AGPL dependencies, because their terms are incompatible with App Store distribution. Every dependency's licence is checked before it is added.
- Someone who builds the app from source can unlock the cosmetics without paying. That is accepted; cosmetics are a way to support the project, not a protection.

## Consequences

- Some useful libraries are off limits because of their licence, which may mean writing more ourselves.
- Income, if any, is small and voluntary; the no-server design (0001) keeps running costs near zero so this is sustainable.
- Forks may ship their own builds, subject to the Apache-2.0 terms and to registering their own provider client IDs (see 0005).

## Revisit when

Only by the owner's explicit choice. A dependency that is essential and available only under GPL/AGPL is a reason to look for or write an alternative, not to change this record.
