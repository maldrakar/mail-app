# 0017. Portable core, command-line client on Linux later

- Status: Accepted
- Date: 2026-12-01

## Context

0002 lists Apple platforms only. 0014 makes the command-line client a first-class app, running on macOS. The owner wants that client to run on Linux eventually. A core that grows on Apple systems alone would gather Apple-only dependencies that are costly to remove later.

## Decision

- The shared core (data model, store, IMAP client and providers, sync engine, and the command-line client's own logic) must build and pass its unit tests on Linux as well as on Apple platforms. CI checks this from stage 1 on.
- Everything that exists only on Apple systems sits behind an interface, with the Apple implementation in Apple-only code: Keychain, the Network.framework transport, iCloud/CloudKit sync, Foundation Models and other on-device ML frameworks, and all UI.
- A Linux command-line client is a later stage of its own. It needs at least a Linux credential backend and packaging; neither is built now.
- Unless separately designed, Linux will not have settings sync through iCloud (0010) or the model-based classification layers (0007). Rule-based classification is expected to work.
- This refines 0002 and does not supersede it: Apple platforms remain the product's primary target, and the graphical apps are Apple-only. 0014 is unchanged until the Linux stage.

## Consequences

- One more CI job, on fast Linux runners. It also gives quick feedback independent of the slow shared macOS queue.
- A discipline cost on every core change: no Apple-only API in the core without an interface.
- The network transport is, for now, SwiftNIO with swift-nio-ssl on all platforms. A Network.framework transport is added behind the same interface when the iOS apps are built. This answers, for now, the transport question 0016 left open.
- Open: which Linux distributions and architectures to support.
- Open: whether the server-backed integration tests also run on Linux.

## Revisit when

Keeping the core portable blocks an Apple-only capability the product needs.
