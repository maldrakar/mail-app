"""Implicit-TLS front for the local test mail server (started by scripts/mail-test-server.sh,
once for IMAP and once for SMTP submission).

Usage: python3 -I mail-test-tls-proxy.py CERT KEY TARGET_PORT PORT_FILE

Listens on a free port on 127.0.0.1 (written to PORT_FILE), terminates TLS with CERT/KEY and
forwards the plaintext to 127.0.0.1:TARGET_PORT. It exists because Dovecot 2.4.3 from Homebrew on
macOS drops every TLS session (implicit TLS and STARTTLS) right after login: the login process's
TLS proxy stops passing client data to the imap or submission process. One thread per
connection; test use only.

It detaches into its own session at start, so it does not die with the caller's process group; it
is stopped by `mail-test-server.sh stop`, and exits by itself once PORT_FILE disappears (its run
directory was removed). Clients see a clean TLS close (close_notify) even when Dovecot drops the
connection abruptly, so abrupt connection loss over TLS is not exercised through it.
"""

import os
import select
import socket
import ssl
import sys
import threading
import time


def relay(tls, upstream):
    try:
        while True:
            if tls.pending():
                readable = [tls]
            else:
                readable, _, _ = select.select([tls, upstream], [], [])
            if tls in readable:
                data = tls.recv(65536)
                if not data:
                    break
                upstream.sendall(data)
            if upstream in readable:
                data = upstream.recv(65536)
                if not data:
                    break
                tls.sendall(data)
    except (OSError, ssl.SSLError):
        pass
    finally:
        # Send close_notify so clients see a clean TLS shutdown, without waiting for theirs:
        # on a non-blocking socket unwrap() sends ours, then raises SSLWantReadError at once.
        try:
            tls.settimeout(0)
            tls.unwrap()
        except (OSError, ssl.SSLError, ValueError):
            pass
        for sock in (tls, upstream):
            try:
                sock.close()
            except OSError:
                pass


def handle(context, client, target_port):
    try:
        tls = context.wrap_socket(client, server_side=True)
    except (OSError, ssl.SSLError):
        client.close()
        return
    try:
        upstream = socket.create_connection(("127.0.0.1", target_port))
    except OSError:
        tls.close()
        return
    relay(tls, upstream)


def exit_when_removed(port_file):
    while os.path.exists(port_file):
        time.sleep(1)
    os._exit(0)


def main():
    cert, key, target_port, port_file = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    os.setsid()  # leave the caller's process group and session
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server = socket.socket()
    server.bind(("127.0.0.1", 0))
    server.listen(64)
    with open(port_file + ".tmp", "w") as handle_file:
        handle_file.write(str(server.getsockname()[1]))
    os.rename(port_file + ".tmp", port_file)
    threading.Thread(target=exit_when_removed, args=(port_file,), daemon=True).start()
    while True:
        client, _ = server.accept()
        threading.Thread(target=handle, args=(context, client, target_port), daemon=True).start()


if __name__ == "__main__":
    main()
