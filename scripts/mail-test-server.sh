#!/usr/bin/env bash
# Local mail test server: a throwaway Dovecot instance run as the current user, for integration
# tests. It serves IMAP and SMTP submission; mail submitted for a user lands in that user's INBOX.
#
# Requires Dovecot 2.4 from Homebrew (`brew install dovecot`), python3 (3.9 or later, standard
# library only), nc and an `openssl` binary (Homebrew's openssl@3, a Dovecot dependency, is
# preferred). No root, no system paths, no Docker. Tested with Dovecot 2.4.3 (macOS 27, Apple
# Silicon) and, before submission was added, 2.4.5 (GitHub's macOS 26 image, which CI used before
# the Xcode 27 image).
#
# TLS is terminated in front of Dovecot's plaintext ports, not by Dovecot: Dovecot 2.4.3 from
# Homebrew on macOS drops every TLS session (implicit TLS and STARTTLS) right after LOGIN, because
# its login process stops passing client data to the imap process. Its submission service does
# the same right after AUTH (checked with 2.4.3: the submission process logs "Connection closed
# (state=GREETING) in=0" and the client sees the connection close at its next command). Whether
# 2.4.5 still does was not tested. So Dovecot runs with ssl = no, and:
#   - IMAP over implicit TLS and SMTP over implicit TLS (as on port 465) go through
#     scripts/mail-test-tls-proxy.py, one instance each;
#   - SMTP with STARTTLS (as on port 587) goes through the starttls mode of
#     scripts/mail-test-smtp-relay.py, an SMTP-aware front that offers STARTTLS, refuses AUTH and
#     everything but EHLO, HELO, NOOP, RSET and QUIT before TLS, requires and checks a new EHLO
#     (or HELO) after the handshake, refuses a second STARTTLS, and passes everything else on.
# All three use the same per-run certificate. The harness does NOT exercise:
#   - IMAP STARTTLS (nothing advertises it);
#   - LOGINDISABLED, or anything else that depends on Dovecot knowing the session is TLS (Dovecot
#     sees a plaintext connection from 127.0.0.1);
#   - Dovecot's own TLS stack (clients talk to Python's ssl module);
#   - abrupt connection loss over TLS: when Dovecot drops a connection, the proxies pass on what it
#     sent last (a 421, say) and end the TLS session at once, cleanly with close_notify, without
#     waiting for the client to send anything.
#
# Submission: Dovecot's submission service needs a relay host; it forwards every message to the
# relay mode of scripts/mail-test-smtp-relay.py, which hands it to Dovecot's LMTP service (Unix
# socket run/lmtp), which stores it in the recipient's INBOX. Behaviour observed with Homebrew's
# Dovecot 2.4.3 only; CI installs whatever version Homebrew ships, so details (reply texts, the
# capability list) may differ there (scripts/integration.sh checks the starred items):
#   - EHLO with any argument, including `EHLO [127.0.0.1]`*, is accepted. The plaintext and
#     implicit-TLS ports offer 8BITMIME*, AUTH PLAIN LOGIN*, BURL imap, CHUNKING*,
#     ENHANCEDSTATUSCODES*, PIPELINING and SIZE <MAIL_TEST_SMTP_MAX_SIZE>*. Not offered: SMTPUTF8
#     (Homebrew's Dovecot is built without --enable-experimental-mail-utf8, which it needs), DSN,
#     STARTTLS. The STARTTLS port offers the same plus STARTTLS and minus AUTH before TLS*, and the
#     same as the others after TLS*. Before TLS it answers everything but EHLO, HELO, NOOP, RSET,
#     QUIT and STARTTLS with 530 5.7.0*. After the handshake the client must send EHLO again:
#     until it does, everything but EHLO, HELO, NOOP, RSET and QUIT is refused with 503 5.5.1*.
#     A second STARTTLS is refused with 503 5.5.1*.
#   - AUTH works without TLS on the plaintext port (localhost). A wrong password is refused at
#     AUTH with 535 5.7.8*, after Dovecot's failure delay (about 2 s). MAIL before AUTH: 530 5.7.0.
#   - The sender address is not checked against the logged-in user.
#   - A recipient's local part names the user and its domain is ignored: bob@example.test and
#     bob@anything reach bob. An unknown user is refused at RCPT with 550 5.1.1* (Dovecot's LMTP
#     refuses it; relay and submission pass the reply on). An address without a domain is refused
#     at RCPT with 501 5.5.4.
#   - A message of up to MAIL_TEST_SMTP_MAX_SIZE bytes (as sent, before Dovecot adds its Received
#     header) is accepted*. A larger one is refused with 552 5.2.3: at MAIL when the client declares
#     it with SIZE=*, otherwise after the data's final dot*.
#   - DATA and BDAT (CHUNKING) both work*; the message body arrives byte for byte*, including
#     8-bit lines, lines starting with a dot and lines longer than 64 KiB*. Delivery adds
#     Return-Path, Delivered-To and two Received headers at the top. Only CRLF "." CRLF ends the
#     data (a "." line with a bare LF does not), wherever the client's writes or TLS records split
#     it*.
#   - When Dovecot ends a session (421 4.3.2 when its process is terminated), the client gets the
#     421 and then the end of the stream on every port, without sending anything (STARTTLS port*).
#   - Unlike a real server: when a message has several recipients and LMTP fails to store it for
#     one of them after the data (a full or unwritable mailbox), the whole message is answered
#     with that recipient's error although the others already have it, so a client that retries
#     on a 4xx reply delivers duplicates to them. A real server answers per recipient or bounces.
#
# Usage:
#   [MAIL_TEST_SMTP_MAX_SIZE=bytes] scripts/mail-test-server.sh start
#       Creates a fresh directory mts.* (under $MAIL_TEST_SERVER_TMP, default /tmp; kept short
#       because Unix socket paths are limited to 104 bytes, and refused if too long), writes a
#       Dovecot config, a self-signed TLS certificate and two users into it, and starts the SMTP
#       relay, Dovecot, the two TLS proxies and the STARTTLS front, listening only on 127.0.0.1 on
#       free ports (plaintext IMAP, implicit-TLS IMAPS, plaintext submission, implicit-TLS
#       submission, STARTTLS submission, and the relay's). MAIL_TEST_SMTP_MAX_SIZE sets the
#       submission size limit in bytes (default 1048576). On success it prints shell-quoted
#       KEY='value' lines followed by one `export` line naming every key, and writes the same text
#       to $MAIL_TEST_SERVER_DIR/server.env, so a caller can do
#           eval "$(scripts/mail-test-server.sh start)"     # or: source "$dir/server.env"
#           ...
#           scripts/mail-test-server.sh stop                # uses the exported MAIL_TEST_SERVER_DIR
#       Keys:
#         MAIL_TEST_SERVER_DIR     the run directory; pass it to `stop`
#         MAIL_TEST_IMAP_HOST      always 127.0.0.1
#         MAIL_TEST_IMAP_PORT      plaintext IMAP (LOGIN allowed without TLS on localhost)
#         MAIL_TEST_IMAPS_PORT     IMAP over implicit TLS
#         MAIL_TEST_SMTP_HOST      always 127.0.0.1
#         MAIL_TEST_SMTP_PORT      plaintext submission (AUTH allowed without TLS on localhost)
#         MAIL_TEST_SMTPS_PORT     submission over implicit TLS (as on port 465)
#         MAIL_TEST_SMTP_STARTTLS_PORT   submission with STARTTLS required (as on port 587)
#         MAIL_TEST_SMTP_MAX_SIZE  the SIZE limit in bytes (largest message accepted)
#         MAIL_TEST_TLS_CERT       PEM of the self-signed server certificate (CN=localhost,
#                                  SAN localhost and 127.0.0.1, EKU serverAuth, which Apple's
#                                  TLS stack requires); trust it as the only anchor
#         MAIL_TEST_USER1, MAIL_TEST_PASSWORD1, MAIL_TEST_ADDRESS1, MAIL_TEST_MAILDIR1
#                                  first user (alice, alice@example.test)
#         MAIL_TEST_USER2, MAIL_TEST_PASSWORD2, MAIL_TEST_ADDRESS2, MAIL_TEST_MAILDIR2
#                                  second user (bob, bob@example.test)
#         MAIL_TEST_DOVECOT_CONF   the config file, for `doveadm -c` if a test needs it
#       Mail storage is Maildir. Every user has INBOX plus Drafts, Sent, Trash and Junk carrying
#       SPECIAL-USE flags. Messages may be written straight into a MAILDIR*/cur directory before the
#       mailbox is first opened. Logs are in $MAIL_TEST_SERVER_DIR/log/ (dovecot.log and one
#       NAME.log per Python helper: tls-proxy, smtps-proxy, smtp-starttls, smtp-relay).
#       On failure it prints the Dovecot log and config to stderr, removes everything it created and
#       exits 1. Interrupted by SIGINT, SIGTERM or SIGHUP at any moment, it removes everything it
#       created and exits 130, 143 or 129.
#
#   scripts/mail-test-server.sh stop [DIR]
#       Stops the instance in DIR (default: $MAIL_TEST_SERVER_DIR) and removes DIR. DIR is resolved
#       to its physical path first (so /tmp/mts.X and /private/tmp/mts.X are the same). It refuses,
#       with exit 1 and nothing killed or removed, unless DIR is a run directory made by `start`: its
#       name matches mts.* and it holds the marker file .mail-test-server-run, owned by the current
#       user, whose content is the marker token and DIR's physical path. Processes are found through
#       Dovecot's run/master.pid and the Python helpers' run/NAME.pid (each checked against the
#       process's command line), with a command-line match as a fallback. DIR is removed only once
#       none of them is left; otherwise stop exits 1 and keeps DIR. A DIR that does not exist counts
#       as already stopped: a note on stderr and exit 0, so stop is safe to call twice.
#
#   scripts/mail-test-server.sh doveadm DIR ARGS...
#       Runs `doveadm -c DIR/dovecot.conf ARGS...` against the instance (for example to deliver a
#       message with `save` or to inspect a mailbox).
#
# Process groups: Dovecot daemonizes and each Python helper detaches into its own session, so none
# dies with the caller's process group (a Ctrl-C or a SIGTERM to the group stops only the caller).
# A server lives until `stop`; callers run it on exit, as scripts/integration.sh does.
#
# Every run uses its own directory, ports and instance name, so several instances can run at once.
set -euo pipefail

