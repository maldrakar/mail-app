# 0019. Structure of the macOS app

- Status: Proposed
- Date: 2026-12-04

## Context

Stage 2 brings the first graphical app (0002, 0013). The core is a Swift package that must build and pass its unit tests on Linux (0017), and `scripts/check.sh` must stay fast: lint, build, unit tests. A Mac app also needs what a package cannot give alone: a bundle, an Info.plist, entitlements, assets and signing. Today the command-line client owns a data directory and refuses a second syncing process with a lock on it (0018); a sandboxed app and an unsandboxed command-line client do not see the same directory by default. The owner has no Apple Developer account yet.

## Decision

- A thin Xcode project is checked in, with one macOS app target in its own top-level folder, using Xcode's folders that follow the file system, and the repository's package as a local dependency. It holds only the app's entry point, Info.plist, entitlements and assets. No project generator.
- Everything else lives in the package: a portable view-model target (Observation, no SwiftUI; built and tested on Linux like the core) with screen state, selection, paging and the commands the UI sends to the engine; and an Apple-only UI target (SwiftUI views, the web view of 0009) that compiles to nothing without SwiftUI, as the Keychain target does today.
- `scripts/check.sh` stays as it is in kind: `swift build` and `swift test` compile the views and test the view models on macOS; the new folders join the format lint. CI gains one macOS job that builds the Xcode project without signing. UI tests, if any, run only in CI or on request.
- The app is sandboxed (with hardened runtime) from its first build, with outgoing network connections and files the user picks (saving attachments) as its only exceptions.
- App and command-line client share one store per user, in an app group container named with the owner's team. The "one syncing process" lock of 0018 moves into the core, so both honour it; the process that does not sync still reads, fetches bodies on demand and records actions in the queue of 0020, which the syncing process sends.
- Until the owner has a team: the app runs signed ad hoc ("sign to run locally"), keeps its store in its own container, and the command-line client keeps its own directory; the two sync separate copies.

## Consequences

- Most app logic is covered by the fast check and on Linux; only views and the bundle need Xcode.
- Without an account: no app group, no data protection keychain and no iCloud Keychain (0012's defaults stay unexercised, as for the command-line client), no CloudKit (0010), no notarisation, so no binaries can be handed to others; people build from source.
- Open: ad hoc signatures change with every build, so the Keychain (as for the command-line client today) and perhaps macOS's protection of app containers may ask again after each rebuild; to be seen in the first app pull request.
- Open: since 2025 Apple authorises macOS app groups through provisioning profiles; whether a free personal team is enough, and how an unbundled command-line tool claims the group, is not verified.
- Open: the Observation module on Linux is expected to work (it ships with the toolchain) but has not run in this project's Linux job yet.
- A project file is one more file that can conflict; keeping it to one thin target keeps that rare.

## Revisit when

The owner has a developer account (then the shared store is built), Swift Package Manager can build an app bundle, or the sandbox blocks something the product needs.
