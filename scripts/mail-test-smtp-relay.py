"""SMTP helpers for the local test mail server (started by scripts/mail-test-server.sh).

Usage:
  python3 -I mail-test-smtp-relay.py relay LMTP_SOCKET PORT_FILE
  python3 -I mail-test-smtp-relay.py starttls CERT KEY TARGET_PORT PORT_FILE

Each mode listens on a free port on 127.0.0.1 only (written to PORT_FILE). Standard library only
(Python 3.9 or later); one thread per connection; test use only.

relay: Dovecot's submission service does not deliver mail itself; it forwards every message to a
relay host over SMTP. This is that relay. It turns each SMTP session into an LMTP session with
Dovecot's LMTP service on the Unix socket LMTP_SOCKET, so a message submitted for bob lands in
bob's INBOX. MAIL, RCPT and RSET are passed to LMTP as they come and LMTP's reply is passed back,
so an unknown recipient is refused at RCPT by Dovecot's LMTP (550 5.1.1), and the submission
service passes that reply on to its client. The message data (already dot-stuffed) is passed on
byte for byte. LMTP answers DATA once per accepted recipient; the relay answers 250 if every
recipient was delivered, otherwise with the first failure, although the other recipients have
the message (a real server answers per recipient or bounces; a client that retries on such a 4xx
delivers duplicates to them).

CHUNKING is never advertised, and BDAT is not implemented. To a relay that advertises CHUNKING,
Dovecot 2.4.3's submission service sends every message with BDAT, even when its own client used
DATA (seen in its relay rawlog: `BDAT 280 LAST` followed by exactly 280 bytes, neither
dot-stuffed nor ended by a "." line), and then waits for the reply. A relay that reads a BDAT
chunk like DATA, up to a "." line, waits for a line that never comes while Dovecot waits for its
reply: both hang until Dovecot's relay command timeout (5 minutes). Without CHUNKING here,
Dovecot relays with DATA; it still offers CHUNKING to its own clients and turns their BDAT into
DATA, so nothing is lost.

starttls: an SMTP front that offers STARTTLS (as on port 587) in front of Dovecot's plaintext
submission port TARGET_PORT. Dovecot's own TLS cannot be used (see scripts/mail-test-server.sh).
Before TLS it passes on the greeting and the replies to EHLO, HELO, NOOP, RSET and QUIT, adds
STARTTLS to the EHLO reply and removes AUTH from it, and answers every other command with
530 5.7.0. On STARTTLS it answers 220, discards anything the client sent after the STARTTLS line
before the handshake (RFC 3207), and does the TLS handshake with CERT/KEY. After the handshake
the client must send EHLO (or HELO) again, as RFC 3207 section 4.2 requires and real servers
check: until it does, the front answers everything but EHLO, HELO, NOOP, RSET and QUIT with
503 5.5.1 itself. Dovecot, which still holds the EHLO from before TLS, would otherwise accept AUTH
and MAIL. Dovecot's reply to the new EHLO offers AUTH and no STARTTLS; a second STARTTLS gets
503 5.5.1 from the front. From then on the front passes each command to Dovecot and its reply
back, one at a time, along with SASL responses, message data and BDAT chunks. Dovecot sees a
plaintext connection from 127.0.0.1, so it does not know the session is TLS.

Both modes detach into their own session at start, so they do not die with the caller's process
group; they are stopped by `mail-test-server.sh stop`, and exit by themselves once PORT_FILE
disappears (their run directory was removed).
"""

import os
import socket
import socketserver
import ssl
import sys
import threading
import time

HOSTNAME = "relay.mail-test.localhost"
RELAY_CAPABILITIES = ["PIPELINING", "8BITMIME", "ENHANCEDSTATUSCODES", "SMTPUTF8"]
# Generous: a session left open by a client that went away ends on its own.
SESSION_TIMEOUT = 300
MAX_LINE = 65536
# What the STARTTLS front accepts before TLS, and after TLS until the client has sent EHLO again.
GREETING_VERBS = (b"EHLO", b"HELO", b"NOOP", b"RSET", b"QUIT")


