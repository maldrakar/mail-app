#!/usr/bin/env bash
# Out-of-band changes to a running test server, independent of the IMAP library under test.
# The evaluation programs call it through $EVAL_CTL (which already contains DIR).
#
#   server-ctl.sh DIR deliver USER MAILBOX SUBJECT     append a small message (as an MTA would)
#   server-ctl.sh DIR flags-add USER MAILBOX FLAG UIDS add a flag, e.g. '\Flagged' 1:5
#   server-ctl.sh DIR expunge USER MAILBOX UIDS        expunge messages, e.g. 6:10
#   server-ctl.sh DIR status USER MAILBOX              print messages/uidnext/highestmodseq
#   server-ctl.sh DIR imap-signal SIGNAL               signal every imap session process (KILL, STOP, CONT)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
server="$here/../../scripts/mail-test-server.sh"
dir=$1
action=$2
shift 2

case "$action" in
  deliver)
    printf 'From: Deliverer <deliver@example.test>\r\nTo: %s@example.test\r\nSubject: %s\r\nMessage-ID: <%s-%s@example.test>\r\n\r\nDelivered while idling.\r\n' \
      "$1" "$3" "$RANDOM" "$$" | "$server" doveadm "$dir" save -u "$1" -m "$2"
    ;;
  flags-add) "$server" doveadm "$dir" flags add -u "$1" "$3" mailbox "$2" uid "$4" ;;
  expunge) "$server" doveadm "$dir" expunge -u "$1" mailbox "$2" uid "$3" ;;
  status) "$server" doveadm "$dir" mailbox status -u "$1" 'messages uidnext highestmodseq uidvalidity' "$2" ;;
  imap-signal) pkill "-$1" -f "dovecot-mailtest-$(basename "$dir")/imap\$" ;;
  *)
    echo "server-ctl: unknown action $action" >&2
    exit 2
    ;;
esac
