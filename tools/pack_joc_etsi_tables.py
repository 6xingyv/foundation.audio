#!/usr/bin/env python3
"""Pack an already obtained official TS 103 420 Annex A.1 archive.

This tool does not download or redistribute ETSI companion data. The caller
must have appropriate rights to use the input and resulting numeric asset.
"""
import argparse
import hashlib
import re
import struct
import zipfile
from pathlib import Path

ZIP_SHA = "a79cf108c4529b7d9ca9525c871183a70b1732ed6df03a3d85b2f31be46eeced"
C_SHA = "4db8ae83e3c2e9269e88365be92a1a3ed6a9e6ee3851afac8ca03902723b1fcd"
NAME = "ts_103420_tables.c"
MAGIC = b"FAJOC\x01\0\0"
TABLES = (
    ("joc_huff_code_coarse_generic", 95),
    ("joc_huff_code_fine_generic", 191),
    ("joc_huff_code_coarse_coeff_sparse", 95),
    ("joc_huff_code_fine_coeff_sparse", 191),
    ("joc_huff_code_5ch_pos_index_sparse", 4),
    ("joc_huff_code_7ch_pos_index_sparse", 6),
)


def verify(blob, expected, name):
    if hashlib.sha256(blob).hexdigest() != expected:
        raise ValueError(f"{name}: unexpected SHA-256")


def declaration(source, name):
    declaration = re.search(r"\b" + re.escape(name) + r"\s*\[[^=]+?=\s*\{(.*?)\}\s*;", source, re.S)
    if declaration is None:
        raise ValueError(f"missing {name}")
    return declaration[1]


def pack(source):
    source = re.sub(r"/\*.*?\*/|//[^\n]*", "", source.decode("ascii"), flags=re.S)
    output = bytearray(MAGIC)
    for name, count in TABLES:
        body = declaration(source, name)
        values = [int(token) for token in re.findall(r"[-+]?\d+", body)]
        if len(values) != count * 2 or re.sub(r"[-+]?\d+|[\s{},]", "", body):
            raise ValueError(f"{name}: invalid declaration")
        output.extend(struct.pack(f"<{len(values)}h", *values))
    body = declaration(source, "prot64")
    values = [float(token.strip().removesuffix("f")) for token in body.split(",") if token.strip()]
    if len(values) != 640:
        raise ValueError("prot64: invalid coefficient count")
    output.extend(struct.pack("<640f", *values))
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("annex_archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    blob = args.annex_archive.read_bytes()
    verify(blob, ZIP_SHA, "Annex archive")
    with zipfile.ZipFile(args.annex_archive) as archive:
        if archive.namelist() != [NAME]:
            raise ValueError("unexpected member list")
        source = archive.read(NAME)
    verify(source, C_SHA, NAME)
    result = pack(source)
    with args.output.open("xb") as output:
        output.write(result)
    print(hashlib.sha256(result).hexdigest())


if __name__ == "__main__":
    main()
