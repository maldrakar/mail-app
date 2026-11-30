# 0013. Native UI first

- Status: Accepted
- Date: 2026-11-30

## Context

The app needs a user interface on every platform (0002). A custom design system costs time before the app can read or send mail, while the current system design (Liquid Glass) already gives a consistent, accessible look through standard components. The owner has a design system of their own ("westron") that could be used for a later redesign.

## Decision

- The first version of the UI is built as far as possible from native system components in the current system design (Liquid Glass): standard SwiftUI controls, navigation, toolbars, lists and materials, with as little custom styling as possible.
- The project does not ship its own design system in the first version.
- A later redesign on the owner's own design system ("westron") is possible, but it is not planned work and is not a dependency now.

## Consequences

- Fast to build, with a native feel; accessibility and platform conventions come largely for free.
- The UI layer stays thin. Styling (colours, spacing, typography) must not be scattered through screens or mixed into logic, so a later redesign replaces appearance without rewriting behaviour.
- The paid cosmetics of 0003 (themes, alternate icons) must be designed to fit this approach.
- The app looks close to other system apps until a redesign happens.

## Revisit when

The owner starts the redesign.
