# Command-line client

The command-line client (decision 0014) is a first-class application on the shared core. Its name is the working name `mail-app` (kept in `AppIdentity.name` in `Sources/MailCLI` and in the executable product in `Package.swift`). This page is the reference for its commands, its JSON output and its exit statuses; scripts may rely on what is described here.

## Commands

Every command takes `--help`, `--json` and `--data-dir <path>`, after the command name (`mail-app sync --json`). `mail-app --version` prints the version.

| Command | What it does |
|---|---|
| `account add` | Adds an IMAP account after signing in once to check it. Flags: `--email`, `--name`, `--provider gmail\|icloud\|yandex\|mailru\|fastmail\|imap`, `--host`, `--port`, `--security tls\|none`, `--username`, `--password-stdin`. Missing values are asked for on a terminal. The provider is guessed from the address when `--host` is not given. `--security none` is accepted only for `localhost`. STARTTLS is not supported yet: `--security starttls` is a usage error ("STARTTLS is not supported yet; use TLS on port 993"). A preset also stores the provider's documented outgoing (SMTP) server, for sending in a later stage, without checking it (only the incoming server is signed in to); for any other server the outgoing settings are left unset (`"outgoing": null`) rather than guessed. Use `account set-outgoing` to set or check them. |
| `account list` | Lists the accounts: among others the incoming server (column SERVER) and the outgoing one (column OUTGOING, "not set" when unset, followed by "(separate password)" when the account has a separate outgoing password). |
| `account remove <account> [--yes]` | Removes the account's local mail, settings and stored password. Asks for confirmation on a terminal; `--yes` is needed otherwise. Nothing changes on the server. |
| `account set-password <account> [--password-stdin]` | Replaces the stored password after checking it. |
| `account set-outgoing <account> [--host H] [--port N] [--security tls\|starttls\|none] [--username U] [--password-stdin \| --same-password]` | Sets the account's outgoing (SMTP) server after signing in to it once to check it, with the new settings and the password the account would send with. Nothing is sent, and nothing is saved unless the check passes. Values not given are kept from the stored outgoing server; the user name, when none is stored, is the incoming one; the host, when none is stored, is asked for on a terminal (`Missing --host.` otherwise). The port defaults to 465 with `tls` and 587 with `starttls` or `none` (kept when neither `--port` nor `--security` is given). `--security none` is accepted only for `localhost`. The account sends with its own password unless it has a separate outgoing password: `--password-stdin` sets one (read as described in [Passwords](#passwords), stored only in the credential store, beside the account's password), `--same-password` removes it so the account's password is used again; without either, the password stays as it is and the stored one is checked. A passed check also records the message size limit the server announced and lifts a hold that a rejected password put on the account's sending. `--password-stdin` and `--same-password` together are a usage error. |
| `account set-retention <account> <days\|all>` | Sets how many days of the account's message bodies are kept on this device (default 90), or `all`. The next sync applies it (see [Message bodies](#message-bodies)). `account list` shows it (column BODIES KEPT). |
| `sync [--account A] [--watch] [--interval S] [--bodies]` | One pass over every mailbox of every account (or of `--account`), then exit. With `--watch`, keeps syncing every `--interval` seconds (default 300) until SIGINT or SIGTERM. On a terminal it shows live progress; otherwise one line per event. Message bodies download in the background after each pass: one pass ends when the headers are synced and says how many bodies are queued; with `--bodies` it goes on until the background download has gone through its queue (see [Message bodies](#message-bodies)); `--watch` downloads them as long as it runs. `--bodies` and `--watch` do not go together. |
| `status [--account A] [--send] [--dismiss]` | Where each account's local copy stands, from the local store only: also its message bodies stored on this device (count and size) and still queued for download, the actions not yet sent (PENDING), and the report of actions undone. `--send` first sends the queue of actions and says why when that fails; `--dismiss` removes the undone actions shown from the report. See [Actions](#actions). |
| `mailboxes [--account A]` | Each account's mailboxes with role, message and unread counts, and the bodies stored on this device, from the local store. |
| `messages [--account A] [--mailbox PATH \| --role ROLE] [--limit N] [--cursor C]` | Messages newest first: by default the unified inbox of every account; `--role` merges another role (`sent`, `archive`, ...); `--mailbox` lists one mailbox of one account. Paging: the next page's cursor is printed on standard error (`More messages: add --cursor C`) or as `nextCursor` in JSON. The ID column (`id` in JSON) names the message for `show`. Flags column: `N` unread, `F` flagged, `A` answered, `D` draft, `X` deleted. |
| `show <id> [--text \| --html \| --raw] [--remote-images] [--output FILE] [--force]` | Shows a message: by default (`--text`) its headers, its text and its attachments, safe for a terminal; `--html` its HTML, sanitised; `--raw` its raw content (RFC 5322, exactly as the server sent it; not decoded). To standard output, or to `FILE` (`-` is standard output). A body that is not stored on this device is fetched from the server and stored. Showing a message changes nothing on it: it is not marked read, and no action is recorded (the owner's decision; `mark --read` marks it). `<id>` is the message's `id` from `messages --json` (the ID column of `messages`). See [Showing a message](#showing-a-message). |
| `attachment list <id>` | Lists a message's attachments: number, the name it is saved under, type, size. See [Attachments](#attachments). |
| `attachment save <id> (<index> \| --all) [--directory DIR] [--force]` | Saves one attachment (its number from `attachment list`) or every one into `DIR` (default: the current directory), as owner-only files with safe names. See [Attachments](#attachments). |
| `mark (--read \| --unread \| --flagged \| --unflagged) <id>...` | Marks messages read or unread, flagged or unflagged. See [Actions](#actions). |
| `move (--to PATH \| --role ROLE) <id>...` | Moves messages to the mailbox at `PATH`, or with role `ROLE` (`archive`, `junk`, ...), in each message's own account. See [Actions](#actions). |
| `delete [--trash PATH] [--for-good] <id>...` | Moves messages to their account's Trash; `--for-good` confirms removing for good, with no way back, those the Trash cannot take (already in it, or no Trash). See [Actions](#actions). |
| `verify [--account A] [--deep]` | Compares each mailbox's local message count with the server right now (and with `--deep` the UID sets). The acceptance check of stage 1. A message that sync skipped because its header cannot be read is not stored, so its mailbox does not match: `verify --deep` lists it as missing locally and exits with status 3 (see [known limitations](known-limitations.md)). |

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

A rejected password is remembered only for the life of one process. A `sync --watch` stops signing in to that account until its password is set again, but each new run of `mail-app` (a `sync` started by cron or a launch agent, a `show` of a body that is not stored) signs in once more and is rejected again; providers lock accounts after repeated failed sign-ins. Do not schedule `sync` unattended without checking its exit status: on 2, stop and fix the account (`account set-password`) before the next run.

### Data

The database lives in `~/Library/Application Support/mail-app/` on macOS and in `$XDG_DATA_HOME/mail-app/` (or `~/.local/share/mail-app/`) elsewhere, or in `--data-dir`. A directory the client creates is owner-only (0700); the database file and its journal files are owner-only (0600).

Message bodies are files in the directory `MailBodies.noindex` inside the data directory, which the client creates owner-only (0700) and marks as its own; each body is an owner-only (0600) file named by the store's own identifiers, never by anything a server sent. Nothing else in the data directory is touched. See [Message bodies](#message-bodies).

Several processes may use one data directory:

- Writes take turns. SQLite lets one process write at a time; a write that meets another process's write waits for it to end (SQLite's busy timeout, five seconds) instead of failing. Every write is short (one batch of headers, one body's record), so the wait is a moment. A write still waiting after five seconds fails with code `busy` ("... another mail-app process kept the local database busy for more than 5 seconds"): in `sync`, the account's pass fails (exit 1) and is retried as any local failure is; in other commands, the command fails (exit 1). A failure of the local store is never reported as a network problem.
- Commands that only read (`account list`, `status` without `--send`, `mailboxes`, `messages`, `verify`) run while another process syncs: the database is in WAL mode, so reads see the last committed state without waiting. Opening the database checks its schema, which needs SQLite's write lock for a moment, so opening waits the same way (then code `busy`: "Another mail-app process is using the data directory ...").
- Commands that change the database (`account add`, `account remove`, `account set-password`, `account set-outgoing`, `account set-retention`, `sync`) take an exclusive lock on the directory (the file `mail-app.lock` in it). A second one fails at once with code `busy`: "Another mail-app process is using the data directory ...". Stop the other process (for example a `sync --watch`) or wait for it to finish. `sync` takes the lock first (it only opens the database and reads the queues of actions before), releases it just before its sync engine starts, and the engine takes it again; the engine releases it when it stops, just before `sync` writes its summary and exits. In these two short gaps another command can take the lock. The outcome is never two syncing processes: in the first gap, `sync` fails with `busy` if the other command still holds the lock when the engine starts, or an account the other command removed meanwhile is missing from the run; in the second, the other command runs while `sync` writes its summary, which then shows what the store holds at that moment. The lock is a `flock` lock, which is not reliable on network filesystems such as NFS: keep the data directory on a local disk.
- `show` (and `attachment`) does not take that lock, so it works while another process syncs (a `sync --watch` in another terminal, or a one-pass `sync`): the store lets a process that does not sync read stored bodies and fetch bodies on demand next to the one that syncs (only the syncing process deletes or tidies body files; a body being written is never deleted, and a body is served only when its file is complete). `show` writes to the database only to record a fetched or opened body; that write and the sync's writes take turns as above. A body that was fetched but could not be recorded within the five seconds is not kept, and `show` says so (code `busy`).

- The actions (`mark`, `move`, `delete`, and `status --send`) do not take that lock to record: they record the action in the database at once, whoever syncs, and take the lock only to send. When another process holds it (a `sync --watch`, a one-pass `sync`, or a command such as `account add`), they wait for it up to 2 seconds, then leave the action queued and exit 0. A `sync` that holds it sends the action: `sync --watch` at its next look at the queues (every 5 seconds), those of the accounts it does not sync included (it sends them without syncing them); a one-pass `sync` with one more look at every account's queue after its pass, just before it ends (an action recorded after that look waits for the next run; SIGINT or SIGTERM during the look stops the send, leaves what was not sent queued, and ends the sync as interrupted, 130). The other commands that hold the lock (`account add`, `account remove`, `account set-password`, `account set-outgoing`, `account set-retention`) never send: the action then waits for the next `sync`, action on the account or `status --send`. See [Actions](#actions).

### Output

Human output is aligned in columns. On a terminal it is cut to the terminal's width with an ellipsis, uses colours unless `NO_COLOR` is set (or `TERM` is `dumb`), and counts wide characters (CJK, emoji) as two columns. Piped, nothing is cut and nothing is coloured.

Text that does not come from the client itself (mail headers, mailbox names and paths, account names and addresses, server messages and error details, anything read from the database or a server) is never written as it is in human output: control characters (C0, DEL and C1, so every escape sequence and the line breaks LF, CR, VT, FF and NEL) and the Unicode line and paragraph separators (U+2028, U+2029) become spaces, and bidirectional overrides and isolates are removed. Such text stays on its line (in a table, in its cell), so a server or a sender cannot start a line of its own, move the cursor, change colours, set the window title or reorder what is shown. Only the client's own text and the usage and help messages of the argument parser break lines; the one exception is a message's text in `show` (see [Showing a message](#showing-a-message)), which keeps its line breaks and loses everything else a terminal acts on. JSON output keeps the text exact, escaped by the JSON encoder.

Like other command-line tools, `mail-app` ends silently on SIGPIPE when the reader of its output goes away (`mail-app messages | head`); the exit status is then that of the signal.

## Message bodies

Headers of every message are always stored. Bodies (the raw message, RFC 5322, with its attachments) are stored as decided in decision 0015:

- The bodies of messages received in the last 90 days (the account's retention period; `account set-retention`, or `all`) download in the background after each sync pass, the inbox first, newest first. Bodies larger than 25 MB (as their headers declare) are left for when they are shown, as are older ones.
- Shortening the period deletes the bodies it leaves out at the next sync (headers stay; bodies shown in the last 30 days are kept for now). Lengthening it downloads more at the next sync.
- `show` fetches a body that is not stored and stores it.
- Only a running `sync` tidies the bodies directory (eviction, files of deleted messages, repairs after a crash). `account remove` deletes the account's bodies.
- Spotlight does not index the bodies: the `.noindex` suffix of `MailBodies.noindex` keeps macOS search out of it (decision 0022). Earlier versions named it `MailBodies`, which Spotlight indexes as mail. The first command that uses the bodies (`sync`, `show`, `account remove`) renames a `MailBodies` that the client marked as its own to `MailBodies.noindex`, with every body in it: nothing is downloaded again, and Spotlight drops its entries for the old paths. When both names exist, the client uses `MailBodies.noindex` and leaves `MailBodies` as it is (still indexed); delete it by hand. When the rename fails (the data directory is read-only) or the marker of `MailBodies` cannot be read (no permission, a disk error), the command fails with a storage error and nothing changes; it is tried again on the next run. The worst outcomes:
  - An earlier version run after the rename (a downgrade, or an old binary still on the `PATH`) finds no `MailBodies`. Its `sync` forgets every stored body of each account it syncs and downloads them again into a new `MailBodies`, which Spotlight indexes: those of the retention period in the background, the others when shown (its `show` alone forgets nothing and stores the bodies it fetches there). The new version afterwards uses `MailBodies.noindex` and leaves that `MailBodies` alone, still indexed, until you delete it. There it keeps the bodies the database still records as stored, deletes the files of those the earlier version forgot and did not download again (they are fetched when shown), and downloads again the bodies the earlier version stored meanwhile.
  - A `sync --watch` of an earlier version still running when the new version renames the store (a `show` of the new version; its `sync` fails with `busy` while the old one runs) keeps storing new bodies in a new, indexed `MailBodies`. The new version downloads those again, and leaves that `MailBodies` as above. Stop a running `sync --watch` before using the new version.
  - A `MailBodies` the client did not mark (a directory without the marker, a symbolic link, a file) is never touched, and stays indexed. The bodies the database records as stored are not in `MailBodies.noindex`: the first `sync` records them as not stored, and they are downloaded again into a fresh `MailBodies.noindex` (those of the retention period in the background, the others when shown).

Disk use: `status` shows each account's stored bodies and their size (`bodies.downloadedBytes` in JSON), and what is still queued; `mailboxes` shows them per mailbox. The size is the raw messages' total, which is about what they take on disk. With Gmail (and any server that shows one message in several folders), a message that has a label is also in All Mail, and each folder's copy is stored on its own: such bodies take space twice. The background download takes All Mail, Trash and Junk last.

### `sync` and bodies

- `sync` (one pass) ends when the headers are synced, as before. Its summary says per account how many bodies are queued (JSON `bodies`, below); the download stops when the command ends and the next sync goes on with it.
- `sync --bodies` waits, after the pass, until each account's background download has gone through its queue. Progress: a live row per account on a terminal ("bodies: N to download (size), M stored (size)"), a line per change otherwise, or `bodies` events in JSON. The line that ends the download says what the summary says: "bodies: done, M stored (size)" when nothing is left queued, "bodies: stopped, N to download (size), M stored (size)" otherwise. Its exit status follows the table below; what the download adds to it, per account:
  - went through its queue and nothing is left queued (`bodies.result` `completed`): nothing. Bodies left for on demand because they are large (`skippedLarge`) and bodies the server refused, given up because the response carrying them is too large for the client, or set aside after repeated failures (`failed`) are reported, not failures: they are fetched when shown.
  - went through its queue with bodies left to download because their download failed (`incomplete`, code `network`; the next sync tries them again): 1.
  - stopped before it went through its queue (`failed`): 1 for a lost connection again and again, the disk full (`outOfSpace`), the bodies directory unusable (`store`), the database kept busy by another process (`busy`); 2 when the account needs attention (a password rejected during the download, `authenticationRejected`, and the account's `result` is `needsAttention` too).
  - did not run because the header pass needs attention or failed (`notRun`): nothing beyond the pass's own 2 or 1.
  - interrupted (`interrupted`): 130.
  When accounts differ, 1 wins over 2.
- `sync --watch` downloads bodies as long as it runs, and reports the download (`bodies` events, or lines). After runs of the background download that store nothing, it waits longer before the next (up to 4 hours; see [known limitations](known-limitations.md)). In the command-line client the only way to end that wait early is to stop `sync --watch` and start it again: nothing can ask a running `sync --watch` for a sync, and a `show` in another process fetches its message without touching that wait. When standard output is not read for a while (a stalled pipe), what waits to be written stays bounded however long the stall: the newest counts replace older ones, and each mailbox is reported as it stands at the end of each pass (a mailbox that fails and then syncs within one pass shows only as synced). Every start and end of a pass or a download is still reported, in order, up to 16 of them per account; when more wait, the newest replaces the last one kept, so after a long stall the output goes on from where it stopped and then jumps to where things stand.

### Showing a message

`show <id>` reads the message through the engine (decision 0021) and writes it in one of three formats:

- `--text` (the default): the headers (From, To, Cc, Date, Subject), a blank line, the message's text, and its attachments, numbered for `attachment save`. The text is the plain-text body; a message with only HTML shows a plain rendering of its sanitised HTML (paragraphs, line breaks and list items kept; links and images show only their text; text the HTML hides with an inline style, such as `display: none`, `visibility: hidden`, `opacity: 0` or a zero font size, is left out, but not text a style sheet hides, see [known limitations](known-limitations.md)). The text keeps its line breaks (LF, CR, CRLF, VT, FF, NEL, U+2028 and U+2029 each become one) and loses everything else a terminal would act on: escape sequences are removed whole, with their payload (CSI, OSC such as a window title or a hyperlink, DCS and the other control strings, 7-bit and C1; an unterminated control string hides at most the rest of its line), tabs become spaces, and other control characters (C0, DEL, C1) and bidirectional overrides and isolates are removed. It is safe on a terminal, and written the same way to a pipe or a file. For example:

  ```
  From: Sender <sender@example.com>
  To: Alice <alice@example.com>
  Subject: Report

  Café au lait.
  Second line.

  Attachments (save them with `mail-app attachment save 42 INDEX` or `--all`):
    1. report.pdf (application/pdf, 4.9 KB)
  ```

- `--html`: the HTML sanitised as the app shows it (a whole document; scripts, forms, event handlers and anything that would load by itself removed). Remote images (`http`, `https`) are removed unless `--remote-images` is given, for that call only: nothing is ever loaded, the HTML only keeps their addresses. When images were removed, standard error says how many. A message without HTML gives a document holding its text, escaped.
- `--raw`: the raw message, the bytes exactly as stored, streamed from the file (a large message is never held in memory). `--remote-images` does not go with it (usage error).

The command line has no way to allow a sender's remote images for good: images stay blocked unless `--remote-images` is given, whatever was chosen for the sender elsewhere.

- HTML and raw mail are the sender's bytes and may hold terminal escape sequences, so `show --html` and `show --raw` refuse to write to a terminal (exit 64, code `usage`) unless `--force` is given: pipe them (`mail-app show ID --raw | less`), redirect them, or use `--output FILE`. This keeps the guarantee above that no outside text reaches the terminal unsanitised.
- `--output FILE` creates `FILE` owner-only (0600), quarantined on macOS (as [attachments](#attachments) are), and refuses an existing one (code `alreadyExists`); with `--force` it replaces it atomically (a temporary file in the same directory, renamed). A symbolic link at `FILE` is not followed. When writing fails half way, nothing is left at `FILE` (and a file `--force` was to replace is unchanged). `--output -` is standard output, with the same refusal of a terminal; it cannot be combined with `--json`.
- `--json` with `--raw` prints facts only, never the content: `{"message": id, "account": account ID, "mailbox": path, "uid"?, "size": bytes, "file": the stored body's path, "fetched": bool, "output"?: FILE}`. `fetched` is true when this command downloaded the body. The stored file belongs to the store: read it, never change it; the syncing process may delete it later (evicted, or its message deleted).
- `--json` with `--text` or `--html` prints the same facts and the content: `"format": "text"|"html"`, `"subject"?`, `"from"`, `"to"`, `"cc"` (addresses as in a message object), `"date"?` (the Date header), `"text"?` (with `--text`: exact, not sanitised; absent when the message has no text) or `"html"` (with `--html`, sanitised but holding the sender's characters as they are), `"remoteImages": "blocked"|"allowed"`, `"blockedRemoteImages"` (how many the sanitiser removed) and `"attachments"` (as for `attachment list`). With `--output`, the content goes to the file and the document is printed as well. The strings of the document are exact: the text, the HTML, the headers and the attachments' `name` may hold control characters, escape sequences and bidirectional overrides from the sender, so a program must filter them before showing them on a terminal (as `show` without `--json` does).
- On a fetch, progress goes to standard error (a line when it starts, at most one a second, one when it ends), never in JSON mode.
- Errors: an unknown id or a message gone from the server: `notFound` (1); a body not on this device while the server cannot be reached: `network` (1, "not on this device ... cannot be reached now"); a body not on this device whose fetch the server answered with a temporary error: `network` too (1, "not on this device, and fetching it failed: host:port was reached, but the server reported an error: ... This may be temporary; try again later."); a rejected password, a missing password or an untrusted certificate: as for `sync` (2); the disk full: `outOfSpace` (1); the database kept busy by another process for more than five seconds: `busy` (1); another local failure: `store` (1); the server refusing the message: `server` (1); interrupted: 130.

### Attachments

`attachment list <id>` lists a message's attachments, fetching the message like `show` when it is not stored:

```
#  NAME        TYPE             SIZE
1  report.pdf  application/pdf  4.9 KB
```

The size is estimated from the encoded size, before decoding. Images that the HTML shows in place are not listed: an image that is part of the HTML's `multipart/related`, is not marked as an attachment, and whose Content-ID the sanitised HTML (as `show --html` writes it) names with a `cid:` address in an `img` source or in the `background` of an element's `style` attribute. Every other part is listed: a part with a Content-ID that is not an image, an image the HTML never shows, and an image only a `<style>` element shows (which is then both shown and listed). With `--json`: `{"message", "fetched", "attachments": [{"index", "name"?, "saveAs", "type", "size"}]}`: `index` from 1, `name` the file name exactly as the sender gave it (absent when there is none), `saveAs` the name it is saved under, `type` the media type in lower case, `size` in bytes. A message without attachments: "Message ID has no attachments." on standard error, exit 0.

`attachment save <id> <index>` saves one attachment; `--all` saves every one, in order. Files go into `--directory DIR` (default: the current directory; it must exist) and are created owner-only (0600). For each: "Saved attachment 1 (4.9 KB) to DIR/report.pdf."; with `--json`: `{"message", "directory", "fetched", "saved": [{"index", "name"?, "saveAs", "type", "size", "file"}]}` (`size` is the saved file's).

The sender chooses an attachment's name, so the name a file is saved under (`saveAs`) is made safe:

- Only what follows the last `/` or `\` is kept, so a name is never a path (`../../x.txt` is saved as `x.txt`, `/etc/passwd` as `passwd`).
- Control characters (NUL included), Unicode format characters and every other invisible (default-ignorable) character (zero-width ones, bidirectional marks, overrides and isolates, the byte order mark, variation selectors, Hangul fillers, tag characters), line and paragraph separators and private-use characters are removed; `: < > " | ? *` become `_`. The macOS app names attachments by the same rules.
- Spaces and dots at either end are removed, so a name never starts with a dot (never hidden) and is never `.` or `..`.
- A name left empty (or an attachment without one) becomes `attachment-INDEX`, with an extension for common types (`attachment-2.pdf`).
- Names Windows reserves (`CON`, `PRN`, `AUX`, `NUL`, `COM1` to `COM9`, `LPT1` to `LPT9`, with any extension) get a leading `_`.
- A name longer than 200 bytes (UTF-8) is cut between Unicode scalars, keeping its extension (up to 16 bytes after the dot).
- Attachments of one message that would get the same name are numbered: `name.pdf`, `name (2).pdf` (the number is kept within the 200 bytes too). Names count as the same when they differ only in case, with full case folding (`Straße`, `STRASSE` and `STRAẞE`, `σοφός` and `ΣΟΦΌΣ`), or in Unicode form, canonical or compatibility (`é` composed or not, the ligature `ﬁ` and `fi`, full-width `Ａ` and `A`): at least everything a file system that ignores case and form (APFS and HFS+ as macOS formats them by default, NTFS) takes for one name.
- One run never replaces a file it saved itself: when the file system still takes a later name for a file this run saved (by a rule the comparison above does not know), that attachment is saved under the first numbered name that does not exist (`saveAs` and `file` say which).

An existing file is never replaced without `--force`: when any file to save exists (a symbolic link counts, wherever it points), nothing is saved and the command fails with `alreadyExists` (1). With `--force`, each file is written under a new temporary name in `DIR` and renamed over the existing one: a symbolic link is replaced itself, never followed, and a directory in the way is left alone (the command fails). Files saved before a failure or an interrupt stay; with `--json`, the error document lists them: `{"error", "exitCode", "saved": [...]}`, `saved` as on success (empty when nothing was saved). An `<index>` beyond the message's attachments: `notFound` (1); a `DIR` that is not a directory: `notFound` (1); other errors as for `show`.

On macOS every file saved is quarantined: it carries the `com.apple.quarantine` extended attribute that a mail app or a browser gives what it downloads (`0081;<time>;mail-app;<UUID>`, the flags macOS writes for an email attachment), so that Gatekeeper checks an app, script or installer in it and asks before it first runs. The mark is set when the file is created, before anything is written to it and before it has its name. A file that cannot be marked (a file system without extended attributes) is not saved: the command fails with `failed` (1), nothing is left of that file, and the files saved before it stay. `show --output FILE` marks its file the same way in every format (`--text`, `--html` and `--raw` all write what the sender sent). Elsewhere than macOS there is no such mark.

## Actions

`mark`, `move` and `delete` act on one or several messages, named by their ids (the ID column of `messages`, `id` in `messages --json`), of one account or of several:

```
mail-app mark --read 42 57
mail-app mark --flagged 42
mail-app move --to Archive/2026 42
mail-app move --role archive 42 1093      # each message to its own account's archive
mail-app delete 42
mail-app delete --trash Deleted 42        # an account whose server marks no Trash
mail-app delete --for-good 42 57          # 42 in the Trash: removed, no way back; 57 moves there
```

Each id is checked first: an unknown one fails the command (`notFound`, 1) and nothing is recorded. An id given twice counts once. `move --to PATH` needs the mailbox in every message's account (otherwise `notFound`, nothing recorded); `--role` takes each account's mailbox with that role.

An action is recorded on this device at once (the messages show it in `messages` straight away, decision 0020), and then sent. The command prints a summary ("Marked 2 messages read.", "Moved 1 message to Archive/2026.", "Moved 1 message to the Trash.", "Removed 1 message for good.", "Deleted 2 messages: 1 moved to the Trash, 1 removed for good.") and one line per account (with `delete`, the account's counts follow its address: "alice@example.com (1 moved to the Trash, 1 removed for good): sent to the server."):

- No other process syncs the data directory: the command takes the data directory's lock and sends the queue of each account of its messages before it exits: "alice@example.com: sent to the server." A move the server makes without naming the message's new UID stays partly queued until a sync of its target finds the message ("recorded; part of it is still queued ...").
- Another process holds the lock (for example a `sync --watch`, or `account add`): the command waits for it up to 2 seconds, then leaves the action queued: "alice@example.com: recorded, not sent yet: another mail-app process holds this data directory now. A sync that is running (for example with --watch) sends it; if none is, the next `mail-app sync`, action on this account or `mail-app status --send` does." Exit 0. The command cannot tell which process holds the lock: a `sync` sends the action (see [Data](#data)), the other commands do not. `status --send` says the same of the queue it could not send. In JSON the account's `result` is `leftForSyncingProcess`, a name kept from when only a sync was assumed to hold the lock.
- The server cannot be reached, a password is rejected or missing, and the like: the action stays queued, and the next `sync` (or action on the account, or `status --send`) sends it: "alice@example.com: recorded, not sent yet; ... Could not reach ...". Exit 0: the action is recorded and will be sent, so a queued action is not a failure of the command. The reason is in the line (`error` in JSON).
- The server refuses the action, or it cannot be applied (the message or a mailbox is gone): the action is undone on this device, and the command lists it with the message it concerns (id, mailbox, date, sender, subject) and why: "alice@example.com: the server could not apply 1 action, undone on this device:". Exit 1. The undone action stays in the report that `status` shows until `status --dismiss`.

An action that changes nothing (marking read a message that is read, moving a message to the mailbox it is in) records nothing: "Nothing to change."

**The Trash.** `delete` moves each message to its account's Trash: the mailbox the server marks as Trash (it always wins), or, when the server marks none, the mailbox chosen once with `--trash PATH`, which is remembered for the account (and forgotten when that mailbox disappears from the server). For an account whose server marks a Trash, `--trash` is not used, and a note says so. The inbox cannot be the Trash: `--trash INBOX` is refused with code `usage` (64), and nothing is recorded ("INBOX is the inbox of alice@example.com, which cannot be its Trash. ..."). A Trash that an earlier version let the inbox be counts as none, so `delete` asks for `--trash` again. Where the Trash cannot take a message (it is already in its account's Trash, or its account has none), deleting it removes it for good, so `delete` refuses unless `--for-good` confirms it, and nothing of the call is recorded (not even the choice of `--trash`): code `noTrash` (1) when an account has no Trash, otherwise `confirmationNeeded` (1). The refusal names the messages: "Deleting would remove for good message 42, already in the Trash of alice@example.com; message 7 of bob@example.com, which has no Trash (...). Nothing was changed. Pass --for-good to remove them for good (there is no way back); with it, message 57 still moves to the Trash. Or choose the Trash of an account without one with --trash PATH (...)." `--for-good` is that confirmation, not another action: with it, those messages are removed for good, and every other message of the call still moves to its Trash. The summary and each account's line say how many were moved and how many removed (`movedToTrash` and `removedForGood` in JSON).

A delete with `--for-good` that removes messages of an account without a Trash is recorded in two parts: the messages of accounts with a Trash first, then those removed for good. If the second part fails, or SIGINT or SIGTERM comes between the two, the first stays recorded and is sent; the summary and the account lines say what the first part did, and the command exits 1 (130 when interrupted). When SIGINT or SIGTERM came between the two parts or stopped the second before it was recorded, or the second part failed because one of its messages was no longer there, the command says which messages were not changed ("Not recorded: message 7. ..." on standard error, `error` and `notRecorded` in JSON). After any other failure (the local store busy or failing, the lock file unusable; a signal that comes while the second part waits for a busy store does not end the wait, which fails as busy), the command cannot tell whether the second part was recorded, so it says its messages may or may not have been ("May or may not have been recorded: message 7. ..." on standard error, `error` and `mayBeRecorded` in JSON); were they, they are removed for good and sent like any action.

**What `status` shows of them.** The PENDING column (`operations.pending` in JSON) counts each account's actions recorded and not yet confirmed by the server. Why they wait (a failed send) is known only to the process that tried to send them: another process, `status` included, sees the count but not the reason. `status --send` sends them now, as an action does, and says per account with a queue what came of it ("alice@example.com: the queue was sent to the server.", or "the queue could not be sent and waits for the next `mail-app sync` ... Could not reach ..."), with the reason when it fails (`operations.send` in JSON); while another process syncs, they are left to it. An account with an empty queue gets no line (`"result": "nothingToSend"` in JSON). The report of undone actions (`operations.undone`) lists each one with its message; `status --dismiss` removes from the report the entries it has just shown (of `--account` only, when given). `status` exits 0 whatever the send came to.

SIGINT or SIGTERM during an action, before it is recorded, fails it as interrupted (130) and records nothing; after it is recorded, it stops sending: what was not sent stays queued, the command says what came of it, and exits 130.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | Success (also: `sync --watch` stopped by SIGINT or SIGTERM). |
| 1 | Failure: the network, the server, the store, a full disk, an unknown account or message, another process using the data directory or keeping the database busy; with `sync --bodies`, a body download that did not complete (see [`sync` and bodies](#sync-and-bodies)); an action the server could not apply (undone), or `delete` refused (`noTrash`, `confirmationNeeded`). An action recorded and queued (not sent yet, or left to the syncing process) is not a failure: 0. |
| 2 | Needs attention: a rejected password, a missing credential, an untrusted certificate, something the server does not support, a Keychain that refuses access; with `sync --bodies`, also a password rejected during the body download. |
| 3 | `verify` found a mailbox that does not match the server. |
| 64 | Usage error (also: `show` refusing to write HTML or a raw message to a terminal without `--force`). |
| 130 | `sync` (one pass), `show`, `attachment`, an action or `status --send` interrupted; the next `sync` resumes (an action recorded before the interrupt stays queued). |

## JSON

With `--json`, a command prints one JSON document on standard output (pretty-printed, keys sorted), or, for `sync`, one JSON object per line. Dates are ISO 8601 in UTC. Optional fields are left out when they have no value, except `nextCursor`, which is `null` on the last page. Fields may be added in later versions; existing ones are not renamed or removed.

Errors go to standard error as one line, and the exit status is non-zero:

```json
{"error":{"code":"authenticationRejected","message":"Sign-in to imap.gmail.com:993 failed: ..."},"exitCode":2}
```

The error of `attachment save` also has `"saved"`, the files saved before it (see [Attachments](#attachments)).

Error codes: `usage`, `notFound`, `ambiguous`, `alreadyExists`, `authenticationRejected`, `credentialsMissing`, `network`, `certificate`, `unsupported`, `server`, `platformUnsupported`, `credentialStore`, `store`, `outOfSpace`, `busy`, `interrupted`, `failed`, `noTrash`, `confirmationNeeded`.

`network` covers failures that may pass: a connection that cannot be made or is lost ("Could not reach host:port: ... Check the host name, the port and the network connection."), a temporary error the server itself reported ("host:port was reached, but the server reported an error: ... This is usually temporary; try again later.", or "... but the server reported an error and ended the session (BYE): ...", without the advice about the connection), and, in `sync`, what the server sent that the client cannot take yet: headers too large or unreadable ("Some message headers in INBOX on host:port are too large or unreadable ..."; what arrived is stored, and the next sync goes on) or a mailbox list without an inbox ("host:port listed no mailboxes; nothing was changed locally, and the next sync asks again ..."). Only a failure of the connection is worded as one. `store`, `outOfSpace` and `busy` are failures on this device, never worded as network problems.

`account set-outgoing` uses the same codes for the outgoing server's check: a rejected user name or password is `authenticationRejected` (2); no password to send with, `credentialsMissing` (2); a credential store that cannot be read, `credentialStore` (2, naming the outgoing password when it was the separate outgoing password that could not be read); an untrusted certificate or a port that does not take the security mode, `certificate` (2); no STARTTLS offered with `--security starttls` (nothing is sent unencrypted), no way of signing in with a password, or settings that cannot be used, `unsupported` (2); a server that cannot be reached or refuses for now, `network` (1); a server that refuses for good, `server` (1).

An **account** object, used below:

```json
{"id": "UUID", "name": "Alice", "email": "alice@example.com", "provider": "gmail",
 "incoming": {"host": "imap.gmail.com", "port": 993, "security": "tls", "username": "alice@example.com"},
 "outgoing": {"host": "smtp.gmail.com", "port": 465, "security": "tls", "username": "alice@example.com"},
 "bodyRetentionDays": 90}
```

`provider` is one of `genericIMAP`, `gmail`, `iCloud`, `yandex`, `mailRu`, `fastmail` (others may appear). `security` is `tls`, `startTLS` or `none`. `outgoing` is `null` when not set (an account on a server without a preset). `bodyRetentionDays` is how many days of message bodies are kept, `null` when every body is (`all`). The presets' outgoing servers, from the providers' documentation for mail clients: Gmail `smtp.gmail.com` 465 TLS, iCloud `smtp.mail.me.com` 587 STARTTLS, Yandex `smtp.yandex.com` 465 TLS, Mail.ru `smtp.mail.ru` 465 TLS, Fastmail `smtp.fastmail.com` 465 TLS.

| Command | Document |
|---|---|
| `account add` | `{"account": account, "mailboxes": N}` (mailboxes the server listed) |
| `account list` | `{"accounts": [account]}`, each account with `"separateOutgoingPassword": true\|false` (whether a separate outgoing password is stored; left out when the credential store cannot be read or there is none on this platform; never the password) |
| `account remove` | `{"removed": account}` |
| `account set-password` | `{"account": account}` |
| `account set-outgoing` | `{"account": account, "sizeLimit"?: N}`: the account with its new `outgoing` and `separateOutgoingPassword` (as for `account list`), and the largest message the server takes, in bytes, when it announced one |
| `account set-retention` | `{"account": account}` (with the new `bodyRetentionDays`) |
| `status` | `{"accounts": [{"account", "state": "synced"\|"incomplete"\|"neverSynced", "mailboxes", "syncedMailboxes", "incompleteMailboxes", "messages", "unread", "bodies": bodies, "operations": {"pending", "send"?: {"result", "error"?}, "undone": [undone]}}], "interrupted"?, "dismissed"?}`: `send` and `interrupted` with `--send` (`result` as for an action, below, or `nothingToSend` for an empty queue), `dismissed` (how many undone actions were removed from the report) with `--dismiss` |
| `mark`, `move`, `delete` | `{"action": "markRead"\|"markUnread"\|"flag"\|"unflag"\|"move"\|"delete", "messages": [id], "operations": N, "interrupted": bool, "accounts": [{"account", "email", "result": "sent"\|"queued"\|"leftForSyncingProcess", "error"?, "undone": [undone], "movedToTrash"?, "removedForGood"?}], "error"?, "notRecorded"?, "mayBeRecorded"?}`: `operations` counts the operations recorded (0: nothing to change); `leftForSyncingProcess` means another process held the data directory, which may or may not be a sync (see [Actions](#actions)); an account's `error` (`{"code", "message"}`) says why a `queued` account's queue waits, when this process tried to send it; `undone` lists this call's actions the server could not apply (see [Actions](#actions)); with `delete`, `movedToTrash` and `removedForGood` count the account's messages; the top-level `error` says why the second part of a two-part delete failed, with `notRecorded` (ids) when its messages were not changed, or `mayBeRecorded` (ids) when they may or may not have been recorded (see [Actions](#actions)) |
| `mailboxes` | `{"accounts": [{"account", "mailboxes": [{"path", "role", "messages", "unread", "synced", "bodies": {"downloaded", "downloadedBytes"}}]}]}` |
| `messages` | `{"messages": [message], "nextCursor": "C" or null}` |
| `show --raw --json` | `{"message", "account", "mailbox", "uid"?, "size", "file", "fetched", "output"?}` (see [Showing a message](#showing-a-message)) |
| `show --json` (`--text`, `--html`) | the same, and `{"format", "subject"?, "from", "to", "cc", "date"?, "text"? \| "html", "remoteImages", "blockedRemoteImages", "attachments": [attachment]}` |
| `attachment list` | `{"message", "fetched", "attachments": [attachment]}`; an **attachment** is `{"index", "name"?, "saveAs", "type", "size"}` (see [Attachments](#attachments)) |
| `attachment save` | `{"message", "directory", "fetched", "saved": [{"index", "name"?, "saveAs", "type", "size", "file"}]}` |
| `verify` | `{"result": "match"\|"mismatch"\|"error", "deep": bool, "accounts": [{"account", "result", "error"?, "mailboxes": [{"path", "role", "result": "match"\|"mismatch", "localMessages"?, "serverMessages"?, "missingLocally"?, "extraLocally"?, "differences": [...]}]}]}` |

A **bodies** object, an account's message bodies in the local store: `{"queued", "queuedBytes"` (still to download in the background, inside the retention period; sizes as the headers declare them), `"downloaded", "downloadedBytes"` (stored on this device, inside the retention period or not), `"skippedLarge"` (inside the period, left for on demand because larger than 25 MB), `"failed"}` (inside the period, no longer tried by the background download: refused by the server, given up because the response carrying the body is too large for the client, or set aside for a day after repeated failures).

A **message**: `{"id"` (the message's reference for `show` and `attachment`: the local store's identifier, never reused, so an id names this message or, once the message is deleted locally, none), `"account" (ID), "mailbox" (path), "uid"? (absent while a move the user made is not yet resolved on the server: the message has no UID in its new mailbox until then), "date" (received), "sentDate"?, "from": [{"name"?, "address"}], "to": [...], "cc": [...], "subject"?, "flags": ["seen", "answered", "flagged", "deleted", "draft"], "keywords": [...], "size"?, "messageId"?}`.

An **undone** action: `{"id"` (the report entry's identifier), `"message"` (the message's id; its row may be gone), `"action": "markRead"|"markUnread"|"flag"|"unflag"|"setFlags"|"clearFlags"|"move"|"removeForGood"`, `"to"?` (with `move`: the target's path), `"flags"?` (with `setFlags`, `clearFlags`), `"reason": "refused"|"failed"|"messageGone"|"mailboxGone"|"mailboxReset"|"targetMailboxGone"`, `"mailbox"` (the message's mailbox when the action was taken), `"subject"?`, `"from": [{"name"?, "address"}]`, `"date"}` (received). In human output the same entry is a row of MESSAGE, ACTION, WHY, MAILBOX, DATE, FROM and SUBJECT.

Roles: `inbox`, `sent`, `drafts`, `trash`, `junk`, `archive`, `allMail`, `flagged`, `none`. Verify differences: `missingLocally`, `missingOnServer`, `countDiffers`, `validityDiffers`, `uidsDiffer` (deep only). `missingLocally` and `extraLocally` counts are given with `--deep`.

`sync --json` prints, as they happen:

- `{"type": "mailbox", "account", "email", "mailbox", "role", "result": "synced"|"failed"|"needsAttention", "error"?}`
- `{"type": "pass", "account", "email", "result": "ok"|"needsAttention"|"failed", "mailboxes", "messages", "unread", "error"?}` when an account's pass ends;
- with `--bodies` or `--watch`, after an account's first pass, `{"type": "bodies", "account", "email", "downloading": bool, "queued", "queuedBytes", "downloaded", "downloadedBytes", "skippedLarge", "failed", "completedRuns", "error"?}` when the background download starts or stops (`completedRuns` counts the times it went through its queue since the command started) or a storage problem appears or goes (`error`), and while it runs at most once a second;
- at the end of a one-pass sync, `{"type": "summary", "result": "ok"|"needsAttention"|"failed"|"interrupted", "exitCode", "accounts": [{"account", "email", "result", "mailboxes", "messages", "unread", "error"?, "bodies"}]}`, where `bodies` is a bodies object read from the store at the end and, with `--bodies`, also has `"result": "completed"|"incomplete"|"failed"|"notRun"|"interrupted"` and `"error"?`. Each account's own `result` stays that of its header pass; with `--bodies`, an `incomplete` or `failed` download makes the summary's `result` `failed` and `exitCode` 1, except a download stopped because the account needs attention, which makes them `needsAttention` and 2;
- when `--watch` is stopped, `{"type": "stopped"}`.

## Tests and the test credential store

Unit tests (`Tests/MailCLITests`) run every command in-process with captured output, an in-memory credential store and fake servers. The integration tests (`Tests/MailCLIIntegrationTests`, run by `scripts/integration.sh`) and `scripts/measure-first-sync.sh` run the built executable against a local Dovecot; they must not touch the user's Keychain, so they use a test credential store: a plain file named by `MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE`.

That store is fenced off from real use:

- It is compiled only into builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS`, which the two scripts make in build paths of their own (`.build/test-credentials`, `.build/measure`). Normal builds, debug (`swift build`, `swift test`) and release (`swift build -c release`) alike, contain neither the store nor the variable's name, so setting the variable does nothing there.
- Even in such a build it is used only when that clearly named variable is set to an absolute path, and every run that uses it prints a warning on standard error. The file is created owner-only (0600) from its first byte.
- Its own unit tests are compiled only with the flag, so `scripts/integration.sh` runs them.
