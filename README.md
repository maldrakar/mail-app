# mail-app

A free, open-source email client for macOS, iOS, iPadOS and watchOS.

Next to the graphical apps there is a command-line client for macOS, built on the same core and usable from scripts. A Linux version of the command-line client is planned, not yet available.

The working name is `mail-app`; it may change.

## Status

Stages 1 to 3 are done: the sync core exists, with a command-line client that syncs IMAP accounts, downloads message bodies and checks its local copy against the server; the command-line client and an early macOS app read mail and act on it (mark read or unread, flag, move, delete), and the changes are sent to the server; both write and send mail (new messages, replies and forwards, in plain text with attachments). See [ROADMAP.md](ROADMAP.md) for the stages.

## Command-line client

Early: it adds IMAP accounts, syncs them into a local store (headers of every message, and the bodies of the last 90 days by default), lists mailboxes and messages, shows a message as text (fetching it when it is not stored), saves its attachments, marks messages read or unread and flagged or unflagged, moves and deletes them (on the server too), and checks that the local copy matches the server. It also writes and sends plain-text messages, replies and forwards with attachments through each account's outgoing server, keeping what cannot be sent yet in an outbox. It runs on macOS; passwords are kept in the macOS login keychain only.

Gmail currently needs an [app password](https://myaccount.google.com/apppasswords) (2-Step Verification must be on); signing in with your Google account comes in a later stage. iCloud, Yandex, Mail.ru and Fastmail also need app passwords.

```sh
swift build -c release
BIN=$(swift build -c release --show-bin-path)/mail-app

$BIN account add --email you@gmail.com   # asks for the app password without echoing it
$BIN sync                                # one pass over every account; --watch keeps going
$BIN mailboxes                           # mailboxes with roles and message counts
$BIN messages --limit 20                 # the unified inbox, newest first, with each message's ID
$BIN show 1234                           # a message as text (headers, text, attachments), by its ID
$BIN show 1234 --raw | less              # its raw content (RFC 5322), as the server sent it
$BIN attachment save 1234 --all          # save its attachments into the current directory
$BIN mark --read 1234                    # mark it read, here and on the server
$BIN move --role archive 1234            # move it to its account's archive
$BIN delete 1234                         # move it to its account's Trash
$BIN sync --bodies                       # one pass, then wait until the bodies are downloaded
$BIN account set-retention you@gmail.com 30   # keep bodies of the last 30 days (or: all)
$BIN verify --deep                       # does every mailbox match the server right now?
```

Every command takes `--help`, `--json` (machine-readable output) and `--data-dir`. The commands, JSON shapes and exit statuses are described in [docs/cli.md](docs/cli.md).

Things to know:

- After each new build, macOS asks whether `mail-app` may use its Keychain items (a local build has no stable signature); choose **Always Allow**. Over SSH the Keychain cannot ask and refuses access: run the command once in a Terminal on the Mac.
- `--password-stdin` is for pipes and files; typed on a terminal, standard input echoes the password. Leave the flag out to get a prompt that does not echo.
- IMAP servers are reached over TLS (port 993); STARTTLS is not supported yet.
- `sync --watch` and other commands that change the data can't run twice at once on the same data directory; reading commands and `show` work alongside them. `mark`, `move` and `delete` are recorded alongside them too, and a running `sync` sends them.
- Message bodies are stored as files next to the database (in `MailBodies.noindex`, which Spotlight does not index); `status` shows how much disk they use. With Gmail, a message that is in another folder too is also in All Mail, so its body is stored twice.
- `show` writes a message as text made safe for a terminal. `show --raw` (the message as the server sent it) and `show --html` (its sanitised HTML) can include terminal escape sequences, so they refuse to write to a terminal: pipe them to a pager or use `--output FILE`.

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
- [docs/known-limitations.md](docs/known-limitations.md): what the sync core, the command-line client and the macOS app knowingly leave open.
- [docs/performance.md](docs/performance.md): speed measurements of the sync core, and how to repeat them.
- [CLAUDE.md](CLAUDE.md): rules for agent sessions working on this repository.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
