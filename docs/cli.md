# Command-line client

The command-line client (decision 0014) is a first-class application on the shared core. Its name is the working name `mail-app` (kept in `AppIdentity.name` in `Sources/MailCLI` and in the executable product in `Package.swift`). This page is the reference for its commands, its JSON output and its exit statuses; scripts may rely on what is described here.

## Commands

Every command takes `--help`, `--json` and `--data-dir <path>`, after the command name (`mail-app sync --json`). `mail-app --version` prints the version.

| Command | What it does |
|---|---|
| `account add` | Adds an IMAP account after signing in once to check it. Flags: `--email`, `--name`, `--provider gmail\|icloud\|yandex\|mailru\|fastmail\|imap`, `--host`, `--port`, `--security tls\|none`, `--username`, `--password-stdin`. Missing values are asked for on a terminal. The provider is guessed from the address when `--host` is not given. `--security none` is accepted only for `localhost`. STARTTLS is not supported yet: `--security starttls` is a usage error ("STARTTLS is not supported yet; use TLS on port 993"). A preset also stores the provider's documented outgoing (SMTP) server, for sending in a later stage; for any other server the outgoing settings are left unset (`"outgoing": null`) rather than guessed. |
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

A password is read from a prompt that does not echo it, or from standard input with `--password-stdin`. It is never taken from an argument or an environment variable, never printed, and never written anywhere but the credential store.

- `--password-stdin` reads all of standard input and removes one final line ending (LF or CRLF). A password that still contains a carriage return, a line feed or NUL is refused, as is an empty one. Pipe or redirect it (`security find-generic-password -w ... | mail-app account add --password-stdin`, or `< file`): typed on a terminal, standard input echoes what you type.
- The prompt reads at most 4094 bytes; a longer typed password is refused rather than cut. Use `--password-stdin` for longer ones.

On macOS the credential store is the login keychain (service `mail-app.accounts`, one item per account ID). A binary built with `swift build` is not signed with a keychain entitlement, so it cannot use iCloud Keychain; its items stay on this Mac. On other platforms there is no credential store yet, and `account add` fails with "not supported on this platform yet".

The Keychain and an unsigned binary:

- The Keychain remembers which program may read an item by the program's code signature. A locally built `mail-app` has only an ad-hoc signature, which changes with every build, so after each rebuild macOS asks again whether `mail-app` may use its items. Choose **Always Allow** to stop the prompts until the next build.
- The prompt needs a logged-in desktop session. Over SSH (or from a launch agent without one) the Keychain cannot ask and refuses access; `sync` and `verify` then report a `credentialStore` error naming the Keychain, with exit status 2. Run the command in a Terminal on the Mac once and choose Always Allow, or unlock the login keychain for the SSH session with `security unlock-keychain`.
- A failure of the Keychain is reported as such (code `credentialStore`), never as a network or server problem.

### Data

The database lives in `~/Library/Application Support/mail-app/` on macOS and in `$XDG_DATA_HOME/mail-app/` (or `~/.local/share/mail-app/`) elsewhere, or in `--data-dir`. A directory the client creates is owner-only (0700); the database file and its journal files are owner-only (0600).

Several processes may use one data directory:

- Commands that only read (`account list`, `status`, `mailboxes`, `messages`, `verify`) run while another process syncs: the database is in WAL mode, so reads see the last committed state without waiting. Opening the database checks its schema, which needs SQLite's write lock for a moment; while a sync is inside a write transaction, opening retries for up to five seconds.
- Commands that change the database (`account add`, `account remove`, `account set-password`, `sync`) take an exclusive lock on the directory (the file `mail-app.lock` in it). A second one fails at once with code `busy`: "Another mail-app process is using the data directory ...". Stop the other process (for example a `sync --watch`) or wait for it to finish. The lock is a `flock` lock, which is not reliable on network filesystems such as NFS: keep the data directory on a local disk.

