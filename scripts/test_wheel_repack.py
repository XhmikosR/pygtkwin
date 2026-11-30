"""Tests for wheel_repack.py."""

import base64
import csv
import hashlib
import importlib.util
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path

MODULE_PATH = Path(__file__).with_name("wheel_repack.py")
SPEC = importlib.util.spec_from_file_location("wheel_repack", MODULE_PATH)
wheel_repack = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(wheel_repack)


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

    def test_unpack_rejects_case_colliding_members(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            wheel = tmp / "bad.whl"
            with zipfile.ZipFile(wheel, "w") as archive:
                archive.writestr("pkg/Native.cp312-win32.pyd", "one")
                archive.writestr("pkg/native.cp312-win32.pyd", "two")
            with self.assertRaisesRegex(ValueError, "duplicate member"):
                wheel_repack.unpack_wheel(wheel, tmp / "out")

    def test_unpack_rejects_names_that_collapse_on_extract(self):
        # Each of these extracts to pkg/x, or to nothing at all for a device name
        cases = {
            "pkg//x": "unsafe member",
            "pkg/./x": "unsafe member",
            "pkg/x.": "trailing dot or space",
            "pkg/x ": "trailing dot or space",
            "pkg/a:b": "unsafe character",
            "pkg/CON": "reserved device name",
            "pkg/nul.txt": "reserved device name",
            "pkg/NUL .txt": "reserved device name",
            "pkg/CON .log": "reserved device name",
        }
        for name, message in cases.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                tmp = Path(tmp)
                wheel = tmp / "bad.whl"
                with zipfile.ZipFile(wheel, "w") as archive:
                    archive.writestr("pkg/x", "one")
                    archive.writestr(name, "two")
                with self.assertRaisesRegex(ValueError, message):
                    wheel_repack.unpack_wheel(wheel, tmp / "out")

    def test_unpack_accepts_ordinary_names(self):
        # These all extract to their own file, including the near misses
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            wheel = tmp / "ok.whl"
            names = ["pkg/module.py", "pkg/my file.txt", "pkg/NULL .txt", "pkg/ NUL.txt"]
            with zipfile.ZipFile(wheel, "w") as archive:
                for name in names:
                    archive.writestr(name, "x")
            out = tmp / "out"
            wheel_repack.unpack_wheel(wheel, out)
            self.assertEqual(len(wheel_repack.wheel_files(out)), len(names))

    def test_validate_record_rejects_missing_member(self):
        with tempfile.TemporaryDirectory() as tmp:
            wheel = Path(tmp) / "bad.whl"
            record_path = "pkg-1.0.dist-info/RECORD"
            with zipfile.ZipFile(wheel, "w") as archive:
                archive.writestr(record_path, f"pkg/gone.py,sha256=x,1\n{record_path},,\n")
            with self.assertRaisesRegex(ValueError, "missing member"):
                wheel_repack.validate_record(wheel, record_path)


if __name__ == "__main__":
    unittest.main()
