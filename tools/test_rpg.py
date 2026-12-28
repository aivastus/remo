"""Small generated fixtures for the host package format. No game data needed."""
import random
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import Mock
import zlib
import fs3
import rpg


class PackageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        base = root / "data"
        base.mkdir()
        (base / "empty").touch()
        (base / "stored").write_bytes(random.Random(101).randbytes(1800))
        (base / "compressed").write_bytes(b"v3\x00" * 100_000)
        self.items = rpg.sources(base, [], [])
        self.archive = root / "sample.rpg"
        rpg.pack(self.items, self.archive, 2)

    def test_roundtrip(self):
        with self.archive.open("rb") as f:
            entries = rpg.index(f)
            self.assertEqual(len(entries["compressed"][1]), 2)
            self.assertLess(entries["compressed"][1][0][1], rpg.BLOCK)
            self.assertEqual(entries["stored"][1][0][1], 1800)
            rpg.verify(f, entries, self.items)

    def test_checksum_failures(self):
        original = self.archive.read_bytes()
        for pos in (0, 40, 64, -1):
            with self.subTest(pos=pos), self.assertRaises(ValueError):
                data = bytearray(original)
                data[pos] ^= 1
                self.archive.write_bytes(data)
                with self.archive.open("rb") as f:
                    rpg.verify(f, rpg.index(f))

    def test_bad_paths(self):
        for name in ("", "a//b", "..", "a/../b", "/dev", "x\x00y", "x" * 112):
            with self.subTest(name=name), self.assertRaises(ValueError):
                rpg.name_bytes(name)


class InstallTests(unittest.TestCase):
    def test_replace_descriptor_with_same_size_and_whole_file_crc(self):
        def descriptor(version):
            payload = struct.pack("<8s16sQI120s112s", b"RMXPRG01", b"test.v1", 1,
                                  version, b"example.rpg", b"example.bin")
            return payload + struct.pack("<I", zlib.crc32(payload))

        old, new = descriptor(1), descriptor(2)
        crc = zlib.crc32(new)
        self.assertNotEqual(old, new)
        self.assertEqual(zlib.crc32(old), crc)
        board = object.__new__(fs3.Board)
        board.sock = Mock()
        board.stat = Mock(return_value=(len(new), crc))
        board.call = Mock(side_effect=[old, fs3.PROGRESS.pack(0, 0),
                                       fs3.PROGRESS.pack(len(new), crc), b"", new, new])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "example.prg"
            path.write_bytes(new)
            for _ in range(2):
                board.upload(path, b"bin/example.prg", 1_000_000)
        # The first upload replaces the stale file, the second is a no-op.
        self.assertEqual([c.args[0] for c in board.call.call_args_list],
                         [fs3.READ, fs3.BEGIN, fs3.FLUSH, fs3.FINISH, fs3.READ, fs3.READ])
        board.sock.send.assert_called_once()
        self.assertTrue(board.sock.send.call_args.args[0].endswith(new))


if __name__ == "__main__":
    unittest.main()