DOVECOT_PREFIX="${DOVECOT_PREFIX:-$(brew --prefix dovecot 2>/dev/null || echo /opt/homebrew/opt/dovecot)}"
DOVECOT="$DOVECOT_PREFIX/sbin/dovecot"
DOVEADM="$DOVECOT_PREFIX/bin/doveadm"
DOVECONF="$DOVECOT_PREFIX/bin/doveconf"
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TLS_PROXY="$SCRIPTS/mail-test-tls-proxy.py"
SMTP_HELPER="$SCRIPTS/mail-test-smtp-relay.py"
# The Python helpers, by the name of their run/NAME.pid, run/NAME.port and log/NAME.log files.
HELPERS="tls-proxy smtps-proxy smtp-starttls smtp-relay"
DEFAULT_SMTP_MAX_SIZE=1048576
TESTED_DOVECOT_VERSIONS="2.4.3 and 2.4.5"

# Written by `start` before anything else; `stop` touches nothing without it.
MARKER_NAME=.mail-test-server-run
MARKER_TOKEN="mail-test-server run directory v1"
# The longest Unix socket Dovecot creates under base_dir, relative to the run directory, plus slack.
SOCKET_SUFFIX_RESERVE=40

die() {
  echo "mail-test-server: $*" >&2
  exit 1
}

