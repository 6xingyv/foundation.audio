#!/usr/bin/env python3
"""Generate a synthetic 5.1(side) E-AC-3 test stream with one or fifteen JOC rows and Base LFE.

No customer media, official samples, or Annex coefficients are redistributed.
Requires FFmpeg's E-AC-3 encoder and the externally prepared ETSI table asset.
The source uses one FL tone to exercise JOC and an independent LFE tone.
"""
import argparse
import hashlib
import pathlib
import struct
import subprocess
import tempfile


def bits(value, width):
    assert 0 <= value < 1 << width
    return format(value, f"0{width}b")


def packed(s):
    s += "0" * (-len(s) % 8)
    return int(s, 2).to_bytes(len(s) // 8, "big")


def binary(s):
    return "".join(bits(b, 8) for b in s)


def crc(s):
    value = 0
    for octet in s:
        value ^= octet << 8
        for _ in range(8):
            value = (value << 1) ^ (0x8005 if value & 0x8000 else 0)
            value &= 0xFFFF
    return value


def symbol(tree, value):
    def visit(node):
        if node < 0:
            return "" if -node - 1 == value else None
        for side, edge in enumerate(tree[node]):
            tail = visit(edge)
            if tail is not None:
                return str(side) + tail
        return None

    found = visit(0)
    assert found is not None
    return found


def variable(value, width):
    radix = 1 << width
    if value < radix:
        return bits(value, width) + "0"
    # Each additional group has an implicit leading one.
    prefix = variable(value // radix - 1, width)
    return prefix[:-1] + "1" + bits(value % radix, width) + "0"


def object_metadata(rows, motion=None):
    # TS 103 420 one-element dynamic-only programme. Active Base LFE,
    # 0 dB, no ramp. Remaining active objects span a line across the front wall.
    header = "00" + bits(rows, 5) + "110" + "0001" + "0001"
    body = "000000000000001" + "00010"
    for row in range(rows):
        x = 31 if rows == 1 else 3 + row * 4
        if motion is None:
            body += "0001" + bits(x, 6) + bits(0, 6) + "10000" + "0" + "0001" + "00" + "000"
        else:
            # One absolute update/AU: pan through the front hemisphere while
            # ascending, attenuating 1 dB per AU and increasing uniform size.
            basic = "010" + bits(15 + motion, 6) + "1"
            xyz = bits(7 + 8 * motion, 6) + bits(motion * 2, 6) + "1" + bits(motion, 4)
            body += basic + xyz + "0" + "0001" + "01" + bits(3 * motion, 5) + "000"
    body = packed(body)
    return packed(header + variable(len(body) - 1, 4) + binary(body))


def emdf(sequence, tree, rows, moving):
    # Table 47 index 0: 5 carrier lanes; unity clip gain.
    joc = bits(0, 3) + bits(rows - 1, 6) + bits(0, 3) + bits(4, 3) + bits(0, 5) + bits(sequence, 10)
    # Full-band, full coarse matrices, instantaneous single point at slot 1.
    joc += ("1" + "000" + "0010" + "00000") * rows
    for row in range(rows):
        # FL coefficient (row + 1) * 820 / 4096, or 5 * 820 / 4096 for one row.
        joc += symbol(tree, 5 if rows == 1 else row + 1) + symbol(tree, 0) * 4
    oamd = object_metadata(rows, sequence if moving else None)
    body = "00000"  # EMDF version 0 and key ID 0
    for payload_id, content in ((11, oamd), (14, packed(joc))):
        body += bits(payload_id, 5) + "001" + "010" + "1" + "00000000"
        body += "01" + "0" * 9 + bits(len(content), 8) + "0" + binary(content)
    body += "00000" + "01" + "00" + "00000000"  # list end / one-byte protection
    encoded = packed(body)
    return b"\x58\x38" + len(encoded).to_bytes(2, "big") + encoded


def augment(source, tree, rows, mixed, prefix, moving=False):
    result = bytearray()
    at = 0
    sequence = 0
    while at < len(source):
        length = ((int.from_bytes(source[at + 2:at + 4], "big") & 0x7FF) + 1) * 2
        packet = source[at:at + length]
        if len(packet) < 16 or packet[:2] != b"\x0b\x77" or crc(packet[2:]) != 0:
            raise ValueError("Invalid E-AC-3 encoder packet")
        p = binary(packet)
        # Strict encoder fixture shape: independent id 0, 48 kHz, six blocks,
        # 3/2 + LFE, bsid 16, optional BSI sections absent. Abort if different.
        if p[16:21] != "00000" or p[32:45] != "0011111110000" or p[50:54] != "0000":
            raise ValueError("Unexpected FFmpeg E-AC-3 fixture BSI")
        data = emdf(sequence, tree, rows, moving)
        size = length + (64 if rows == 1 else 256)
        assert size <= 4096 and p[-18:-16] == "00"
        # Replace addbsie=0 by addbsie=1, length-1=1, bytes 01 and the total population.
        # Preserve the encoder's coded audio, zero pad, append declared aux.
        members = p[:21] + bits(size // 2 - 1, 11) + p[32:53]
        members += "1" + bits(1, 6) + binary(bytes((1, rows + 1))) + p[54:-18]
        end = (size - 4 - len(data)) * 8
        if len(members) > end:
            raise ValueError("Insufficient space for fixture auxiliary data")
        members += "0" * (end - len(members)) + binary(data) + bits(len(data) * 8, 14) + "10"
        before_crc = bytearray(packed(members))
        if crc(before_crc[2:]) == 0x0B77:
            before_crc[-1] ^= 1
        result += before_crc + crc(before_crc[2:]).to_bytes(2, "big")
        at += length
        sequence = sequence % 1023 + 1
        if sequence == 3:
            if mixed:
                mixed.write_bytes(result + source[at:])
            if prefix:
                prefix.write_bytes(result)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("annex", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    parser.add_argument("--rows", type=int, choices=(1, 15), default=1)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--base", type=pathlib.Path, help="retain independently decodable E-AC-3 core")
    parser.add_argument("--mixed", type=pathlib.Path, help="switch to the raw 5.1 core after the third AU")
    parser.add_argument("--prefix", type=pathlib.Path, help="retain just the first three augmented AUs")
    parser.add_argument("--motion", type=pathlib.Path, help="additional one-row absolute motion reference")
    args = parser.parse_args()
    annex = args.annex.read_bytes()
    if hashlib.sha256(annex).hexdigest() != "328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794":
        parser.error("not the verified ETSI v1.2.1 Annex asset")
    tree = list(struct.iter_unpack("<hh", annex[8:8 + 95 * 4]))
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp) / "base.ec3"
        tone = "aevalsrc=0.12*sin(2*PI*400*t)|0|0|0.2*sin(2*PI*65*t)|0|0:s=48000:d=0.2:c=5.1(side)"
        subprocess.run([args.ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i", tone,
                        "-c:a", "eac3", "-b:a", "384k", str(base)], check=True)
        source = base.read_bytes()
    args.output.write_bytes(augment(source, tree, args.rows, args.mixed, args.prefix))
    if args.motion:
        args.motion.write_bytes(augment(source, tree, 1, None, None, True))
    if args.base:
        args.base.write_bytes(source)


if __name__ == "__main__":
    main()
