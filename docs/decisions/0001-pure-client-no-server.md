# 0001. Pure client, no project-run server

- Status: Accepted
- Date: 2026-11-30

## Context

The app must be free forever, private and secure. Any server the project runs costs money every month, becomes a target holding other people's mail or credentials, and has to be trusted by users.

## Decision

The project operates no backend. There is no project-run server for mail, credentials, classification or push. The app talks only to the user's mail providers; everything else happens on the device.

## Consequences

- Credentials and mail stay between the device and the provider. There is nothing central to breach or to pay for.
- Features that normally need a server must be built on device or dropped: classification runs locally (see 0007), and there is no push relay (see 0008).
- Probably also the reason Google's paid annual security assessment (CASA) does not apply to us: Google ties CASA to apps that access Gmail data through a third-party server. This exemption is not confirmed on an official Google page, and Google decides per app during verification, so it must be treated as likely, not certain.
- Remote images cannot be proxied, so loading them reveals the user's IP address (see 0009).
- See also 0010: settings sync between the user's devices through the user's own iCloud account, which is not a project-run server.

## Revisit when

A feature users strongly need cannot be delivered without a server, for example instant background notifications on iOS (see 0008). Any such server would have to be optional, stateless and self-hostable, and would need a new record superseding this one.
