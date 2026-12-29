#!/usr/bin/env python3
"""Package the verified, development-only native audio inputs for SwiftPM."""
import argparse
import hashlib
import json
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import tarfile
import tempfile
from pathlib import Path
import os

ROOT = Path(__file__).resolve().parents[1]
PIN_FILE = ROOT / "third_party/ffmpeg-joc-skip-fields.base"
PATCH = ROOT / "third_party/ffmpeg-joc-skip-fields.patch"
ARCHIVES = tuple("lib/lib" + name + ".a" for name in
                 ("foundation_audio", "avformat", "avcodec", "swresample", "avutil"))
LITERT_ARCHIVE = "lib/libtensorflowlite_c.a"
LITERT_FILES = (LITERT_ARCHIVE, "share/litert/archive-sha256.txt", "share/litert/LICENSE")
HEADERS = ("include/foundation_audio.h", "include/foundation_audio_ios.h", "include/module.modulemap")
FFMPEG = "share/ffmpeg/"
SOURCE = FFMPEG + "ffmpeg-source.tar.gz"
SOURCE_FILES = tuple(FFMPEG + name for name in (
    "ffmpeg-source.tar.gz", "ffmpeg-joc-skip-fields.patch", "source-revision.txt",
    "configure-args.txt", "config.mak", "COPYING.LGPLv2.1", "LICENSE.md",
))
FILES = (*ARCHIVES, *HEADERS, *SOURCE_FILES)
MANIFEST = "ios-development-provenance.json"
FRAMEWORKS = ("AudioToolbox", "AVFoundation", "CoreFoundation", "Foundation", "CoreMotion")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def regular(path):
    require(not path.is_symlink() and stat.S_ISREG(path.stat().st_mode),
            f"Expected a direct regular artifact: {path.name}")
    return path


def artifact_file(root, relative):
    file = root
    for part in Path(relative).parts:
        require(part not in ("", ".", ".."), "Unexpected artifact path")
        file = file / part
        require(not file.is_symlink(), f"Symbolic artifact path: {relative}")
    return regular(file)


