"""Tests for wheel_repack.py."""

import base64
import csv
import hashlib
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path

import wheel_repack


class WheelRepackTest(unittest.TestCase):
    def make_wheel(self, path):
        record = (
            "pkg/module.py,sha256=old,1\n"
            "pkg/native.cp312-win32.pyd,sha256=old,8\n"
            "pkg-1.0.dist-info/METADATA,sha256=old,8\n"
            "pkg-1.0.dist-info/RECORD,,\n"
        )
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("pkg/module.py", "x = 1\n")
            archive.writestr("pkg/native.cp312-win32.pyd", b"unsigned")
            archive.writestr("pkg-1.0.dist-info/METADATA", "Metadata")
            archive.writestr("pkg-1.0.dist-info/RECORD", record)

    def record_rows(self, wheel):
        with zipfile.ZipFile(wheel) as archive:
            data = archive.read("pkg-1.0.dist-info/RECORD").decode("utf-8")
        return {row[0]: row for row in csv.reader(data.splitlines())}

    def test_repack_regenerates_record_after_binary_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            original = tmp / "pkg-1.0-cp312-cp312-win32.whl"
            unpacked = tmp / "unpacked"
            repacked = tmp / "repacked.whl"
            self.make_wheel(original)

            wheel_repack.unpack_wheel(original, unpacked)
            binary = unpacked / "pkg" / "native.cp312-win32.pyd"
            signed_content = binary.read_bytes() + b"signature"
            binary.write_bytes(signed_content)
            wheel_repack.repack_wheel(unpacked, repacked)

            rows = self.record_rows(repacked)
            digest = hashlib.sha256(signed_content).digest()
            expected_hash = base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")
            self.assertEqual(rows["pkg/native.cp312-win32.pyd"][1], f"sha256={expected_hash}")
            self.assertEqual(rows["pkg/native.cp312-win32.pyd"][2], str(len(signed_content)))
            self.assertEqual(rows["pkg-1.0.dist-info/RECORD"][1:], ["", ""])
            with zipfile.ZipFile(repacked) as archive:
                self.assertIsNone(archive.testzip())
                self.assertEqual(archive.namelist()[-1], "pkg-1.0.dist-info/RECORD")

    def test_unpack_rejects_path_traversal(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            wheel = tmp / "bad.whl"
            with zipfile.ZipFile(wheel, "w") as archive:
                archive.writestr("../evil", "bad")
            with self.assertRaisesRegex(ValueError, "unsafe member"):
                wheel_repack.unpack_wheel(wheel, tmp / "out")

    def test_unpack_rejects_duplicate_members(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            wheel = tmp / "bad.whl"
            with warnings.catch_warnings():
                warnings.simplefilter("ignore", UserWarning)
                with zipfile.ZipFile(wheel, "w") as archive:
                    archive.writestr("pkg/module.py", "one")
                    archive.writestr("pkg/module.py", "two")
            with self.assertRaisesRegex(ValueError, "duplicate member"):
                wheel_repack.unpack_wheel(wheel, tmp / "out")


if __name__ == "__main__":
    unittest.main()
