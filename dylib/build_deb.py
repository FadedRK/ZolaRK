#!/usr/bin/env python3
from __future__ import annotations

import gzip
import io
import math
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIST = ROOT / "dist"
VERSION = (ROOT / "VERSION").read_text(encoding="utf-8").strip()

if not VERSION:
    raise SystemExit("VERSION is empty")

DYLIB = DIST / "ZolaRK.dylib"
PLIST = ROOT / "dylib" / "ZolaRK.plist"

if not DYLIB.is_file():
    raise SystemExit(f"Missing built dylib: {DYLIB}")
if not PLIST.is_file():
    raise SystemExit(f"Missing package filter: {PLIST}")


def _make_dir_info(arcname: str) -> tarfile.TarInfo:
    info = tarfile.TarInfo(arcname)
    info.type = tarfile.DIRTYPE
    info.mode = 0o755
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    return info


def _make_file_info(arcname: str, data: bytes, mode: int) -> tarfile.TarInfo:
    info = tarfile.TarInfo(arcname)
    info.type = tarfile.REGTYPE
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    info.size = len(data)
    return info


def build_control_tar_gz(architecture: str, installed_size_kb: int) -> bytes:
    control_text = (
        "Package: com.fadedrk.zolark\n"
        "Name: ZolaRK\n"
        f"Version: {VERSION}\n"
        f"Architecture: {architecture}\n"
        "Author: FadedRK\n"
        "Maintainer: FadedRK\n"
        "Section: Tweaks\n"
        "Priority: optional\n"
        f"Installed-Size: {installed_size_kb}\n"
        "Description: Feature-rich enhancement tweak for Zalo on iOS "
        "(anti-recall, voice packs, local message editor, AI auto-reply, localization & themes). "
        "Pure Objective-C Runtime, zero Substrate dependency.\n"
        "Homepage: https://github.com/FadedRK/ZolaRK\n"
    ).encode("utf-8")

    raw = io.BytesIO()
    with gzip.GzipFile(fileobj=raw, mode="wb", mtime=0, filename="") as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as archive:
            archive.addfile(_make_dir_info("./"))
            archive.addfile(_make_file_info("./control", control_text, 0o644), io.BytesIO(control_text))
    return raw.getvalue()


def build_data_tar_gz(prefix_dirs: list[str], dylib_bytes: bytes, plist_bytes: bytes) -> bytes:
    raw = io.BytesIO()
    with gzip.GzipFile(fileobj=raw, mode="wb", mtime=0, filename="") as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as archive:
            archive.addfile(_make_dir_info("./"))
            current = "."
            for part in prefix_dirs:
                current = f"{current}/{part}"
                archive.addfile(_make_dir_info(f"{current}/"))
            archive.addfile(
                _make_file_info(f"{current}/ZolaRK.dylib", dylib_bytes, 0o755),
                io.BytesIO(dylib_bytes),
            )
            archive.addfile(
                _make_file_info(f"{current}/ZolaRK.plist", plist_bytes, 0o644),
                io.BytesIO(plist_bytes),
            )
    return raw.getvalue()


def ar_member(name: str, data: bytes) -> bytes:
    name_field = name[:16].ljust(16)
    header = (
        f"{name_field}"
        f"{0:<12}"
        f"{0:<6}"
        f"{0:<6}"
        f"{0o100644:<8o}"
        f"{len(data):<10}"
    ).encode("ascii") + b"`\n"

    if len(header) != 60:
        raise ValueError(f"Invalid ar header length: {len(header)}")

    return header + data + (b"\n" if len(data) % 2 else b"")


def build_variant(variant: str, architecture: str, prefix_dirs: list[str]) -> Path:
    dylib_bytes = DYLIB.read_bytes()
    plist_bytes = PLIST.read_bytes()
    installed_size_kb = max(1, math.ceil((len(dylib_bytes) + len(plist_bytes)) / 1024))

    control_data = build_control_tar_gz(architecture, installed_size_kb)
    data_data = build_data_tar_gz(prefix_dirs, dylib_bytes, plist_bytes)

    output = DIST / f"ZolaRK_v{VERSION}_{variant}.deb"
    output.parent.mkdir(parents=True, exist_ok=True)

    with output.open("wb") as stream:
        stream.write(b"!<arch>\n")
        stream.write(ar_member("debian-binary", b"2.0\n"))
        stream.write(ar_member("control.tar.gz", control_data))
        stream.write(ar_member("data.tar.gz", data_data))

    print(f"Built {output.name} ({architecture}, {output.stat().st_size} bytes)")
    return output


def build_all() -> list[Path]:
    return [
        build_variant(
            variant="rootless",
            architecture="iphoneos-arm64",
            prefix_dirs=["var", "jb", "Library", "MobileSubstrate", "DynamicLibraries"],
        ),
        build_variant(
            variant="rootful",
            architecture="iphoneos-arm",
            prefix_dirs=["Library", "MobileSubstrate", "DynamicLibraries"],
        ),
    ]


if __name__ == "__main__":
    build_all()