class LineReader:
    """Reads CRLF lines from a socket without reading ahead into a file object, so that the
    bytes not yet consumed stay visible (and can be discarded or passed on)."""

    def __init__(self, sock):
        self.sock = sock
        self.buffer = b""

    def line(self):
        while b"\n" not in self.buffer:
            if len(self.buffer) > MAX_LINE:
                raise OSError("line too long")
            data = self.sock.recv(65536)
            if not data:
                raise OSError("connection closed")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line + b"\n"

    def piece(self):
        """The rest of the current line including its LF, or as much of it as has arrived: a
        line of any length comes as one or more pieces, and only the last ends in LF."""
        if not self.buffer:
            self.buffer = self.sock.recv(65536)
            if not self.buffer:
                raise OSError("connection closed")
        end = self.buffer.find(b"\n") + 1 or len(self.buffer)
        piece, self.buffer = self.buffer[:end], self.buffer[end:]
        return piece

    def exactly(self, size):
        """Yields the next SIZE bytes in pieces."""
        while size > 0:
            if not self.buffer:
                self.buffer = self.sock.recv(65536)
                if not self.buffer:
                    raise OSError("connection closed")
            piece, self.buffer = self.buffer[:size], self.buffer[size:]
            size -= len(piece)
            yield piece

    def reply(self):
        """One possibly multi-line SMTP reply: (code, [lines without CRLF])."""
        lines = []
        while True:
            line = self.line().rstrip(b"\r\n")
            lines.append(line)
            if len(line) < 4 or line[3:4] != b"-":
                try:
                    return int(line[:3]), lines
                except ValueError:
                    raise OSError("malformed reply: %r" % line)


def reply_bytes(lines):
    """A reply from lines whose code is already present; fixes the continuation markers."""
    out = b""
    for index, line in enumerate(lines):
        marker = b" " if index == len(lines) - 1 else b"-"
        out += line[:3] + marker + line[4:] + b"\r\n"
    return out


def close_all(*closables):
    for closable in closables:
        try:
            closable.close()
        except OSError:
            pass


# ---- relay ----


class LMTPClient:
    """A minimal LMTP session with Dovecot over a Unix socket."""

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(SESSION_TIMEOUT)
        self.sock.connect(path)
        self.reader = LineReader(self.sock)
        self.reader.reply()  # greeting
        code, lines = self.command(b"LHLO " + HOSTNAME.encode("ascii"))
        if code != 250:
            raise OSError("LMTP refused LHLO: %r" % lines)

    def command(self, line):
        self.sock.sendall(line + b"\r\n")
        return self.reader.reply()

    def close(self):
        try:
            self.sock.sendall(b"QUIT\r\n")
        except OSError:
            pass
        close_all(self.sock)


