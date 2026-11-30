# 0007. Layered on-device classification

- Status: Proposed
- Date: 2026-11-30

## Context

The key feature is a smart inbox with user-defined groups (for example "Newsletters", "Finance", "Family"). There is no server (0001), so classification must run on the device, on every supported device, in the owner's languages including Russian.

## Decision

Classify in three layers. Mail content never leaves the device for classification.

1. Rule-based signals, on every device, computed synchronously when a message is fetched: List-Unsubscribe, List-Id, Precedence, Auto-Submitted, sender in contacts, reply history, and provider categories where the provider exposes them.
2. A small multilingual embedding model bundled with the app, plus a light classifier. A user-defined group is a name, a description and a few example messages; messages are matched by similarity and the match improves from the user's corrections.
3. Apple Foundation Models as an optional top layer for low-confidence items, only on devices where it is available.

## Why Foundation Models is not the base layer

- Russian is not a supported language, and the owner writes Russian.
- It needs Apple Intelligence hardware (iPhone 15 Pro or later, Mac with M1 or later).
- Background calls are rate-limited; throughput is roughly one email per second.
- Guardrails cause false refusals in guided generation.
- The model changes with each OS release and cannot be pinned, so results can shift without notice.

## Consequences

- Classification works offline, on all devices, in any language the embedding model covers.
- We must choose, bundle and update an embedding model; its size, licence and speed on older devices and on Apple Watch are not yet measured.
- Quality of layer 2 is unproven until stage 8 (user-defined groups).

## Revisit when

Foundation Models gains Russian support and reliable background execution.
