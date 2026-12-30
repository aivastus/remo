"""Interoperability and transport tests, no board or production keys needed."""
import hmac
import os
import socket
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import control_auth as auth
import fs3
import remo

KEY = b"k" * 32
BOOT = b"b" * 16
NONCE = b"c" * 16
STATUS = b"REMO\x01\x01\x00\x00"


def challenge():
    data = b"RN01" + struct.pack(">I", 1) + BOOT + NONCE
    return data + hmac.digest(KEY, b"hello" + data, "sha256")


def response(request, body):
    data = request[:16] + body
    return data + hmac.digest(KEY, b"reply" + BOOT + data, "sha256")


class ControlTests(unittest.TestCase):
    def test_wire_and_replay(self):
        session = auth.Session(KEY, NONCE, challenge())
        packet = session.seal(STATUS)
        self.assertEqual(packet[:16], struct.pack(">4sIQ", b"RN01", 1, 1))
        self.assertEqual(packet[16:-32], STATUS)
        self.assertEqual(packet[-32:], hmac.digest(KEY, b"request" + BOOT + packet[:-32], "sha256"))
        reply = response(packet, STATUS)
        self.assertIsNone(session.open(packet))
        self.assertIsNone(session.open(reply[:-1] + bytes([reply[-1] ^ 1])))
        self.assertEqual(session.open(reply), STATUS)
        self.assertIsNone(session.open(reply))
        self.assertEqual(len(session.seal(bytes(22 + fs3.FRAGMENT))), 1470)
        with self.assertRaises(ValueError):
            session.seal(bytes(1425))

    def test_burst(self):
        session = auth.Session(KEY, NONCE, challenge())
        packet = session.seal(b"REMO\x09\0\0\0" + struct.pack("<HH", 0, 2))
        a, b = [response(packet, b"REMO\x89\0\0\0" + bytes([i])) for i in (0, 1)]
        self.assertEqual(session.open(b), b[16:-32])
        self.assertIsNone(session.open(b))
        self.assertEqual(session.open(a), a[16:-32])
        self.assertFalse(session.pending)

    def test_failed_auth_never_falls_back(self):
        with patch.object(auth, "read_key", return_value=KEY), patch.object(socket, "socket") as sock:
            sock.return_value.recv.return_value = STATUS
            with self.assertRaises(TimeoutError):
                remo.send_cmd("127.0.0.1", 1)
            for call in sock.return_value.send.call_args_list:
                self.assertEqual(call.args[0][:8], b"RN01" + bytes(4))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "key"
            with patch.dict(os.environ, REMONET_KEY_FILE=str(path)):
                with self.assertRaises(FileNotFoundError):
                    auth.read_key()
                path.write_bytes(bytes(32))
                with self.assertRaises(ValueError):
                    auth.read_key()

    def test_tools(self):
        with patch.object(auth, "read_key", return_value=KEY), patch.object(socket, "socket") as sock, \
                patch.object(auth.secrets, "token_bytes", return_value=NONCE):
            peer = sock.return_value
            peer.gettimeout.return_value = 0.2
            def answer(_size):
                sent = peer.send.call_args.args[0]
                if sent == b"RN01" + bytes(4) + NONCE:
                    return challenge()
                self.assertEqual(sent[-32:], hmac.digest(KEY, b"request" + BOOT + sent[:-32], "sha256"))
                body = sent[16:-32]
                return response(sent, b"REMO" + bytes([body[4] | 128]) + body[5:8] + b"ok")
            peer.recv.side_effect = answer
            self.assertEqual(remo.send_cmd("127.0.0.1", 1)[8:], b"ok")
            self.assertEqual(fs3.Board("127.0.0.1").call(fs3.HEALTH), b"ok")
