# 0010. Settings sync between devices through the user's iCloud

- Status: Accepted
- Date: 2026-11-30

## Context

There is no project-run server (0001). Without some shared store, user-defined groups, classification corrections, per-sender image opt-ins (0009) and account settings would live separately on each device, and the user would have to set everything up again on every Mac, iPhone and iPad.

## Decision

- App settings and user-defined groups (their definitions, their examples kept as references or small features, and the user's corrections) sync between the user's own devices through the user's private iCloud database (CloudKit).
- This is Apple's service in the user's own account, not a server the project runs, so it does not conflict with 0001.
- Mail content is never put in iCloud: no bodies, attachments, local mail store or search index. Each device syncs mail from the provider itself.
- The app works fully when iCloud is unavailable or the user is signed out, only without cross-device sync.

## Consequences

- A user sets up groups and settings once and sees them on all their devices.
- Network destinations are now the user's mail providers and the user's own iCloud account; still no analytics, telemetry or crash reporting.
- Conflicts between devices editing the same setting or group must be resolved; how is decided when the first synced data is built.
- Open: exactly what a group's "examples" store, so that no message content is uploaded, is to be designed when user-defined groups are built (0007).
- Credentials are covered separately (0012).

## Revisit when

A stage shows that CloudKit cannot carry what groups need without uploading mail content.