find_openssl() {
  local candidate
  for candidate in "$(brew --prefix openssl@3 2>/dev/null)/bin/openssl" "$(command -v openssl || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

# Every missing tool gets its own message; then exit 1 if any was missing.
check_prerequisites() {
  local missing=0 tool version
  if [ ! -x "$DOVECOT" ]; then
    echo "mail-test-server: Dovecot not found at $DOVECOT. Install it with: brew install dovecot" >&2
    missing=1
  fi
  if ! find_openssl >/dev/null; then
    echo "mail-test-server: no openssl binary found. Install it with: brew install openssl@3" >&2
    missing=1
  fi
  for tool in python3 nc pgrep ps; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "mail-test-server: $tool is required but was not found on PATH" >&2
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] || exit 1
  version=$("$DOVECOT" --version 2>/dev/null | cut -d' ' -f1)
  case "$version" in
    2.4.*) ;;
    *) die "Dovecot 2.4.x is required (found '${version:-unknown}' at $DOVECOT); the config uses 2.4 syntax. Tested with $TESTED_DOVECOT_VERSIONS." ;;
  esac
}

# The physical path of an existing directory, or failure.
canonical_dir() {
  (cd "$1" 2>/dev/null && pwd -P)
}

# Prints why DIR (a physical path) is not a run directory made by `start`; prints nothing if it is.
run_dir_problem() {
  local dir=$1 marker="$1/$MARKER_NAME"
  case "$(basename "$dir")" in
    mts.?*) ;;
    *)
      echo "its name does not match mts.*"
      return 0
      ;;
  esac
  if [ -L "$marker" ] || [ ! -f "$marker" ]; then
    echo "it has no $MARKER_NAME marker file"
  elif [ ! -O "$marker" ]; then
    echo "its marker file belongs to another user"
  elif [ "$(sed -n 1p "$marker")" != "$MARKER_TOKEN" ] || [ "$(sed -n 2p "$marker")" != "$dir" ]; then
    echo "its marker file does not name this directory"
  fi
}

