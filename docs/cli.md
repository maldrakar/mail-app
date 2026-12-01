# Command-line client

The command-line client (decision 0014) is a first-class application on the shared core. Its name is the working name `mail-app` (kept in `AppIdentity.name` in `Sources/MailCLI` and in the executable product in `Package.swift`). This page is the reference for its commands, its JSON output and its exit statuses; scripts may rely on what is described here.

## Commands

Every command takes `--help`, `--json` and `--data-dir <path>`, after the command name (`mail-app sync --json`). `mail-app --version` prints the version.

| Command | What it does |
|---|---|
| `account add` | Adds an IMAP account after signing in once to check it. Flags: `--email`, `--name`, `--provider gmail\|icloud\|yandex\|mailru\|fastmail\|imap`, `--host`, `--port`, `--security tls\|starttls\|none`, `--username`, `--password-stdin`. Missing values are asked for on a terminal. The provider is guessed from the address when `--host` is not given. `--security none` is accepted only for `localhost`. |
| `account list` | Lists the accounts. |
| `account remove <account> [--yes]` | Removes the account's local mail, settings and stored password. Asks for confirmation on a terminal; `--yes` is needed otherwise. Nothing changes on the server. |
| `account set-password <account> [--password-stdin]` | Replaces the stored password after checking it. |
| `sync [--account A] [--watch] [--interval S]` | One pass over every mailbox of every account (or of `--account`), then exit. With `--watch`, keeps syncing every `--interval` seconds (default 300) until SIGINT or SIGTERM. On a terminal it shows live progress; otherwise one line per event. |
| `status [--account A]` | Where each account's local copy stands, from the local store only. |
| `mailboxes [--account A]` | Each account's mailboxes with role, message and unread counts, from the local store. |
| `messages [--account A] [--mailbox PATH \| --role ROLE] [--limit N] [--cursor C]` | Messages newest first: by default the unified inbox of every account; `--role` merges another role (`sent`, `archive`, ...); `--mailbox` lists one mailbox of one account. Paging: the next page's cursor is printed on standard error (`More messages: add --cursor C`) or as `nextCursor` in JSON. Flags column: `N` unread, `F` flagged, `A` answered, `D` draft, `X` deleted. |
| `verify [--account A] [--deep]` | Compares each mailbox's local message count with the server right now (and with `--deep` the UID sets). The acceptance check of stage 1. |

`<account>` and `--account` take an account's ID (or a unique prefix of at least four characters, as `account list` shows it), its address, or its name.

### Passwords

A password is read from a prompt that does not echo it, or from standard input with `--password-stdin` (one line; a final line ending is removed). It is never taken from an argument or an environment variable, never printed, and never written anywhere but the credential store. On macOS that is the login keychain (service `mail-app.accounts`, one item per account ID). A binary built with `swift build` is not signed with a keychain entitlement, so it cannot use iCloud Keychain; its items stay on this Mac. On other platforms there is no credential store yet, and `account add` fails with "not supported on this platform yet".

### Data

The database lives in `~/Library/Application Support/mail-app/` on macOS and in `$XDG_DATA_HOME/mail-app/` (or `~/.local/share/mail-app/`) elsewhere, or in `--data-dir`. A directory the client creates is owner-only (0700); the database file and its journal files are owner-only (0600).

### Output

Human output is aligned in columns. On a terminal it is cut to the terminal's width with an ellipsis, uses colours unless `NO_COLOR` is set (or `TERM` is `dumb`), and counts wide characters (CJK, emoji) as two columns. Piped, nothing is cut and nothing is coloured. Control characters in mail headers are shown as spaces, so a subject cannot move the cursor or change colours.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | Success (also: `sync --watch` stopped by SIGINT or SIGTERM). |
| 1 | Failure: the network, the server, the store, an unknown account. |
| 2 | Needs attention: a rejected password, a missing credential, an untrusted certificate, something the server does not support. |
| 3 | `verify` found a mailbox that does not match the server. |
| 64 | Usage error. |
| 130 | `sync` (one pass) interrupted; the next `sync` resumes. |

## JSON

With `--json`, a command prints one JSON document on standard output (pretty-printed, keys sorted), or, for `sync`, one JSON object per line. Dates are ISO 8601 in UTC. Optional fields are left out when they have no value, except `nextCursor`, which is `null` on the last page. Fields may be added in later versions; existing ones are not renamed or removed.

