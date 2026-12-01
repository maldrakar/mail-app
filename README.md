# mail-app

A free, open-source email client for macOS, iOS, iPadOS and watchOS.

Next to the graphical apps there is a command-line client for macOS, built on the same core and usable from scripts. A Linux version of the command-line client is planned, not yet available.

The working name is `mail-app`; it may change.

## Status

Stage 1, the sync core, is in progress: there is no user interface and no usable app yet. See [ROADMAP.md](ROADMAP.md) for the stages and what comes next.

## Principles

- **Pure client.** The project runs no server that stores, processes or relays mail or credentials. The app talks only to your mail providers, plus your own iCloud account to sync settings between your devices (never mail content).
- **Native, fast, secure.** The graphical apps are built for Apple platforms only; there is no web version.
- **Any mailbox.** Generic IMAP/SMTP, Gmail, Microsoft, iCloud, Yahoo, Fastmail, Yandex, Mail.ru.
- **Several accounts in one unified inbox.** Combine accounts from different providers in one inbox and one set of groups, or view each account on its own.
- **Smart inbox on device.** Mail is sorted into groups you define (for example "Newsletters", "Finance", "Family"), each with its own display and sorting settings. Classification happens entirely on your device.
- **Free forever.** All functionality is free for everyone. The only thing that may ever cost money is cosmetics (alternate app icons, themes) for a fixed one-time price.

## Where to look

- [ROADMAP.md](ROADMAP.md): the stages, as outcomes, and where the project is now.
- [docs/decisions/](docs/decisions/README.md): architectural decision records, with the reasoning and their status.
- [CLAUDE.md](CLAUDE.md): rules for agent sessions working on this repository.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
