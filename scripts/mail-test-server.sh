#!/usr/bin/env bash
# Local IMAP test server: a throwaway Dovecot instance run as the current user, for integration tests.
#
# Requires Dovecot 2.4 from Homebrew (`brew install dovecot`), an `openssl` binary (Homebrew's
# openssl@3, a Dovecot dependency, is preferred) and python3. No root, no system paths, no Docker.
#
# TLS is terminated by scripts/mail-test-tls-proxy.py in front of Dovecot's plaintext port, not by
# Dovecot: Dovecot 2.4.3 from Homebrew on macOS drops every TLS session (implicit TLS and STARTTLS)
# right after LOGIN, because its login process stops passing client data to the imap process. So
# Dovecot runs with ssl = no and advertises no STARTTLS.
#
# Usage:
#   scripts/mail-test-server.sh start
#       Creates a fresh directory (under $MAIL_TEST_SERVER_TMP, default /tmp; kept short because
#       Unix socket paths are limited to 104 bytes), writes a Dovecot config, a self-signed TLS
#       certificate and two users into it, and starts Dovecot plus the TLS proxy listening only on
#       127.0.0.1 on two free ports (plaintext IMAP and implicit-TLS IMAPS). On success it prints KEY=value lines to stdout
#       and writes the same lines to $MAIL_TEST_SERVER_DIR/server.env, so a caller can do
#           eval "$(scripts/mail-test-server.sh start)"     # or: source "$dir/server.env"
#       Keys:
#         MAIL_TEST_SERVER_DIR     the run directory; pass it to `stop`
#         MAIL_TEST_IMAP_HOST      always 127.0.0.1
#         MAIL_TEST_IMAP_PORT      plaintext IMAP (LOGIN allowed without TLS on localhost)
#         MAIL_TEST_IMAPS_PORT     IMAP over implicit TLS
#         MAIL_TEST_TLS_CERT       PEM of the self-signed server certificate (CN=localhost,
#                                  SAN localhost and 127.0.0.1, EKU serverAuth, which Apple's
#                                  TLS stack requires); trust it as the only anchor
#         MAIL_TEST_USER1, MAIL_TEST_PASSWORD1, MAIL_TEST_MAILDIR1   first user (alice)
#         MAIL_TEST_USER2, MAIL_TEST_PASSWORD2, MAIL_TEST_MAILDIR2   second user (bob)
#         MAIL_TEST_DOVECOT_CONF   the config file, for `doveadm -c` if a test needs it
#       Mail storage is Maildir. Every user has INBOX plus Drafts, Sent, Trash and Junk carrying
#       SPECIAL-USE flags. Messages may be written straight into a MAILDIR*/cur directory before the
#       mailbox is first opened. Logs are in $MAIL_TEST_SERVER_DIR/log/ (dovecot.log, tls-proxy.log).
#       On failure it prints the Dovecot log and config to stderr, removes the directory and exits 1.
#
#   scripts/mail-test-server.sh stop [DIR]
#       Stops the instance in DIR (default: $MAIL_TEST_SERVER_DIR), kills any of its processes still
#       alive, and removes DIR. Safe to call twice; exits 1 only if a process could not be killed.
#
#   scripts/mail-test-server.sh doveadm DIR ARGS...
#       Runs `doveadm -c DIR/dovecot.conf ARGS...` against the instance (for example to deliver a
#       message with `save` or to inspect a mailbox).
#
# Every run uses its own directory, ports and instance name, so several instances can run at once.
set -euo pipefail

DOVECOT_PREFIX="${DOVECOT_PREFIX:-$(brew --prefix dovecot 2>/dev/null || echo /opt/homebrew/opt/dovecot)}"
DOVECOT="$DOVECOT_PREFIX/sbin/dovecot"
DOVEADM="$DOVECOT_PREFIX/bin/doveadm"
DOVECONF="$DOVECOT_PREFIX/bin/doveconf"
TLS_PROXY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mail-test-tls-proxy.py"

die() {
  echo "mail-test-server: $*" >&2
  exit 1
}

