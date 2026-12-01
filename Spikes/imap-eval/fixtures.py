"""Seed the evaluation mailboxes straight into the test server's Maildirs (before first access).

Usage: python3 -I fixtures.py ALICE_MAILDIR BOB_MAILDIR

alice/INBOX  10,000 small messages (every fifth is multipart/alternative, every third is \\Seen)
alice/Sync   100 small messages, mutated by the sync, store and move checks
alice/Big    one message of about 20 MB (text part plus a base64 attachment)
bob/INBOX    empty; the IDLE check delivers into it
"""

import base64
import os
import sys
import time

BASE_TIME = 1_780_000_000  # 2026-05-28, so INTERNALDATE values are stable and distinct


def small_message(index, mailbox):
    subject = f"{mailbox} message {index}"
    headers = (
        f"From: Sender {index % 37} <sender{index % 37}@example.test>\r\n"
        f"To: Alice <alice@example.test>\r\n"
        f"Cc: Carol <carol@example.test>\r\n"
        f"Subject: {subject}\r\n"
        f"Date: Thu, 28 May 2026 12:{index % 60:02d}:00 +0000\r\n"
        f"Message-ID: <{mailbox.lower()}-{index}@example.test>\r\n"
        f"MIME-Version: 1.0\r\n"
    )
    text = ("Line of text for the evaluation message number %d.\r\n" % index) * 8
    if index % 5 == 0:
        return (
            headers
            + 'Content-Type: multipart/alternative; boundary="b1"\r\n\r\n'
            + "--b1\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
            + text
            + "--b1\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
            + "<p>"
            + text
            + "</p>\r\n--b1--\r\n"
        ).encode()
    return (headers + "Content-Type: text/plain; charset=utf-8\r\n\r\n" + text).encode()


def big_message():
    payload = os.urandom(15 * 1024 * 1024)
    encoded = base64.encodebytes(payload).replace(b"\n", b"\r\n")
    return (
        b"From: Big <big@example.test>\r\nTo: Alice <alice@example.test>\r\n"
        b"Subject: Big message\r\nDate: Thu, 28 May 2026 12:00:00 +0000\r\n"
        b"Message-ID: <big@example.test>\r\nMIME-Version: 1.0\r\n"
        b'Content-Type: multipart/mixed; boundary="big"\r\n\r\n'
        b"--big\r\nContent-Type: text/plain\r\n\r\nSee attachment.\r\n"
        b'--big\r\nContent-Type: application/octet-stream; name="blob.bin"\r\n'
        b"Content-Transfer-Encoding: base64\r\n\r\n" + encoded + b"--big--\r\n"
    )


def write(maildir, folder, index, data, seen):
    directory = maildir if folder == "INBOX" else os.path.join(maildir, "." + folder)
    for sub in ("cur", "new", "tmp"):
        os.makedirs(os.path.join(directory, sub), exist_ok=True)
    name = f"{BASE_TIME + index}.M{index}P1.eval,S={len(data)}:2,{'S' if seen else ''}"
    path = os.path.join(directory, "cur", name)
    with open(path, "wb") as handle:
        handle.write(data)
    stamp = BASE_TIME + index * 60
    os.utime(path, (stamp, stamp))


def main():
    alice, bob = sys.argv[1], sys.argv[2]
    started = time.time()
    for index in range(1, 10_001):
        write(alice, "INBOX", index, small_message(index, "INBOX"), index % 3 == 0)
    for index in range(1, 101):
        write(alice, "Sync", index, small_message(index, "Sync"), False)
    write(alice, "Big", 1, big_message(), False)
    os.makedirs(os.path.join(bob, "cur"), exist_ok=True)
    print(f"fixtures: seeded in {time.time() - started:.1f} s")


if __name__ == "__main__":
    main()
