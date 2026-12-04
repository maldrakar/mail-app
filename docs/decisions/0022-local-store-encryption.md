# 0022. Encryption of the local store

- Status: Accepted
- Date: 2026-12-04

## Context

On 2026-12-02 the owner asked whether other programs can read stored message bodies. Today the database and the body files are owner-only by file permissions and nothing more, so any program running as the same user can read them. The command-line client keeps them in `~/Library/Application Support`. 0019 makes the app sandboxed. macOS protects a sandboxed app's container since macOS 14: another app that opens it needs the user's consent, unless it has Full Disk Access or comes from the same team. Credentials are already in the Keychain (0012).

## Decision

- No encryption by the app for now. The store relies on the app sandbox's container protection, the system's disk encryption (FileVault) and owner-only permissions.
- The app and the documentation say plainly what this protects against and what it does not (below); the known limitation stays listed and says the same.
- The store is not excluded from Time Machine backups (the owner's choice): backups hold the mail in clear unless the backup disk is encrypted.
- Body files must not be indexed by Spotlight or other system search: checked, and prevented if needed, in the first app pull request.
- If the owner wants encryption anyway, the order is: body files first (a key in the Keychain, AES-GCM in chunks, through the Apple crypto API or swift-crypto on Linux), the database second (SQLCipher). Neither is built in stage 2.

## Consequences

- Protected: a Mac that is lost or stolen while switched off, with FileVault on; on macOS 14 and later, other apps reading a sandboxed app's container without the user's consent.
- Not protected: programs the user gave Full Disk Access (often the Terminal), anything running as root, the user's own scripts, Time Machine backups (unless the backup disk is encrypted), a Mac with FileVault off, and the command-line client's own directory while it does not share the app's store.
- App encryption would add protection against those programs and against disks and backups read elsewhere, but not against malware that can ask the Keychain while the user clicks Allow, or that reads the app's memory as root.
- Its cost is high. SQLCipher (BSD-3-Clause) is usable from GRDB through Swift Package Manager only by forking GRDB; SQLCipher's own Swift package is a binary for Apple platforms only, so Linux would need the system package (Ubuntu 24.04 has 4.5.6) and a second configuration. Encrypted body files cannot be mapped into memory as they are now, and every reader decrypts.
- Open: whether macOS protects an app group container shared by app and command-line client (0019) as it protects an app's own container.

## Revisit when

The iPhone and iPad apps are built (they choose a file protection class), the Linux command-line client is built (no sandbox there), the owner asks for protection against programs with Full Disk Access, the store moves into a shared app group container (0019), or the app is ever shipped without the sandbox.
