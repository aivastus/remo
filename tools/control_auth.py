"""Authenticated REMO-NET transport. Discovery beacons are always public."""
import hmac
import os
from pathlib import Path
import secrets
import socket
import struct
import time

DEFAULT_KEY = Path(__file__).resolve().parents[1] / ".remox" / "remonet.key"
HEADER = struct.Struct("!4sIQ")
MAGIC = b"RN01"


def read_key():
    configured = os.environ.get("REMONET_KEY_FILE")
    path = Path(configured) if configured is not None else DEFAULT_KEY
    try:
        key = path.read_bytes()
    except FileNotFoundError:
        if configured is not None:
            raise
        return None  # Legacy boards and explicit -Ddev-lan builds only.
    if len(key) != 32 or not any(key):
        raise ValueError(f"{path} must contain a 32-byte random binary key")
    return key


class Session:
    def __init__(self, key, challenge, reply):
        if (len(reply) != 72 or reply[:4] != MAGIC or reply[24:40] != challenge
                or not hmac.compare_digest(reply[40:], hmac.digest(key, b"hello" + reply[:40], "sha256"))):
            raise ValueError("Invalid REMO-NET handshake")
        self.key = key
        self.session = int.from_bytes(reply[4:8], "big")
        self.boot = reply[8:24]
        self.counter = 0
        self.pending = {}

    def seal(self, data):
        if len(data) > 1424:
            raise ValueError("REMO-NET payload exceeds Ethernet MTU")
        self.counter += 1
        header = HEADER.pack(MAGIC, self.session, self.counter)
        packet = header + data
        # A video burst returns up to sixteen distinct replies to one request.
        count = 1
        if data[4:5] == b"\x09" and len(data) >= 12:
            count = max(1, min(16, int.from_bytes(data[10:12], "little")))
        if len(self.pending) >= 64:
            del self.pending[next(iter(self.pending))]
        self.pending[header] = (count, set())
        return packet + hmac.digest(self.key, b"request" + self.boot + packet, "sha256")

    def open(self, packet):
        header, tag = packet[:16], packet[-32:]
        if not 56 <= len(packet) <= 1472 or header not in self.pending:
            return None
        expected = hmac.digest(self.key, b"reply" + self.boot + packet[:-32], "sha256")
        if not hmac.compare_digest(tag, expected):
            return None
        count, received = self.pending[header]
        if tag in received:
            return None
        received.add(tag)
        if len(received) == count:
            del self.pending[header]
        return packet[16:-32]


class ControlSocket:
    """One connected UDP peer. A configured key never falls back to plaintext."""
    def __init__(self, ip, port):
        key = read_key()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.session = None
        try:
            self.sock.connect((ip, port))
            if key is not None:
                challenge = secrets.token_bytes(16)
                self.sock.settimeout(0.35)
                for _ in range(4):
                    self.sock.send(MAGIC + bytes(4) + challenge)
                    try:
                        self.session = Session(key, challenge, self.sock.recv(1500))
                        break
                    except (socket.timeout, ValueError):
                        continue
                else:
                    raise TimeoutError("REMO-NET handshake failed: check board, firmware and REMONET_KEY_FILE")
        except BaseException:
            self.close()
            raise

    def close(self):
        self.sock.close()

    def settimeout(self, value):
        self.sock.settimeout(value)

    def setsockopt(self, *args):
        self.sock.setsockopt(*args)

    def send(self, data):
        self.sock.send(self.session.seal(data) if self.session else data)

    def recv(self, size):
        if self.session is None:
            return self.sock.recv(size)
        timeout = self.sock.gettimeout()
        deadline = time.monotonic() + timeout
        try:
            while True:
                data = self.session.open(self.sock.recv(1500))
                if data is not None:
                    return data[:size]
                left = deadline - time.monotonic()
                if left <= 0:
                    raise socket.timeout()
                self.sock.settimeout(left)
        finally:
            self.sock.settimeout(timeout)
