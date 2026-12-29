"""Run with python3 -m unittest discover -s tools -p test_convert_sofa_hrtf.py."""
from contextlib import contextmanager
from pathlib import Path
import struct
import tempfile
import unittest

import h5py
import numpy as np

from convert_sofa_hrtf import convert


@contextmanager
def dataset():
    with tempfile.TemporaryDirectory() as tmp, h5py.File(Path(tmp) / "sample.sofa", "w") as data:
        data.attrs["SOFAConventions"] = "SimpleFreeFieldHRIR"
        data.attrs["DataType"] = "FIR"
        for name, vec in (
            ("ListenerPosition", [0, 0, 0]),
            ("ListenerView", [1, 0, 0]),
            ("ListenerUp", [0, 0, 1]),
        ):
            data.create_dataset(name, data=[vec]).attrs["Type"] = "cartesian"
        # Physical receiver 0 is right; the converter must emit left first.
        data.create_dataset("ReceiverPosition", data=[[[0], [-0.09], [0]],
                                                     [[0], [0.09], [0]]]).attrs["Type"] = "cartesian"
        data.create_dataset("Data.SamplingRate", data=[48000]).attrs["Units"] = "hertz"
        pos = data.create_dataset("SourcePosition", data=[[90., 0., 1.], [0., 90., 1.]])
        pos.attrs["Units"] = "degree, degree, metre"
        pos.attrs["Type"] = "spherical"
        data.create_dataset("Data.Delay", data=[[0., 1.]])
        data.create_dataset("Data.IR", data=[[[1, 2], [3, 4]], [[5, 6], [7, 8]]])
        yield data


class ConverterTest(unittest.TestCase):
    def test_sofa_axes_receiver_order_and_integral_delay(self):
        with dataset() as data:
            packed = convert(data)
        self.assertEqual(struct.unpack("<8sIII", packed[:20]), (b"FAHRIR01", 48000, 2, 3))
        v = np.frombuffer(packed[20:], dtype="<f4").reshape(2, 9)
        np.testing.assert_allclose(v[:, :3], [[0, 1, 0], [0, 0, 1]], atol=1e-7)
        np.testing.assert_array_equal(v[:, 3:], [[0, 1, 3, 2, 4, 0], [0, 5, 7, 6, 8, 0]])

    def test_invalid_delays_and_geometry_are_rejected(self):
        with dataset() as data:
            data["Data.Delay"][0, 0] = 0.5
            with self.assertRaisesRegex(ValueError, "integral Data.Delay"):
                convert(data)
            data["Data.Delay"][0, 0] = 0
            data["SourcePosition"][1, 2] = 2
            with self.assertRaisesRegex(ValueError, "one positive source radius"):
                convert(data)
            data["SourcePosition"][1] = data["SourcePosition"][0]
            with self.assertRaisesRegex(ValueError, "duplicate source directions"):
                convert(data)


if __name__ == "__main__":
    unittest.main()
