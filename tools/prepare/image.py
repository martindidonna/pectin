"""Prepare macOS for the Pi and save it as one compressed drive image. Never opens a drive."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

import progress

ROOT = Path(__file__).resolve().parents[2]
CHUNK = 4 << 20
MINIMUM = 31_000_000_000  # As in Drive.swift


def release(source=None):
    """The one supported macOS, as pectin-prepare lists it."""
    text = source or (ROOT / "tools/prepare/Sources/PectinSetup/Release.swift").read_text()
    match, = re.findall(r'build: "(\w+)",\s*url: URL\(string: "(https://[^"]+)"\)!,\s*'
                        r'downloadBytes: ([\d_]+),\s*archiveHash: "([0-9a-f]{64})"', text)
    build, url, size, digest = match
    return build, url, int(size), digest


def verify_ipsw(path, size, expected):
    if not path.is_file() or path.stat().st_size != size:
        raise ValueError(f"{path} is incomplete or is not the supported macOS")
    result = hashlib.sha256()
    with path.open("rb") as f:
        progress.stream("Checking IPSW", f, size, result.update)
    if result.hexdigest() != expected:
        raise ValueError(f"SHA-256 mismatch for {path}. Delete it and try again.")


def download(folder, url, size, expected):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / url.rsplit("/", 1)[1]
    if not path.exists():
        part = path.with_name(path.name + ".pectin-part")
        if not part.exists() or part.stat().st_size < size:
            subprocess.run(["/usr/bin/curl", "-q", "--fail", "--location", "--proto", "=https", "--retry", "3",
                            "--continue-at", "-", "--output", part, url], check=True)
        verify_ipsw(part, size, expected)
        part.rename(path)
    else:
        verify_ipsw(path, size, expected)
    return path


def checked(entries, capacity):
    """The write plan in drive order. The same rules as transfer() in Drive.swift."""
    if not entries:
        raise ValueError("Empty disk plan")
    entries = sorted(entries, key=lambda e: e["offset"])
    end = 0
    for e in entries:
        offset, skip, length = e["offset"], e["skip"], e["length"]
        size = Path(e["file"]).stat().st_size
        if (offset < end or skip < 0 or length <= 0 or offset + length > capacity or skip + length > size
                or size != e.get("sourceSize", skip + length) or any(n % 512 for n in (offset, skip, length))):
            raise ValueError("Invalid disk plan")
        end = offset + length
    return entries


def contents(entries, capacity):
    """Every byte of the drive, with zeros between the planned ranges."""
    zeros = bytes(CHUNK)
    at = 0

    def gap(end):
        for start in range(at, end, CHUNK):
            yield zeros[:min(CHUNK, end - start)]

    for e in entries:
        yield from gap(e["offset"])
        with open(e["file"], "rb") as f:
            f.seek(e["skip"])
            left = e["length"]
            while left:
                block = f.read(min(CHUNK, left))
                if not block:
                    raise ValueError(f"Unexpected end of {e['file']}")
                left -= len(block)
                yield block
        at = e["offset"] + e["length"]
    yield from gap(capacity)


def save(plan, capacity, out):
    """Compress the image, read it back and publish it together with its SHA-256."""
    entries = checked(json.loads(plan.read_text()), capacity)
    part = out.with_name(out.name + ".part")
    written = hashlib.sha256()
    try:
        with progress.activity("Compressing the drive image"), gzip.open(part, "wb", compresslevel=1) as f:
            for block in contents(entries, capacity):
                written.update(block)
                f.write(block)
        read = hashlib.sha256()
        with progress.activity("Checking the drive image"), gzip.open(part, "rb") as f:
            while block := f.read(CHUNK):
                read.update(block)
        if read.digest() != written.digest():
            raise ValueError("The compressed image does not match its sources")
        with part.open("rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
        part.replace(out)
    finally:
        part.unlink(missing_ok=True)
    out.with_name(out.name + ".sha256").write_text(f"{digest}  {out.name}\n")
    return digest


def main():
    parser = argparse.ArgumentParser(prog="tools/prepare/image.sh", description=__doc__,
                                     epilog="Other options go to prepare.py, for example --account NAME --ssh.")
    parser.add_argument("--bytes", type=int, required=True, help="exact size of the SD card or drive")
    parser.add_argument("--output", type=Path, default=ROOT / "build/pectin.img.gz")
    parser.add_argument("--ipsw", type=Path, help="use this restore image instead of downloading it")
    parser.add_argument("--downloads", type=Path, default=Path("~/Downloads").expanduser())
    args, rest = parser.parse_known_args()
    if args.bytes < MINIMUM or args.bytes % 512:
        parser.error("--bytes is the size of the whole drive in bytes, at least 31000000000")
    if platform.machine() == "x86_64" and any(option.startswith("--intel") for option in rest):
        parser.error("Rosetta 2 can only be prepared on an Apple silicon Mac")
    if {"--build", "--work", "--size"} & {option.split("=")[0] for option in rest}:
        parser.error("Unsupported option")
    if os.geteuid() == 0:
        raise ValueError("Run as your regular user")
    build, url, size, digest = release()
    if args.ipsw:
        ipsw = args.ipsw.expanduser().resolve()
        verify_ipsw(ipsw, size, digest)
    else:
        ipsw = download(args.downloads.expanduser().resolve(), url, size, digest)
    base = ROOT / "build/prepare"
    base.mkdir(parents=True, exist_ok=True)
    out = args.output.expanduser().absolute()
    out.parent.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="image-", dir=base))
    try:
        subprocess.run([sys.executable, "-B", ROOT / "tools/prepare/prepare.py", "--build", build, "--ipsw", ipsw,
                        "--work", work, "--size", str(args.bytes), *rest], cwd=ROOT, check=True)
        result = save(work / "writes.json", args.bytes, out)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"Drive image: {out}\nSHA-256: {result}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Preparation failed: {error}")
