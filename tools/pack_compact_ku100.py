#!/usr/bin/env python3
"""Offline only: produce bounded FAHGRID1 from the licensed SADIE II D1 snapshot."""
import argparse
import hashlib
from pathlib import Path
import struct

import numpy as np

SOURCE_HASH = "78d048a68f84d34051578c262e401e35baa0e718901f85349afe0232f985d4df"
RATE = 48000
AZIMUTHS = 32
ELEVATIONS = 13
TAPS = 96


def build(source):
    if hashlib.sha256(source).hexdigest() != SOURCE_HASH:
        raise ValueError("unexpected OpenJOC SADIE II D1 SHA-256")
    assert source[:8] == b"OJHRTF2\0" and source[56:64] == b"OJRIR2\0\0"
    assert struct.unpack_from("<8I", source, 64) == (RATE, 8817, 256, 1, 1, 1, 1, 1)
    records = np.frombuffer(
        source, offset=96, dtype=[("xyz", "<f8", (3,)), ("meta", "<u4", (3,)), ("h", "<f4", (2, 256))]
    )
    assert np.all(records["meta"] == [256, 0, 0])
    xyz = records["xyz"][:, [1, 0, 2]].copy()  # SOFA +X front, +Y left, +Z up
    xyz[:, 1] *= -1
    h = records["h"].astype(float)
    rows = []
    for row, el in enumerate(np.linspace(-np.pi / 2, np.pi / 2, ELEVATIONS)):
        for az in np.arange(1 if row in (0, ELEVATIONS - 1) else AZIMUTHS) * (2 * np.pi / AZIMUTHS):
            direction = [np.cos(el) * np.cos(az), np.cos(el) * np.sin(az), np.sin(el)]
            dot = xyz @ direction
            idx = np.argsort(-dot, kind="stable")[:3]
            if dot[idx[0]] >= 1 - 1e-7:
                rows.append(h[idx[0]])
            else:
                rows.append(np.average(h[idx], axis=0, weights=1 / np.maximum(1 - dot[idx], 1e-7)))
    full = np.asarray(rows).transpose(0, 2, 1)
    # Remove only a common measurement latency, without changing ITD.
    # Relative to the first peak (~90–140 samples) this window leaves up to
    # 34 samples before the main arrival and captures the early ear response.
    lead = 56
    taps = full[:, lead : lead + TAPS, :].copy()
    taps[:, :8, :] *= np.linspace(0, 1, 8)[None, :, None]
    assert taps.shape[1] == TAPS
    taps[:, -12:, :] *= np.linspace(1, 0, 12)[None, :, None]
    # One fixed reference gain, not independently normalized ears/directions.
    # A little headroom versus unity-gain dry PCM for a coherent stereo bed.
    dc_reference = np.median(abs(np.sum(full, axis=1)))
    scale = min(0.72 / dc_reference, 0.98 / np.max(np.abs(taps)))
    q = np.rint(taps * scale * 32767).astype("<i2")
    before = np.fft.rfft(full * scale, n=2048, axis=1)
    after = np.fft.rfft(q / 32767, n=2048, axis=1)
    freq_mask = (np.fft.rfftfreq(2048, 1 / RATE) >= 500) & (np.fft.rfftfreq(2048, 1 / RATE) <= 16000)
    to_db = lambda x: 20 * np.log10(np.maximum(abs(x[:, freq_mask, :]), 0.01))
    print(f"directions={len(q)} lead={lead} taps={TAPS} DC_reference={dc_reference:.4f} common_gain={scale:.4f}")
    print(f"node RMS magnitude error 0.5–16kHz (floor -40dB): {np.sqrt(np.mean((to_db(before) - to_db(after))**2)):.3f} dB")
    return b"FAHGRID1" + struct.pack("<4I", RATE, AZIMUTHS, ELEVATIONS, TAPS) + q.tobytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    result = build(args.source.read_bytes())
    args.output.write_bytes(result)
    print(f"{len(result)} bytes, SHA-256 {hashlib.sha256(result).hexdigest()}")


if __name__ == "__main__":
    main()