Errors go to standard error as one line, and the exit status is non-zero:

```json
{"error":{"code":"authenticationRejected","message":"Sign-in to imap.gmail.com:993 failed: ..."},"exitCode":2}
```

Error codes: `usage`, `notFound`, `ambiguous`, `alreadyExists`, `authenticationRejected`, `credentialsMissing`, `network`, `certificate`, `unsupported`, `server`, `platformUnsupported`, `credentialStore`, `store`, `interrupted`, `failed`.

An **account** object, used below:

```json
{"id": "UUID", "name": "Alice", "email": "alice@example.com", "provider": "gmail",
 "incoming": {"host": "imap.gmail.com", "port": 993, "security": "tls", "username": "alice@example.com"},
 "outgoing": {"host": "smtp.gmail.com", "port": 465, "security": "tls", "username": "alice@example.com"}}
```

`provider` is one of `genericIMAP`, `gmail`, `iCloud`, `yandex`, `mailRu`, `fastmail` (others may appear). `security` is `tls`, `startTLS` or `none`.

| Command | Document |
|---|---|
| `account add` | `{"account": account, "mailboxes": N}` (mailboxes the server listed) |
| `account list` | `{"accounts": [account]}` |
| `account remove` | `{"removed": account}` |
| `account set-password` | `{"account": account}` |
| `status` | `{"accounts": [{"account", "state": "synced"\|"incomplete"\|"neverSynced", "mailboxes", "syncedMailboxes", "incompleteMailboxes", "messages", "unread"}]}` |
| `mailboxes` | `{"accounts": [{"account", "mailboxes": [{"path", "role", "messages", "unread", "synced"}]}]}` |
| `messages` | `{"messages": [message], "nextCursor": "C" or null}` |
| `verify` | `{"result": "match"\|"mismatch"\|"error", "deep": bool, "accounts": [{"account", "result", "error"?, "mailboxes": [{"path", "role", "result": "match"\|"mismatch", "localMessages"?, "serverMessages"?, "missingLocally"?, "extraLocally"?, "differences": [...]}]}]}` |

A **message**: `{"id", "account" (ID), "mailbox" (path), "uid", "date" (received), "sentDate"?, "from": [{"name"?, "address"}], "to": [...], "cc": [...], "subject"?, "flags": ["seen", "answered", "flagged", "deleted", "draft"], "keywords": [...], "size"?, "messageId"?}`.

Roles: `inbox`, `sent`, `drafts`, `trash`, `junk`, `archive`, `allMail`, `flagged`, `none`. Verify differences: `missingLocally`, `missingOnServer`, `countDiffers`, `validityDiffers`, `uidsDiffer` (deep only). `missingLocally` and `extraLocally` counts are given with `--deep`.

`sync --json` prints, as they happen:

- `{"type": "mailbox", "account", "email", "mailbox", "role", "result": "synced"|"failed"|"needsAttention", "error"?}`
- `{"type": "pass", "account", "email", "result": "ok"|"needsAttention"|"failed", "mailboxes", "messages", "unread", "error"?}` when an account's pass ends;
- at the end of a one-pass sync, `{"type": "summary", "result": "ok"|"needsAttention"|"failed"|"interrupted", "exitCode", "accounts": [{"account", "email", "result", "mailboxes", "messages", "unread", "error"?}]}`;
- when `--watch` is stopped, `{"type": "stopped"}`.

## Tests and the test credential store

Unit tests (`Tests/MailCLITests`) run every command in-process with captured output, an in-memory credential store and fake servers. The integration tests (`Tests/MailCLIIntegrationTests`, run by `scripts/integration.sh`) and `scripts/measure-first-sync.sh` run the built executable against a local Dovecot; they must not touch the user's Keychain, so they use a test credential store: a plain file named by `MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE`.

That store is fenced off from real use:

- It is compiled only into debug builds (what `swift build` and `swift test` make) and builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS`. A release build (`swift build -c release`) does not contain it; the variable has no effect there.
- It is used only when that clearly named variable is set to an absolute path, and every run that uses it prints a warning on standard error.

Build with `-c release` for real use.