find_openssl() {
  local candidate
  for candidate in "$(brew --prefix openssl@3 2>/dev/null)/bin/openssl" "$(command -v openssl || true)"; do
    if [ -x "$candidate" ]; then
      echo "$candidate"
      return
    fi
  done
  die "no openssl binary found (brew install openssl@3)"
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

# All PIDs of the process tree rooted at $1 (inclusive).
process_tree() {
  local pid=$1 child
  echo "$pid"
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    process_tree "$child"
  done
}

alive_pids() {
  local p
  for p in "$@"; do
    if kill -0 "$p" 2>/dev/null; then
      echo "$p"
    fi
  done
}

instance_pids() {
  local dir=$1 master
  # The master's command line names this run's config; its children are found through the tree
  # and, if they outlived the master, by the instance name in their process title.
  for master in $(pgrep -f "$DOVECOT -c $dir/dovecot.conf" 2>/dev/null || true); do
    process_tree "$master"
  done
  pgrep -f "dovecot-mailtest-$(basename "$dir")/" 2>/dev/null || true
  pgrep -f "$dir/run/tls-proxy.port" 2>/dev/null || true
}

write_config() {
  local dir=$1 imap_port=$2
  cat >"$dir/dovecot.conf" <<EOF
dovecot_config_version = 2.4.3
dovecot_storage_version = 2.4.3

instance_name = mailtest-$(basename "$dir")
base_dir = $dir/run
state_dir = $dir/state
log_path = $dir/log/dovecot.log
info_log_path = $dir/log/dovecot.log
debug_log_path = $dir/log/dovecot.log

# Run every process as the current user: no root, no dovecot/dovenull system users.
default_internal_user = $(id -un)
default_internal_group = $(id -gn)
default_login_user = $(id -un)

protocols = imap
listen = 127.0.0.1

auth_allow_cleartext = yes
auth_mechanisms = plain login

passdb passwd-file {
  passwd_file_path = $dir/users
}
userdb passwd-file {
  passwd_file_path = $dir/users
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

# TLS is terminated by mail-test-tls-proxy.py (see the top of this script).
ssl = no

service imap-login {
  chroot =
  inet_listener imap {
    port = $imap_port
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
  openssl=$(find_openssl)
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
    echo "---- $dir/log/tls-proxy.log ----"
    cat "$dir/log/tls-proxy.log" 2>/dev/null || echo "(no TLS proxy log)"
    echo "---- doveconf -n ----"
    "$DOVECONF" -c "$dir/dovecot.conf" -n 2>&1 || true
    echo "---- processes ----"
    pgrep -fl dovecot || echo "(none)"
    echo "---- end diagnostics ----"
  } >&2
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

cmd_stop() {
  local dir=${1:-${MAIL_TEST_SERVER_DIR:-}} pids attempt
  [ -n "$dir" ] || die "stop: no directory given and MAIL_TEST_SERVER_DIR is not set"
  [ -d "$dir" ] || return 0
  [ -f "$dir/dovecot.conf" ] || die "stop: $dir does not look like a mail-test-server directory"
  pids=$(instance_pids "$dir" | sort -u | tr '\n' ' ')
  if [ -n "${pids// /}" ]; then
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      # shellcheck disable=SC2086
      pids=$(alive_pids $pids | tr '\n' ' ')
      [ -z "${pids// /}" ] && break
      sleep 0.2
    done
    if [ -n "${pids// /}" ]; then
      # shellcheck disable=SC2086
      kill -KILL $pids 2>/dev/null || true
      sleep 0.2
      for p in $pids; do
        if kill -0 "$p" 2>/dev/null; then
          echo "mail-test-server: process $p survived SIGKILL" >&2
          return 1
        fi
      done
    fi
  fi
  # A dying process can still create files for a moment; retry once.
  rm -rf "$dir" 2>/dev/null || {
    sleep 0.5
    rm -rf "$dir"
  }
}

cmd_start() {
  [ -x "$DOVECOT" ] || die "Dovecot not found at $DOVECOT. Install it with: brew install dovecot"
  local version
  version=$("$DOVECOT" --version 2>/dev/null | cut -d' ' -f1)
  case "$version" in
    2.4.*) ;;
    *) die "Dovecot 2.4 is required (found '$version' at $DOVECOT); the config uses 2.4 syntax" ;;
  esac
  command -v nc >/dev/null || die "nc (netcat) is required"
  command -v python3 >/dev/null || die "python3 is required (for the TLS proxy)"

  local root=${MAIL_TEST_SERVER_TMP:-/tmp} dir attempt imap_port imaps_port waited
  dir=$(mktemp -d "$root/mts.XXXXXX") || die "cannot create a directory under $root"
  dir=$(cd "$dir" && pwd -P)
  # Interrupted while starting: leave nothing behind.
  trap 'cmd_stop "$dir" >/dev/null 2>&1 || true; exit 130' INT TERM
  mkdir -p "$dir/run" "$dir/state" "$dir/log"
  write_users "$dir"
  write_certificate "$dir" || {
    rm -rf "$dir"
    die "could not generate the TLS certificate"
  }

  for attempt in 1 2 3 4 5; do
    imap_port=$(random_free_port)
    write_config "$dir" "$imap_port"
    : >"$dir/log/dovecot.log"
    if ! "$DOVECOT" -c "$dir/dovecot.conf" >"$dir/log/start.log" 2>&1; then
      if grep -q "Address already in use" "$dir/log/start.log" "$dir/log/dovecot.log" 2>/dev/null; then
        continue
      fi
      print_diagnostics "$dir"
      cmd_stop "$dir" || true
      die "dovecot failed to start (see diagnostics above)"
    fi
    # Ready means the login process answers with a greeting, not just that the master listens.
    waited=0
    while [ $waited -lt 100 ]; do
      if greeting_ok "$imap_port"; then
        break
      fi
      if [ -z "$(instance_pids "$dir")" ]; then
        break
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
    if greeting_ok "$imap_port"; then
      if ! imaps_port=$(start_tls_proxy "$dir" "$imap_port"); then
        print_diagnostics "$dir"
        cmd_stop "$dir" || true
        die "the TLS proxy did not start"
      fi
      {
        echo "MAIL_TEST_SERVER_DIR=$dir"
        echo "MAIL_TEST_IMAP_HOST=127.0.0.1"
        echo "MAIL_TEST_IMAP_PORT=$imap_port"
        echo "MAIL_TEST_IMAPS_PORT=$imaps_port"
        echo "MAIL_TEST_TLS_CERT=$dir/tls/cert.pem"
        echo "MAIL_TEST_USER1=alice"
        echo "MAIL_TEST_PASSWORD1=alice-password"
        echo "MAIL_TEST_MAILDIR1=$dir/home/alice/Maildir"
        echo "MAIL_TEST_USER2=bob"
        echo "MAIL_TEST_PASSWORD2=bob-password"
        echo "MAIL_TEST_MAILDIR2=$dir/home/bob/Maildir"
        echo "MAIL_TEST_DOVECOT_CONF=$dir/dovecot.conf"
      } >"$dir/server.env"
      trap - INT TERM
      cat "$dir/server.env"
      return 0
    fi
    if grep -q "Address already in use" "$dir/log/dovecot.log" 2>/dev/null; then
      cmd_stop_processes_only "$dir"
      continue
    fi
    print_diagnostics "$dir"
    cmd_stop "$dir" || true
    die "dovecot did not answer with an IMAP greeting on port $imap_port within 10 s"
  done
  print_diagnostics "$dir"
  cmd_stop "$dir" || true
  die "could not bind free ports after 5 attempts"
}

# Starts the TLS proxy in front of Dovecot's plaintext port and prints the port it listens on.
start_tls_proxy() {
  local dir=$1 imap_port=$2 waited=0
  python3 -I "$TLS_PROXY" "$dir/tls/cert.pem" "$dir/tls/key.pem" "$imap_port" "$dir/run/tls-proxy.port" \
    </dev/null >"$dir/log/tls-proxy.log" 2>&1 &
  while [ ! -s "$dir/run/tls-proxy.port" ]; do
    [ $waited -lt 50 ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  port_open "$(cat "$dir/run/tls-proxy.port")" || return 1
  cat "$dir/run/tls-proxy.port"
}

# Kill the instance's processes but keep its directory (used between port retries).
cmd_stop_processes_only() {
  local dir=$1 pids
  pids=$(instance_pids "$dir" | sort -u | tr '\n' ' ')
  if [ -n "${pids// /}" ]; then
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null || true
  fi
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