# DIR with every extended-regex metacharacter escaped, for pgrep -f.
regex_escape() {
  printf '%s' "$1" | sed 's/[][\.*^$+?(){}|/]/\\&/g'
}

# All PIDs of the process tree rooted at $1 (inclusive).
process_tree() {
  local pid=$1 child
  echo "$pid"
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    process_tree "$child"
  done
}

# The PID in FILE if that process is alive and its command line contains TEXT.
pid_from_file() {
  local pid
  [ -f "$1" ] || return 0
  pid=$(tr -cd '0-9' 2>/dev/null <"$1" || true)
  [ -n "$pid" ] || return 0
  case "$(ps -o command= -p "$pid" 2>/dev/null || true)" in
    *"$2"*) echo "$pid" ;;
  esac
}

# Every live process of the instance in DIR (a physical path), one per line, sorted.
instance_pids() {
  local dir=$1 re name_re master helper
  re=$(regex_escape "$dir")
  name_re=$(regex_escape "dovecot-mailtest-$(basename "$dir")/")
  {
    # The master, from its pid file and, as a fallback, from its command line (which names this
    # run's config); its children through the tree and, if they outlived it, by the instance name
    # in their process title.
    for master in $(pid_from_file "$dir/run/master.pid" " -c $dir/dovecot.conf") \
      $(pgrep -f "sbin/dovecot -c $re/dovecot\.conf" 2>/dev/null || true); do
      process_tree "$master"
    done
    pgrep -f "$name_re" 2>/dev/null || true
    for helper in $HELPERS; do
      pid_from_file "$dir/run/$helper.pid" "$dir/run/$helper.port"
    done
    pgrep -f "$re/run/(${HELPERS// /|})\.port" 2>/dev/null || true
  } | sort -un
}

