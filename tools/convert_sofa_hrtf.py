#!/usr/bin/env python3
"""Offline SimpleFreeFieldHRIR SOFA to foundation.audio FAHRIR01.

Requires h5py and NumPy on the conversion machine only. Input data's own
license still applies to the converted bank; this tool ships no dataset.
"""
import argparse
from pathlib import Path
import struct

import h5py
import numpy as np

MAGIC = b"FAHRIR01"
MAX_DIRECTIONS = 65_536
MAX_TAPS = 4096
MAX_COEFFICIENTS = 8_388_608


def attr(item, name):
    value = item.attrs.get(name, "")
    if isinstance(value, bytes):
        return value.decode("ascii").strip()
    if not isinstance(value, str):
        raise ValueError(f"{name} must be a text attribute")
    return value.strip()


def finite(value, name):
    if not np.isfinite(value).all():
        raise ValueError(f"{name} contains nonfinite values")
    return value


def axes(data, name, expected):
    ds = data[name]
    if (attr(ds, "Type") or ("cartesian" if name == "ListenerUp" else "")).lower() != "cartesian":
        raise ValueError(f"{name} must use Cartesian coordinates")
    v = finite(ds[:], name)
    if v.shape != (1, 3) or not np.allclose(v[0], expected, atol=1e-6, rtol=0):
        raise ValueError("only one stationary origin listener facing +X with +Z up is supported")


def convert(data):
    try:
        if attr(data, "SOFAConventions") != "SimpleFreeFieldHRIR" or attr(data, "DataType") != "FIR":
            raise ValueError("only the SimpleFreeFieldHRIR / FIR convention is supported")
        axes(data, "ListenerPosition", (0, 0, 0))
        axes(data, "ListenerView", (1, 0, 0))
        axes(data, "ListenerUp", (0, 0, 1))

        rate_ds = data["Data.SamplingRate"]
        rate_values = finite(np.asarray(rate_ds[:]).reshape(-1), "sample rate")
        rate = float(rate_values[0]) if rate_values.size else 0
        if (attr(rate_ds, "Units").lower() != "hertz" or not 1 <= rate <= 0xFFFFFFFF
                or rate != round(rate) or not np.all(rate_values == rate)):
            raise ValueError("sample rate must be a constant integer in hertz")
        rate = int(rate)

        ir = data["Data.IR"]
        if ir.ndim != 3:
            raise ValueError("Data.IR must have dimensions (measurement, receiver, sample)")
        count, receivers, taps = ir.shape
        if (receivers != 2 or not 1 <= count <= MAX_DIRECTIONS
                or not 1 <= taps <= MAX_TAPS or count * taps > MAX_COEFFICIENTS):
            raise ValueError("unsupported HRIR bank shape")
        rx = data["ReceiverPosition"]
        ears = finite(rx[:], "receiver position")
        if (attr(rx, "Type").lower() != "cartesian" or ears.shape != (2, 3, 1)
                or not (ears[0, 1, 0] * ears[1, 1, 0] < 0)):
            raise ValueError("two fixed, opposing left/right Cartesian receiver coordinates are required")
        order = [0, 1] if ears[0, 1, 0] > 0 else [1, 0]

        source = data["SourcePosition"]
        if source.shape != (count, 3):
            raise ValueError("one source position per measurement is required")
        v = finite(source[:].astype(np.float64), "source position")
        kind = attr(source, "Type").lower()
        units = attr(source, "Units").lower().replace("meter", "metre").replace(" ", "")
        if kind == "spherical" and units == "degree,degree,metre":
            if not np.all(np.abs(v[:, 1]) <= 90):
                raise ValueError("SOFA source elevation is outside [-90, 90]")
            az, el, radius = np.deg2rad(v[:, 0]), np.deg2rad(v[:, 1]), v[:, 2]
            dir_xyz = np.column_stack((np.cos(az) * np.cos(el), np.sin(az) * np.cos(el), np.sin(el)))
        elif kind == "cartesian" and units in ("metre", "metre,metre,metre"):
            radius = np.linalg.norm(v, axis=1)
            if not (np.isfinite(radius).all() and np.all(radius > 0)):
                raise ValueError("invalid Cartesian source radius")
            dir_xyz = v / radius[:, None]
        else:
            raise ValueError("unsupported SOFA position type/units")
        if not np.all(radius > 0) or not np.allclose(radius, radius[0], rtol=1e-4, atol=1e-6):
            raise ValueError("direction-only banks require one positive source radius")
        if np.unique(np.round(dir_xyz, 7), axis=0).shape[0] != count:
            raise ValueError("duplicate source directions are ambiguous")

        # In this SOFA FIR convention Data.Delay is measured in samples.
        # Integral offsets are encoded exactly as leading zeros. Reject a
        # fractional offset rather than silently round/interpolate it.
        delay = np.asarray(data["Data.Delay"][:], dtype=np.float64)
        if delay.shape not in ((1, 2), (count, 2)):
            raise ValueError("Data.Delay must have dimensions (1 or measurement, 2)")
        if (not np.isfinite(delay).all() or np.any(delay < 0)
                or np.any(delay > MAX_TAPS - taps) or np.any(delay != np.rint(delay))):
            raise ValueError("only nonnegative integral Data.Delay in samples is supported")
        delay = np.broadcast_to(delay.astype(int)[:, order], (count, 2))
        total_taps = taps + int(delay.max())
        if count * total_taps > MAX_COEFFICIENTS:
            raise ValueError("delayed bank is too large")

        # One contiguous output record per measurement. Reorder receivers
        # from physical coordinates instead of assuming input order.
        records = np.zeros((count, 3 + total_taps * 2), dtype="<f4")
        records[:, :3] = dir_xyz
        pcm = finite(ir[:].astype("<f4"), "float32 impulse response")
        for measurement in range(count):
            for output_ear, input_ear in enumerate(order):
                offset = int(delay[measurement, output_ear])
                records[measurement, 3 + output_ear + 2 * offset :
                        3 + output_ear + 2 * (offset + taps) : 2] = pcm[measurement, input_ear]
        return MAGIC + struct.pack("<III", rate, count, total_taps) + records.tobytes()
    except KeyError as e:
        raise ValueError(f"missing SOFA dataset: {e}") from e


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sofa", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.sofa.resolve() == args.output.resolve():
        parser.error("input and output must be different files")
    try:
        with h5py.File(args.sofa, "r") as data:
            result = convert(data)
        # Refuse to overwrite an existing bank.
        with args.output.open("xb") as output:
            output.write(result)
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
