#!/usr/bin/env python3
"""Unpack and repack a wheel while regenerating its RECORD file.

Uses only the Python standard library, so the release signing job does not
need to install the wheel package before repacking signed binaries.

Usage:
    python wheel_repack.py unpack <wheel> <directory>
    python wheel_repack.py repack <directory> <wheel>
"""

import argparse
import base64
import csv
import hashlib
import io
import stat
import sys
import zipfile
from pathlib import Path, PurePosixPath


def validate_member_name(name):
    """Reject archive members that could extract outside the destination."""
    if not name:
        raise ValueError("empty member name")
    if "\\" in name:
        raise ValueError(f"backslash in member name: {name}")
    if len(name) > 1 and name[1] == ":":
        raise ValueError(f"drive letter in member name: {name}")
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts:
        raise ValueError(f"unsafe member name: {name}")


def unpack_wheel(wheel, destination):
    """Extract a wheel after validating its member names."""
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    seen = set()
    with zipfile.ZipFile(wheel) as archive:
        for info in archive.infolist():
            validate_member_name(info.filename)
            if info.filename in seen:
                raise ValueError(f"duplicate member name: {info.filename}")
            seen.add(info.filename)
            mode = (info.external_attr >> 16) & 0o170000
            if mode == stat.S_IFLNK:
                raise ValueError(f"symlink member is not allowed: {info.filename}")
        archive.extractall(destination)


def wheel_files(root):
    """Return relative paths for all regular files in an unpacked wheel."""
    root = Path(root)
    files = []
    for path in root.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"symlink is not allowed: {path}")
        if path.is_file():
            files.append(path.relative_to(root).as_posix())
    return sorted(files)


def find_record(root):
    """Return the RECORD path relative to the unpacked wheel root."""
    root = Path(root)
    dist_infos = [p for p in root.iterdir() if p.is_dir() and p.name.endswith(".dist-info")]
    if len(dist_infos) != 1:
        raise ValueError(f"expected one .dist-info directory in {root}, found {len(dist_infos)}")
    record = dist_infos[0] / "RECORD"
    if not record.is_file():
        raise ValueError(f"RECORD does not exist: {record}")
    return record.relative_to(root).as_posix()


def hash_file(path):
    """Return a wheel RECORD hash and size for a file."""
    data = path.read_bytes()
    digest = hashlib.sha256(data).digest()
    encoded = base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")
    return f"sha256={encoded}", str(len(data))


def write_record(root, files, record_path):
    """Regenerate RECORD for every file in the unpacked wheel."""
    root = Path(root)
    rows = []
    for relative in files:
        if relative == record_path:
            rows.append((relative, "", ""))
            continue
        digest, size = hash_file(root / relative)
        rows.append((relative, digest, size))

    text = io.StringIO(newline="")
    writer = csv.writer(text, lineterminator="\n")
    writer.writerows(rows)
    (root / record_path).write_bytes(text.getvalue().encode("utf-8"))


def validate_record(wheel, record_path):
    """Validate every hash and size in a packed wheel's RECORD."""
    with zipfile.ZipFile(wheel) as archive:
        bad = archive.testzip()
        if bad:
            raise ValueError(f"corrupt member in repacked wheel: {bad}")
        rows = csv.reader(archive.read(record_path).decode("utf-8").splitlines())
        for row in rows:
            if len(row) != 3:
                raise ValueError(f"invalid RECORD row: {row}")
            relative, digest, size = row
            if relative == record_path:
                continue
            data = archive.read(relative)
            encoded = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
            if digest != f"sha256={encoded}" or int(size) != len(data):
                raise ValueError(f"RECORD does not match {relative}")


def repack_wheel(source, output):
    """Regenerate RECORD and write an unpacked wheel as a zip archive."""
    source = Path(source).resolve()
    output = Path(output).resolve()
    if output.is_relative_to(source):
        raise ValueError("output wheel must not be inside the unpacked wheel")

    files = wheel_files(source)
    record_path = find_record(source)
    if record_path not in files:
        raise ValueError(f"RECORD missing from file list: {record_path}")
    write_record(source, files, record_path)

    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        output.unlink()

    # RECORD conventionally goes last. Zip member order is otherwise not
    # significant to installers.
    ordered = [name for name in files if name != record_path] + [record_path]
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for relative in ordered:
            archive.write(source / relative, arcname=relative)

    validate_record(output, record_path)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    unpack = subparsers.add_parser("unpack", help="unpack a wheel")
    unpack.add_argument("wheel")
    unpack.add_argument("directory")

    repack = subparsers.add_parser("repack", help="regenerate RECORD and repack a wheel")
    repack.add_argument("directory")
    repack.add_argument("wheel")

    args = parser.parse_args(argv)
    try:
        if args.command == "unpack":
            unpack_wheel(args.wheel, args.directory)
        else:
            repack_wheel(args.directory, args.wheel)
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        print(f"wheel_repack.py: error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
