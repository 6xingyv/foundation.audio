"""Verify Android JNI ABI parity, separate FFmpeg dependencies and LGPL provenance."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from zipfile import ZipFile

if not __debug__:
    raise SystemExit("Do not disable native verification with python -O")

parser = argparse.ArgumentParser()
parser.add_argument("--ndk", required=True)
parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
parser.add_argument("--ffmpeg", default="ffmpeg-android-shared")
parser.add_argument("--release", choices=("off", "distribution"),
                    help="Also require the matching non-evaluation JOC build in every ABI")
parser.add_argument("--artifact", type=Path, help="Compare final APK or distribution ZIP to these outputs")
args = parser.parse_args()
if args.artifact and not args.release:
    parser.error("--artifact requires --release off or --release distribution")
root = Path(args.root)
# The NDK uses this directory on both Intel and Apple Silicon hosts.
host_tags = {"darwin": "darwin-x86_64", "linux": "linux-x86_64", "win32": "windows-x86_64"}
host = host_tags.get(sys.platform)
if host is None:
    parser.error(f"Unsupported Android NDK host: {sys.platform}")
readelf = Path(args.ndk) / "toolchains/llvm/prebuilt" / host / "bin/llvm-readelf"
if sys.platform == "win32":
    readelf = readelf.with_suffix(".exe")
if not readelf.is_file():
    parser.error(f"NDK llvm-readelf not found: {readelf}")
contract = (root / "tools/jni-abi.txt").read_text(encoding="utf-8").splitlines()
expected = set(contract)
assert expected and len(expected) == len(contract), "Missing or duplicate JNI ABI contract"
assert all(re.fullmatch(r"Java_com_mocharealm_foundation_audio_\w+", name) for name in contract)

# Detect the exact packed asset, not just the validation code's magic bytes.
def has_joc_asset(data):
    magic = b"FAJOC\x01\x00\x00"
    digest = "328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794"
    pos = data.find(magic)
    while pos != -1:
        if hashlib.sha256(data[pos:pos + 4896]).hexdigest() == digest:
            return True
        pos = data.find(magic, pos + 1)
    return False

assets = root / "build/generated/audioAssets"
if args.release:
    manifest = assets / "licenses/openjoc/joc.properties"
    assert f"mode={args.release}" in manifest.read_text().splitlines(), "Wrong JOC provenance"

def inspect(*arguments):
    return subprocess.check_output([str(readelf), *map(str, arguments)], text=True)

from ffmpeg_worktree import snapshot
expected_commit, expected_tree = snapshot()
source_identity = None
report = {}
for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
    native = root / "jniLibs" / abi
    bridge = native / "libjni_bridge.so"
    dynamic = inspect("--dynamic", bridge)
    symbols = inspect("--dyn-syms", "--wide", bridge)
    # Undefined imports or non-function entries are not JNI implementations.
    actual = set(re.findall(r"\bFUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(Java_\w+)\s*$", symbols, re.M))
    assert actual == expected, (abi, "Missing JNI exports", sorted(expected - actual),
                                "Unexpected JNI exports", sorted(actual - expected))
    bundled = has_joc_asset(bridge.read_bytes())
    if args.release:
        assert bundled == (args.release == "distribution"), (abi, "JOC bytes differ from release mode")
    needed = re.findall(r"\(NEEDED\).*?\[(.+?)\]", dynamic)
    for name in ("avformat", "avcodec", "swresample", "avutil"):
        assert f"lib{name}.so" in needed, (abi, "FFmpeg is not separately linked", name)
    assert re.search(r"\bUND\s+avformat_open_input\b", symbols), (abi, "FFmpeg implementation embedded")
    hashes = {}
    for library in native.glob("*.so"):
        loads = [line for line in inspect("--program-headers", "--wide", library).splitlines() if line.strip().startswith("LOAD ")]
        assert loads and all(int(line.split()[-1], 16) >= 16384 for line in loads), (abi, "16KiB page alignment", library.name)
        for dependency in re.findall(r"\(NEEDED\).*?\[(.+?)\]", inspect("--dynamic", library)):
            assert (native / dependency).is_file() or dependency in {"libc.so", "libm.so", "libdl.so", "libz.so", "liblog.so", "libandroid.so"}, (abi, library.name, "Unpackaged dependency", dependency)
        hashes[library.name] = hashlib.sha256(library.read_bytes()).hexdigest()
    provenance = root / args.ffmpeg / abi / "licenses"
    config = (provenance / f"config-{abi}.mak").read_text()
    for flag in ("GPL", "NONFREE", "VERSION3", "STATIC"):
        assert re.search(rf"^!CONFIG_{flag}=yes$", config, re.M), (abi, "Disallowed FFmpeg configuration", flag)
    assert re.search(r"^CONFIG_SHARED=yes$", config, re.M)
    commit = (provenance / "source-commit.txt").read_text().strip()
    assert re.fullmatch(r"[0-9a-f]{40}", commit), (abi, "Invalid FFmpeg source revision")
    tree = (provenance / "source-tree.txt").read_text().strip()
    assert (commit, tree) == (expected_commit, expected_tree), (abi, "Rebuild FFmpeg from the current worktree")
    codec = native / "libavcodec.so"
    has_bridge = b"mocharealm.eac3.skip.v1\x00" in codec.read_bytes()
    assert has_bridge, (abi, "FFmpeg JOC bridge/provenance mismatch")
    if source_identity is None:
        source_identity = (commit, tree)
    assert source_identity == (commit, tree), (abi, "FFmpeg ABI source trees differ")
    report[abi] = {"jni_exports": len(actual), "joc_embedded": bundled, "needed": needed, "sha256": hashes,
                   "ffmpeg_commit": commit, "ffmpeg_tree": tree}
if args.artifact:
    with ZipFile(args.artifact) as archive:
        names = set(archive.namelist())
        assert len(names) == len(archive.namelist()), "Duplicate archive entries"
        for notice in (assets / "licenses").rglob("*"):
            if notice.is_file():
                key = "assets/" + notice.relative_to(assets).as_posix()
                assert archive.read(key) == notice.read_bytes(), ("Notice differs", key)
        # A host may choose a subset of ABIs; every packaged bridge and its
        # four dynamic dependencies must match this verified native build.
        prefix = "lib" if args.artifact.suffix.lower() == ".apk" else "jniLibs"
        packaged = {key.split("/")[1] for key in names
                    if key.startswith(prefix + "/") and key.endswith("/libjni_bridge.so")}
        assert packaged and packaged <= report.keys(), ("Unexpected or missing ABIs", packaged)
        if prefix == "jniLibs":
            assert packaged == report.keys(), "Incomplete distribution"
            assert "sources/ffmpeg-source.tar.gz" in names, "FFmpeg source archive missing"
            actual_source = archive.read("sources/ffmpeg-source.tar.gz")
            assert actual_source == (root / "build/ffmpeg-worktree" / (expected_tree + ".tar.gz")).read_bytes(), "Wrong FFmpeg working tree archive"
        for abi in packaged:
            for name in ("jni_bridge", "avformat", "avcodec", "swresample", "avutil"):
                lib = f"lib{name}.so"
                digest = hashlib.sha256(archive.read(f"{prefix}/{abi}/{lib}")).hexdigest()
                assert digest == report[abi]["sha256"][lib], (abi, "Packaged library differs", lib)
    print("Matched audio license assets and native hashes:", args.artifact)

output = root / "build/native-verification.json"
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
print(f"Verified exactly {len(expected)} JNI exports, dynamic FFmpeg, LGPL build flags and 16KiB ELF alignment on all 3 ABIs.")
print(output)