# Terminates every process of the instance in DIR and waits until none is left. Returns 1, after
# listing the survivors, if some are still alive after SIGKILL.
kill_instance() {
  local dir=$1 pids signal attempt
  for signal in TERM KILL; do
    pids=$(instance_pids "$dir" | tr '\n' ' ')
    [ -n "${pids// /}" ] || return 0
    # shellcheck disable=SC2086
    kill "-$signal" $pids 2>/dev/null || true
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      sleep 0.1
      # Looked up again each time: a dying master can briefly spawn a new child.
      pids=$(instance_pids "$dir" | tr '\n' ' ')
      [ -n "${pids// /}" ] || return 0
    done
  done
  echo "mail-test-server: processes of $dir still running after SIGKILL:" >&2
  # shellcheck disable=SC2086
  ps -o pid=,command= -p ${pids// /,} >&2 || true
  return 1
}

# Removes a verified run directory. A dying process can still create files for a moment; retry once.
remove_run_dir() {
  rm -rf "$1" 2>/dev/null || {
    sleep 0.5
    rm -rf "$1"
  }
}

cmd_stop() {
  local given=${1:-${MAIL_TEST_SERVER_DIR:-}} dir problem
  [ -n "$given" ] || die "stop: no directory given and MAIL_TEST_SERVER_DIR is not set"
  if [ ! -e "$given" ] && [ ! -L "$given" ]; then
    echo "mail-test-server: stop: $given does not exist; nothing to stop" >&2
    return 0
  fi
  dir=$(canonical_dir "$given") || die "stop: cannot resolve $given to a directory; nothing was stopped or removed"
  problem=$(run_dir_problem "$dir")
  [ "$given" = "$dir" ] || given="$given ($dir)"
  [ -z "$problem" ] ||
    die "stop: refusing to touch $given: $problem. Only directories created by '$0 start' are stopped and removed; nothing was stopped or removed."
  kill_instance "$dir" || die "stop: could not stop every process of $dir; the directory was kept"
  remove_run_dir "$dir"
}

write_config() {
  local dir=$1 imap_port=$2 submission_port=$3 relay_port=$4 max_size=$5
  cat >"$dir/dovecot.conf" <<EOF
dovecot_config_version = 2.4.3
dovecot_storage_version = 2.4.3

instance_name = mailtest-$(basename "$dir")
base_dir = "$dir/run"
state_dir = "$dir/state"
log_path = "$dir/log/dovecot.log"
info_log_path = "$dir/log/dovecot.log"
debug_log_path = "$dir/log/dovecot.log"

# Run every process as the current user: no root, no dovecot/dovenull system users.
default_internal_user = $(id -un)
default_internal_group = $(id -gn)
default_login_user = $(id -un)

protocols = imap submission lmtp
listen = 127.0.0.1
hostname = localhost

auth_allow_cleartext = yes
auth_mechanisms = plain login

passdb passwd-file {
  passwd_file_path = "$dir/users"
}
userdb passwd-file {
  passwd_file_path = "$dir/users"
}

mail_driver = maildir
mail_path = ~/Maildir
mail_fsync = never
mail_max_userip_connections = 200
# Recent macOS rejects setrlimit(RLIMIT_DATA) below a large threshold (EINVAL for 256M, the
# default) and "unlimited" (EPERM); without this every service fails at startup.
default_vsz_limit = 1T
# Without kqueue/inotify support Dovecot polls; keep IDLE notifications quick for tests.
mailbox_idle_check_interval = 1s

namespace inbox {
  inbox = yes
  separator = /
  mailbox Drafts {
    special_use = \\Drafts
    auto = subscribe
  }
  mailbox Sent {
    special_use = \\Sent
    auto = subscribe
  }
  mailbox Trash {
    special_use = \\Trash
    auto = subscribe
  }
  mailbox Junk {
    special_use = \\Junk
    auto = subscribe
  }
}

# Submission forwards every message to mail-test-smtp-relay.py, which hands it to LMTP.
submission_relay_host = 127.0.0.1
submission_relay_port = $relay_port
submission_max_mail_size = $max_size
# Users are bare names: LMTP drops the domain of a recipient address.
protocol lmtp {
  auth_username_format = %{user | username | lower}
}

# TLS is terminated by mail-test-tls-proxy.py and mail-test-smtp-relay.py (see the top of this
# script).
ssl = no

service imap-login {
  chroot =
  inet_listener imap {
    port = $imap_port
  }
}
service submission-login {
  chroot =
  inet_listener submission {
    port = $submission_port
  }
  inet_listener submissions {
    port = 0
  }
}
service anvil {
  chroot =
}
EOF
}

write_users() {
  local dir=$1 uid gid name
  uid=$(id -u)
  gid=$(id -g)
  : >"$dir/users"
  for name in alice bob; do
    mkdir -p "$dir/home/$name/Maildir/cur" "$dir/home/$name/Maildir/new" "$dir/home/$name/Maildir/tmp"
    echo "$name:{PLAIN}$name-password:$uid:$gid::$dir/home/$name::" >>"$dir/users"
  done
  chmod 600 "$dir/users"
}

write_certificate() {
  local dir=$1 openssl
  openssl=$(find_openssl) || return 1
  mkdir -p "$dir/tls"
  "$openssl" req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" -addext "extendedKeyUsage=serverAuth" \
    -keyout "$dir/tls/key.pem" -out "$dir/tls/cert.pem" >"$dir/log/openssl.log" 2>&1 ||
    {
      cat "$dir/log/openssl.log" >&2
      return 1
    }
  chmod 600 "$dir/tls/key.pem"
}

print_diagnostics() {
  local dir=$1
  {
    echo "---- mail-test-server diagnostics for $dir ----"
    echo "dovecot: $("$DOVECOT" --version 2>&1 || true) at $DOVECOT"
    echo "user: $(id)"
    echo "---- $dir/log/dovecot.log (last 60 lines) ----"
    tail -n 60 "$dir/log/dovecot.log" 2>/dev/null || echo "(no log)"
    echo "---- $dir/log/start.log ----"
    cat "$dir/log/start.log" 2>/dev/null || echo "(no start log)"
    for helper in $HELPERS; do
      echo "---- $dir/log/$helper.log ----"
      cat "$dir/log/$helper.log" 2>/dev/null || echo "(no log)"
    done
    echo "---- doveconf -n ----"
    "$DOVECONF" -c "$dir/dovecot.conf" -n 2>&1 || true
    echo "---- processes ----"
    pgrep -fl dovecot || echo "(none)"
    echo "---- end diagnostics ----"
  } >&2
}

# A port nobody listens on. A race with another process remains; `start` retries on bind errors.
random_free_port() {
  local port tries=0
  while [ $tries -lt 50 ]; do
    port=$((20000 + RANDOM % 40000))
    if ! nc -z 127.0.0.1 "$port" >/dev/null 2>&1; then
      echo "$port"
      return
    fi
    tries=$((tries + 1))
  done
  die "could not find a free port"
}

port_open() {
  nc -z 127.0.0.1 "$1" >/dev/null 2>&1
}

# True if an IMAP greeting arrives within 2 s (bash /dev/tcp: macOS nc can hang despite -w).
greeting_ok() {
  (
    exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 1
    IFS= read -r -t 2 line <&3 || exit 1
    printf 'a LOGOUT\r\n' >&3
    exec 3<&-
    case "$line" in "* OK"*) exit 0 ;; *) exit 1 ;; esac
  ) 2>/dev/null
}