class RelaySession(socketserver.StreamRequestHandler):
    timeout = SESSION_TIMEOUT

    def send(self, data):
        self.wfile.write(data if isinstance(data, bytes) else data.encode("ascii"))
        self.wfile.flush()

    def handle(self):
        self.lmtp = None
        self.recipients = 0  # recipients LMTP accepted in this transaction
        self.in_transaction = False
        try:
            self.send("220 %s ESMTP test relay\r\n" % HOSTNAME)
            while True:
                line = self.rfile.readline(MAX_LINE)
                if not line.endswith(b"\n"):
                    return
                if not self.dispatch(line.rstrip(b"\r\n")):
                    return
        except (OSError, ValueError):
            pass
        finally:
            if self.lmtp is not None:
                self.lmtp.close()

    def dispatch(self, line):
        verb = line.split(b" ", 1)[0].upper()
        if verb == b"EHLO":
            self.reset()
            lines = [b"250 " + item.encode("ascii") for item in [HOSTNAME] + RELAY_CAPABILITIES]
            self.send(reply_bytes(lines))
        elif verb == b"HELO":
            self.reset()
            self.send("250 %s\r\n" % HOSTNAME)
        elif verb == b"MAIL":
            if self.in_transaction:
                self.send("503 5.5.1 MAIL already given\r\n")
                return True
            if self.lmtp is None:
                try:
                    self.lmtp = LMTPClient(self.server.lmtp_socket)
                except OSError as error:
                    self.send("451 4.4.0 cannot reach LMTP: %s\r\n" % error)
                    return True
            code, lines = self.lmtp.command(line)
            self.in_transaction = code == 250
            self.recipients = 0
            self.send(reply_bytes(lines))
        elif verb == b"RCPT":
            if not self.in_transaction:
                self.send("503 5.5.1 MAIL first\r\n")
                return True
            code, lines = self.lmtp.command(line)
            if 200 <= code < 300:
                self.recipients += 1
            self.send(reply_bytes(lines))
        elif verb == b"DATA":
            self.data()
        elif verb == b"RSET":
            self.reset()
            self.send("250 2.0.0 OK\r\n")
        elif verb == b"NOOP":
            self.send("250 2.0.0 OK\r\n")
        elif verb == b"QUIT":
            self.send("221 2.0.0 Bye\r\n")
            return False
        else:  # BDAT included: CHUNKING is never advertised (see the top of this file)
            self.send("502 5.5.1 command not implemented\r\n")
        return True

    def reset(self):
        if self.lmtp is not None and self.in_transaction:
            self.lmtp.command(b"RSET")
        self.in_transaction = False
        self.recipients = 0

    def data(self):
        if not self.in_transaction or self.recipients == 0:
            self.send("503 5.5.1 no valid recipients\r\n")
            return
        code, lines = self.lmtp.command(b"DATA")
        if code != 354:
            self.send(reply_bytes(lines))
            self.reset()
            return
        self.send("354 End data with <CR><LF>.<CR><LF>\r\n")
        # Dot-stuffed on both sides: passed on unchanged up to and including the "." line. A line
        # longer than MAX_LINE comes in pieces; only a whole line can end the data.
        at_line_start = True
        while True:
            piece = self.rfile.readline(MAX_LINE)
            if not piece:
                raise OSError("client closed the connection during DATA")
            self.lmtp.sock.sendall(piece)
            if at_line_start and piece in (b".\r\n", b".\n"):
                break
            at_line_start = piece.endswith(b"\n")
        failure = None
        for _ in range(self.recipients):
            code, lines = self.lmtp.reader.reply()
            if failure is None and not 200 <= code < 300:
                failure = lines
        self.in_transaction = False
        self.recipients = 0
        self.send("250 2.0.0 OK delivered\r\n" if failure is None else reply_bytes(failure))


# ---- starttls ----


def ehlo_with_starttls(lines):
    """Dovecot's EHLO reply without AUTH, with STARTTLS."""
    kept = [line for line in lines if not line[4:].upper().startswith((b"AUTH ", b"AUTH="))]
    kept = [line for line in kept if line[4:].upper() != b"AUTH"]
    return reply_bytes(kept + [b"250 STARTTLS"])