def digest(path):
    sha = hashlib.sha256()
    with regular(path).open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def packed_version(value):
    require(re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", value) is not None, "Invalid iPhoneOS deployment target")
    major, minor, patch = (list(map(int, value.split("."))) + [0])[:3]
    require(1 <= major <= 65535 and minor <= 255 and patch <= 255, "Invalid deployment target")
    return (major << 16) | (minor << 8) | patch


def macho_platform(file, start, end):
    file.seek(start)
    raw = file.read(32)
    require(len(raw) == 32 and end - start >= 32, "Truncated Mach-O member")
    magic, cpu, subtype, kind, ncmds, size, _, _ = struct.unpack("<8I", raw)
    require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 1)
            and subtype & 0xFFFFFF == 0, "Expected regular arm64 Mach-O object, not arm64e or another slice")
    load_end = start + 32 + size
    require(load_end <= end and ncmds <= size // 8, "Invalid Mach-O load command table")
    cursor = start + 32
    versions = []
    for _ in range(ncmds):
        file.seek(cursor)
        raw = file.read(8)
        require(len(raw) == 8, "Truncated Mach-O load command")
        command, length = struct.unpack("<2I", raw)
        require(length >= 8 and cursor + length <= load_end, "Invalid Mach-O load command size")
        if command == 0x32:  # LC_BUILD_VERSION
            require(length >= 24, "Truncated Mach-O build version")
            platform, minimum, _, _ = struct.unpack("<4I", file.read(16))
            versions.append((platform, minimum))
        cursor += length
    require(cursor == load_end and len(versions) == 1 and versions[0][0] == 2,
            "Expected one PLATFORM_IOS build version, not simulator, macOS or Catalyst")
    return versions[0][1]


def verify_archive(path, allowed_minimum):
    # llvm-ar may use GNU or Darwin/BSD ar names. Validate every member
    # directly, without extracting names, symlinks, or duplicate object files.
    path = regular(path)
    count = 0
    with path.open("rb") as file:
        require(file.read(8) == b"!<arch>\n", f"Not a regular static archive: {path.name}")
        cursor, end = 8, path.stat().st_size
        while cursor < end:
            file.seek(cursor)
            header = file.read(60)
            require(len(header) == 60 and header[58:60] == b"\x60\n",
                    f"Malformed ar member: {path.name}")
            name = header[:16].strip()
            size = int(header[48:58].strip())
            start = cursor + 60
            finish = start + size
            require(0 <= size and finish <= end, "Invalid ar size")
            if name.startswith(b"#1/"):
                length = int(name[3:])
                require(0 <= length <= size and length <= 65536, "Invalid BSD ar filename size")
                name = file.read(length).rstrip(b"\0")
                start += length
            cursor = finish + (size & 1)
            if name in (b"/", b"//", b"/SYM64/") or name.startswith(b"__.SYMDEF"):
                continue
            require(macho_platform(file, start, finish) <= allowed_minimum,
                    f"Archive needs a newer iOS deployment target: {path.name}")
            count += 1
        require(cursor == end and count > 0, f"Empty or invalid device archive: {path.name}")
    return count


def ffmpeg_identity(artifact):
    pin = PIN_FILE.read_text().strip()
    require(re.fullmatch(r"[0-9a-f]{40}", pin) is not None, "Invalid repository FFmpeg pin")
    patch = digest(PATCH)
    require(artifact_file(artifact, FFMPEG + "source-revision.txt").read_text().strip() == pin,
            "FFmpeg revision does not match the repository pin")
    require(digest(artifact_file(artifact, FFMPEG + PATCH.name)) == patch,
            "FFmpeg source patch is not the pinned Foundation patch")
    with tarfile.open(artifact_file(artifact, SOURCE), "r:gz") as archive:
        marker = archive.getmember("./.foundation-audio-source")
        require(marker.isfile() and marker.size < 256, "FFmpeg source marker is invalid")
        require(archive.extractfile(marker).read() == f"{pin}\n{patch}\n".encode(),
                "FFmpeg source file's staged revision/patch marker disagrees")
        require(archive.getmember("./libavcodec/ac3dec.c").isfile(),
                "The matching FFmpeg source archive is missing the E-AC-3 decoder")
    flags = set(artifact_file(artifact, FFMPEG + "configure-args.txt").read_text().splitlines())
    require({"--enable-static", "--disable-shared", "--disable-network", "--disable-gpl",
             "--disable-nonfree", "--disable-version3", "--enable-pthreads"} <= flags,
            "FFmpeg configure profile is not the expected static development profile")
    config = artifact_file(artifact, FFMPEG + "config.mak").read_text().splitlines()
    require("CONFIG_STATIC=yes" in config and all(f"CONFIG_{flag}=yes" not in config
             for flag in ("SHARED", "GPL", "NONFREE", "VERSION3", "NETWORK")),
            "FFmpeg effective config disagrees with the required development profile")
    return {"revision": pin, "patch_sha256": patch}


def read_inputs(artifact, version):
    packed_version(version)
    optional_files = ()
    litert = artifact / LITERT_ARCHIVE
    if litert.exists() or litert.is_symlink() or (artifact / "share/litert").exists():
        expected = artifact_file(artifact, LITERT_FILES[1]).read_text().strip()
        require(re.fullmatch(r"[0-9a-f]{64}", expected) and digest(artifact_file(artifact, LITERT_ARCHIVE)) == expected,
                "LiteRT archive does not match the authorized development pin")
        verify_archive(artifact_file(artifact, LITERT_ARCHIVE), packed_version(version))
        optional_files = LITERT_FILES
    return {
        "profile": "development-only",
        "platform": "ios",
        "architectures": ["arm64"],
        "minimum_os": version,
        "ffmpeg": ffmpeg_identity(artifact),
        "sha256": {name: digest(artifact_file(artifact, name)) for name in (*FILES, *optional_files)},
    }


def pack(artifact, output):
    record = json.loads(regular(artifact / MANIFEST).read_text())
    require(record == read_inputs(artifact, record["minimum_os"]), "Native build output differs from its manifest")
    maximum = packed_version(record["minimum_os"])
    with_litert = LITERT_ARCHIVE in record["sha256"]
    archives = (*ARCHIVES, LITERT_ARCHIVE) if with_litert else ARCHIVES
    archive_members = sum(verify_archive(artifact_file(artifact, name), maximum) for name in archives)
    require(output.name == "CFoundationAudio.xcframework", "Output must be called CFoundationAudio.xcframework")
    require(not output.exists() and not output.is_symlink(), "Choose a new XCFramework directory")
    libtool = shutil.which(os.environ.get("IOS_LIBTOOL", "llvm-libtool-darwin"))
    require(libtool is not None, "llvm-libtool-darwin is required and must be available locally")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".foundation-ios-", dir=output.parent) as temp:
        product = Path(temp) / output.name
        slice_ = product / "ios-arm64"
        headers = slice_ / "Headers"
        headers.mkdir(parents=True)
        for file in HEADERS[:2]:
            source = artifact_file(artifact, file)
            shutil.copyfile(source, headers / source.name)
        # Standard Clang module autolinks for clients of the plain .a slice.
        # The SwiftPM source/link target can additionally declare these links.
        frameworks = (*FRAMEWORKS, "Accelerate") if with_litert else FRAMEWORKS
        links = "".join(f'    link framework "{name}"\n' for name in frameworks)
        if with_litert:
            links += '    link "c++"\n'
        (headers / "module.modulemap").write_text(
            'module CFoundationAudio {\n    header "foundation_audio.h"\n'
            '    header "foundation_audio_ios.h"\n' + links + '    link "objc"\n    export *\n}\n')
        library = slice_ / "libCFoundationAudio.a"
        subprocess.run([libtool, "-static", "-o", str(library),
                        *(str(artifact / archive) for archive in archives)], check=True)
        require(verify_archive(library, maximum) == archive_members,
                "The combined archive lost or added object members")
        plist = {
            "CFBundlePackageType": "XFWK", "XCFrameworkFormatVersion": "1.0",
            "AvailableLibraries": [{
                "LibraryIdentifier": "ios-arm64", "LibraryPath": library.name,
                "HeadersPath": "Headers", "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"],
            }],
        }
        info = product / "Info.plist"
        info.write_bytes(plistlib.dumps(plist, fmt=plistlib.FMT_XML))
        require(plistlib.loads(info.read_bytes()) == plist, "XCFramework slice metadata failed roundtrip")
        require(not output.exists() and not output.is_symlink(), "XCFramework destination already exists")
        product.rename(output)
    print(f"Development-only local SwiftPM binary target: {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("record", "pack"))
    parser.add_argument("--development-only", required=True, action="store_true")
    parser.add_argument("artifact", type=Path)
    parser.add_argument("value", help="record: iOS minimum version; pack: new CFoundationAudio.xcframework path")
    args = parser.parse_args()
    require(not args.artifact.is_symlink(), "Artifact root must not be a symlink")
    artifact = args.artifact.resolve(strict=True)
    if args.command == "record":
        (artifact / MANIFEST).write_text(json.dumps(read_inputs(artifact, args.value), indent=2, sort_keys=True) + "\n")
    else:
        pack(artifact, Path(args.value).absolute())


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, tarfile.TarError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"iOS development archive: {error}") from None