# True if an SMTP greeting arrives within 2 s.
smtp_greeting_ok() {
  (
    exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 1
    IFS= read -r -t 2 line <&3 || exit 1
    printf 'QUIT\r\n' >&3
    exec 3<&-
    case "$line" in "220 "*) exit 0 ;; *) exit 1 ;; esac
  ) 2>/dev/null
}

# Starts the Python helper NAME (one of $HELPERS) with ARGS followed by its port file, and prints
# the port it listens on (each helper binds a free port itself).
start_helper() {
  local dir=$1 name=$2 waited=0
  shift 2
  rm -f "$dir/run/$name.port"
  python3 -I "$@" "$dir/run/$name.port" </dev/null >"$dir/log/$name.log" 2>&1 &
  echo "$!" >"$dir/run/$name.pid"
  while [ ! -s "$dir/run/$name.port" ]; do
    [ $waited -lt 50 ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  port_open "$(cat "$dir/run/$name.port")" || return 1
  cat "$dir/run/$name.port"
}

# The port of the helper NAME in DIR if it is running.
running_helper_port() {
  [ -n "$(pid_from_file "$1/run/$2.pid" "$1/run/$2.port")" ] && [ -s "$1/run/$2.port" ] &&
    cat "$1/run/$2.port"
}

# KEY='value', quoted so that both `source` and `eval` restore the value exactly.
env_line() {
  printf "%s='%s'\n" "$1" "$(printf '%s' "$2" | sed "s/'/'\\\\''/g")"
}

# State for the cleanup of an interrupted or failed start (see start_cleanup).
START_CANDIDATE=""
START_DIR=""
START_DONE=0

# EXIT trap of `start`: unless start finished, remove whatever it created. Works at every moment:
# before the directory exists, after mkdir but before the marker (the directory is still empty),
# and after the marker (a full stop).
start_cleanup() {
  local status=$?
  trap '' INT TERM HUP
  if [ "$START_DONE" -eq 0 ]; then
    if [ -n "$START_DIR" ]; then
      if [ -f "$START_DIR/$MARKER_NAME" ]; then
        (cmd_stop "$START_DIR") >/dev/null || status=1
      else
        rmdir "$START_DIR" 2>/dev/null || true
      fi
    elif [ -n "$START_CANDIDATE" ]; then
      # mkdir may have succeeded just before the signal; rmdir removes only an empty directory.
      rmdir "$START_CANDIDATE" 2>/dev/null || true
    fi
    [ "$status" -ne 0 ] || status=1
  fi
  exit "$status"
}

cmd_start() {
  local root dir attempt imap_port imaps_port submission_port smtps_port starttls_port relay_port waited
  local suffix max_size=${MAIL_TEST_SMTP_MAX_SIZE:-$DEFAULT_SMTP_MAX_SIZE}

  trap start_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  check_prerequisites
  case "$max_size" in
    "" | 0* | *[!0-9]* | ???????????*)
      die "MAIL_TEST_SMTP_MAX_SIZE: '$max_size' is not a number of bytes from 1 to 9999999999"
      ;;
  esac
  root=${MAIL_TEST_SERVER_TMP:-/tmp}
  root=$(canonical_dir "$root") || die "MAIL_TEST_SERVER_TMP: ${MAIL_TEST_SERVER_TMP:-/tmp} is not a directory"
  case "$root" in
    *[!A-Za-z0-9\ ._/+@,-]*)
      die "MAIL_TEST_SERVER_TMP: '$root' contains characters the Dovecot config cannot hold; use a path made of letters, digits, spaces and . _ / + @ , -"
      ;;
  esac
  # Unix socket paths are limited to 104 bytes on macOS.
  if [ $((${#root} + 13 + SOCKET_SUFFIX_RESERVE)) -gt 103 ]; then
    die "MAIL_TEST_SERVER_TMP: '$root' is too long (${#root} bytes); Dovecot's Unix socket paths under it would exceed 104 bytes. Use a path of at most $((103 - 13 - SOCKET_SUFFIX_RESERVE)) bytes, such as /tmp."
  fi

  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    printf -v suffix '%04x%04x' "$RANDOM" "$RANDOM"
    START_CANDIDATE="$root/mts.$suffix"
    if mkdir -m 700 "$START_CANDIDATE" 2>/dev/null; then
      START_DIR=$START_CANDIDATE
      break
    fi
  done
  [ -n "$START_DIR" ] || die "cannot create a directory under $root"
  dir=$START_DIR
  # First thing in the new directory: the marker that lets stop (and this script's cleanup) act on it.
  printf '%s\n%s\n' "$MARKER_TOKEN" "$dir" >"$dir/$MARKER_NAME"

  mkdir -p "$dir/run" "$dir/state" "$dir/log"
  write_users "$dir"
  write_certificate "$dir" || die "could not generate the TLS certificate"

  for attempt in 1 2 3 4 5; do
    # Started before Dovecot, whose config names its port; started again after a retry stopped it.
    if ! relay_port=$(running_helper_port "$dir" smtp-relay) &&
      ! relay_port=$(start_helper "$dir" smtp-relay "$SMTP_HELPER" relay "$dir/run/lmtp"); then
      print_diagnostics "$dir"
      die "the SMTP relay did not start"
    fi
    imap_port=$(random_free_port)
    submission_port=$(random_free_port)
    [ "$submission_port" != "$imap_port" ] || continue
    write_config "$dir" "$imap_port" "$submission_port" "$relay_port" "$max_size"
    : >"$dir/log/dovecot.log"
    if ! "$DOVECOT" -c "$dir/dovecot.conf" >"$dir/log/start.log" 2>&1; then
      if grep -q "Address already in use" "$dir/log/start.log" "$dir/log/dovecot.log" 2>/dev/null; then
        continue
      fi
      print_diagnostics "$dir"
      die "dovecot failed to start (see diagnostics above)"
    fi
    # Ready means the login process answers with a greeting, not just that the master listens.
    waited=0
    while [ $waited -lt 100 ]; do
      if greeting_ok "$imap_port" && smtp_greeting_ok "$submission_port"; then
        break
      fi
      if [ -z "$(instance_pids "$dir")" ]; then
        break
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
    if greeting_ok "$imap_port" && smtp_greeting_ok "$submission_port"; then
      if ! imaps_port=$(start_helper "$dir" tls-proxy "$TLS_PROXY" "$dir/tls/cert.pem" "$dir/tls/key.pem" \
        "$imap_port"); then
        print_diagnostics "$dir"
        die "the TLS proxy did not start"
      fi
      if ! smtps_port=$(start_helper "$dir" smtps-proxy "$TLS_PROXY" "$dir/tls/cert.pem" \
        "$dir/tls/key.pem" "$submission_port"); then
        print_diagnostics "$dir"
        die "the SMTP TLS proxy did not start"
      fi
      if ! starttls_port=$(start_helper "$dir" smtp-starttls "$SMTP_HELPER" starttls "$dir/tls/cert.pem" \
        "$dir/tls/key.pem" "$submission_port"); then
        print_diagnostics "$dir"
        die "the SMTP STARTTLS front did not start"
      fi
      {
        env_line MAIL_TEST_SERVER_DIR "$dir"
        env_line MAIL_TEST_IMAP_HOST 127.0.0.1
        env_line MAIL_TEST_IMAP_PORT "$imap_port"
        env_line MAIL_TEST_IMAPS_PORT "$imaps_port"
        env_line MAIL_TEST_SMTP_HOST 127.0.0.1
        env_line MAIL_TEST_SMTP_PORT "$submission_port"
        env_line MAIL_TEST_SMTPS_PORT "$smtps_port"
        env_line MAIL_TEST_SMTP_STARTTLS_PORT "$starttls_port"
        env_line MAIL_TEST_SMTP_MAX_SIZE "$max_size"
        env_line MAIL_TEST_TLS_CERT "$dir/tls/cert.pem"
        env_line MAIL_TEST_USER1 alice
        env_line MAIL_TEST_PASSWORD1 alice-password
        env_line MAIL_TEST_ADDRESS1 alice@example.test
        env_line MAIL_TEST_MAILDIR1 "$dir/home/alice/Maildir"
        env_line MAIL_TEST_USER2 bob
        env_line MAIL_TEST_PASSWORD2 bob-password
        env_line MAIL_TEST_ADDRESS2 bob@example.test
        env_line MAIL_TEST_MAILDIR2 "$dir/home/bob/Maildir"
        env_line MAIL_TEST_DOVECOT_CONF "$dir/dovecot.conf"
        echo "export MAIL_TEST_SERVER_DIR MAIL_TEST_IMAP_HOST MAIL_TEST_IMAP_PORT MAIL_TEST_IMAPS_PORT" \
          "MAIL_TEST_SMTP_HOST MAIL_TEST_SMTP_PORT MAIL_TEST_SMTPS_PORT MAIL_TEST_SMTP_STARTTLS_PORT" \
          "MAIL_TEST_SMTP_MAX_SIZE MAIL_TEST_TLS_CERT MAIL_TEST_USER1 MAIL_TEST_PASSWORD1" \
          "MAIL_TEST_ADDRESS1 MAIL_TEST_MAILDIR1 MAIL_TEST_USER2 MAIL_TEST_PASSWORD2 MAIL_TEST_ADDRESS2" \
          "MAIL_TEST_MAILDIR2 MAIL_TEST_DOVECOT_CONF"
      } >"$dir/server.env"
      # Printed before START_DONE is set: interrupted while printing, start still cleans up and
      # exits non-zero, so a caller never keeps the details of a server that was stopped.
      cat "$dir/server.env"
      START_DONE=1
      trap - EXIT INT TERM HUP
      return 0
    fi
    if grep -q "Address already in use" "$dir/log/dovecot.log" 2>/dev/null; then
      kill_instance "$dir" || die "could not stop Dovecot before retrying on another port"
      continue
    fi
    print_diagnostics "$dir"
    die "dovecot did not answer with an IMAP greeting on port $imap_port and an SMTP greeting on port $submission_port within 10 s"
  done
  print_diagnostics "$dir"
  die "could not bind free ports after 5 attempts"
}

case "${1:-}" in
  start) cmd_start ;;
  stop) cmd_stop "${2:-}" ;;
  doveadm)
    [ -n "${2:-}" ] || die "doveadm: usage: $0 doveadm DIR ARGS..."
    dir=$2
    shift 2
    exec "$DOVEADM" -c "$dir/dovecot.conf" "$@"
    ;;
  *)
    sed -n '2,/^set -euo/p' "$0" | sed '$d' >&2
    exit 2
    ;;
esac