class StartTLSSession(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        client.settimeout(SESSION_TIMEOUT)
        try:
            upstream = socket.create_connection(("127.0.0.1", self.server.target_port), SESSION_TIMEOUT)
        except OSError:
            client.sendall(b"421 4.3.0 submission service unavailable\r\n")
            return
        try:
            self.session(client, upstream)
        except (OSError, ssl.SSLError):
            pass
        finally:
            close_all(client, upstream)

    def session(self, client, upstream):
        from_client, self.from_upstream = LineReader(client), LineReader(upstream)
        self.upstream = upstream
        _, greeting = self.from_upstream.reply()
        client.sendall(reply_bytes(greeting))
        while True:
            line = from_client.line()
            command = line.rstrip(b"\r\n")
            verb = command.split(b" ", 1)[0].upper()
            if verb == b"STARTTLS":
                if command.upper() == b"STARTTLS":
                    break
                client.sendall(b"501 5.5.4 STARTTLS takes no parameters\r\n")
            elif verb in GREETING_VERBS:
                code, lines = self.ask(line)
                if verb == b"EHLO" and code == 250:
                    client.sendall(ehlo_with_starttls(lines))
                else:
                    client.sendall(reply_bytes(lines))
                if verb == b"QUIT":
                    return
            else:
                client.sendall(b"530 5.7.0 Must issue a STARTTLS command first\r\n")
        client.sendall(b"220 2.0.0 Ready to start TLS\r\n")
        from_client.buffer = b""  # commands pipelined after STARTTLS are discarded (RFC 3207)
        client.settimeout(30)
        tls = self.server.context.wrap_socket(client, server_side=True)
        tls.settimeout(SESSION_TIMEOUT)
        try:
            self.after_tls(tls, LineReader(tls))
        finally:
            try:  # close_notify, so clients see a clean TLS shutdown
                tls.settimeout(1)
                tls.unwrap()
            except (OSError, ssl.SSLError, ValueError):
                pass
            close_all(tls)

    def ask(self, line):
        """Sends one line to Dovecot and returns its reply."""
        self.upstream.sendall(line)
        return self.from_upstream.reply()

    def after_tls(self, tls, from_client):
        """One command at a time: each is passed on and its reply awaited before the next is read
        (pipelined commands wait in the buffer), so the front always knows what comes next: a
        command, a SASL response, message data or a BDAT chunk."""
        greeted = False
        while True:
            line = from_client.line()
            command = line.rstrip(b"\r\n")
            verb = command.split(b" ", 1)[0].upper()
            if verb == b"STARTTLS":
                tls.sendall(b"503 5.5.1 TLS is already active\r\n")
                continue
            if not greeted and verb not in GREETING_VERBS:
                # RFC 3207 4.2: the session starts afresh after TLS, so EHLO must come again.
                tls.sendall(b"503 5.5.1 Send EHLO or HELO first: STARTTLS reset the session\r\n")
                continue
            if verb == b"BDAT":
                self.upstream.sendall(line)
                fields = command.split()
                size = int(fields[1]) if len(fields) > 1 and fields[1].isdigit() else 0
                for piece in from_client.exactly(size):
                    self.upstream.sendall(piece)
                tls.sendall(reply_bytes(self.from_upstream.reply()[1]))
                continue
            code, lines = self.ask(line)
            tls.sendall(reply_bytes(lines))
            if verb in (b"EHLO", b"HELO") and code == 250:
                greeted = True
            elif verb == b"QUIT":
                return
            elif verb == b"AUTH":
                while code == 334:
                    code, lines = self.ask(from_client.line())
                    tls.sendall(reply_bytes(lines))
            elif verb == b"DATA" and code == 354:
                # Passed on unchanged up to and including the "." line (a whole line only).
                at_line_start = True
                while True:
                    piece = from_client.piece()
                    self.upstream.sendall(piece)
                    if at_line_start and piece in (b".\r\n", b".\n"):
                        break
                    at_line_start = piece.endswith(b"\n")
                tls.sendall(reply_bytes(self.from_upstream.reply()[1]))


# ---- common ----


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    request_queue_size = 64


def exit_when_removed(port_file):
    while os.path.exists(port_file):
        time.sleep(1)
    os._exit(0)


def serve(server, port_file):
    with open(port_file + ".tmp", "w") as handle_file:
        handle_file.write(str(server.server_address[1]))
    os.rename(port_file + ".tmp", port_file)
    threading.Thread(target=exit_when_removed, args=(port_file,), daemon=True).start()
    server.serve_forever()


def main():
    mode, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 else ("", [])
    if mode == "relay" and len(args) == 2:
        os.setsid()  # leave the caller's process group and session
        server = Server(("127.0.0.1", 0), RelaySession)
        server.lmtp_socket = args[0]
        serve(server, args[1])
    elif mode == "starttls" and len(args) == 4:
        os.setsid()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args[0], args[1])
        server = Server(("127.0.0.1", 0), StartTLSSession)
        server.target_port = int(args[2])
        server.context = context
        serve(server, args[3])
    else:
        sys.exit(__doc__.split("\n\n")[1])


if __name__ == "__main__":
    main()