### Output

Human output is aligned in columns. On a terminal it is cut to the terminal's width with an ellipsis, uses colours unless `NO_COLOR` is set (or `TERM` is `dumb`), and counts wide characters (CJK, emoji) as two columns. Piped, nothing is cut and nothing is coloured.

Text that does not come from the client itself (mail headers, mailbox names and paths, account names and addresses, server messages and error details, anything read from the database or a server) is never written as it is in human output: control characters (C0, DEL and C1, so every escape sequence and the line breaks LF, CR, VT, FF and NEL) and the Unicode line and paragraph separators (U+2028, U+2029) become spaces, and bidirectional overrides and isolates are removed. Such text stays on its line (in a table, in its cell), so a server or a sender cannot start a line of its own, move the cursor, change colours, set the window title or reorder what is shown. Only the client's own text and the usage and help messages of the argument parser break lines. JSON output keeps the text exact, escaped by the JSON encoder.

Like other command-line tools, `mail-app` ends silently on SIGPIPE when the reader of its output goes away (`mail-app messages | head`); the exit status is then that of the signal.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | Success (also: `sync --watch` stopped by SIGINT or SIGTERM). |
| 1 | Failure: the network, the server, the store, an unknown account, another process using the data directory. |
| 2 | Needs attention: a rejected password, a missing credential, an untrusted certificate, something the server does not support, a Keychain that refuses access. |
| 3 | `verify` found a mailbox that does not match the server. |
| 64 | Usage error. |
| 130 | `sync` (one pass) interrupted; the next `sync` resumes. |

## JSON

With `--json`, a command prints one JSON document on standard output (pretty-printed, keys sorted), or, for `sync`, one JSON object per line. Dates are ISO 8601 in UTC. Optional fields are left out when they have no value, except `nextCursor`, which is `null` on the last page. Fields may be added in later versions; existing ones are not renamed or removed.

Errors go to standard error as one line, and the exit status is non-zero:

```json
{"error":{"code":"authenticationRejected","message":"Sign-in to imap.gmail.com:993 failed: ..."},"exitCode":2}
```

Error codes: `usage`, `notFound`, `ambiguous`, `alreadyExists`, `authenticationRejected`, `credentialsMissing`, `network`, `certificate`, `unsupported`, `server`, `platformUnsupported`, `credentialStore`, `store`, `busy`, `interrupted`, `failed`.

An **account** object, used below:

```json
{"id": "UUID", "name": "Alice", "email": "alice@example.com", "provider": "gmail",
 "incoming": {"host": "imap.gmail.com", "port": 993, "security": "tls", "username": "alice@example.com"},
 "outgoing": {"host": "smtp.gmail.com", "port": 465, "security": "tls", "username": "alice@example.com"}}
```

`provider` is one of `genericIMAP`, `gmail`, `iCloud`, `yandex`, `mailRu`, `fastmail` (others may appear). `security` is `tls`, `startTLS` or `none`. `outgoing` is `null` when not set (an account on a server without a preset). The presets' outgoing servers, from the providers' documentation for mail clients: Gmail `smtp.gmail.com` 465 TLS, iCloud `smtp.mail.me.com` 587 STARTTLS, Yandex `smtp.yandex.com` 465 TLS, Mail.ru `smtp.mail.ru` 465 TLS, Fastmail `smtp.fastmail.com` 465 TLS.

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

- It is compiled only into builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS`, which the two scripts make in build paths of their own (`.build/test-credentials`, `.build/measure`). Normal builds, debug (`swift build`, `swift test`) and release (`swift build -c release`) alike, contain neither the store nor the variable's name, so setting the variable does nothing there.
- Even in such a build it is used only when that clearly named variable is set to an absolute path, and every run that uses it prints a warning on standard error. The file is created owner-only (0600) from its first byte.
- Its own unit tests are compiled only with the flag, so `scripts/integration.sh` runs them.
