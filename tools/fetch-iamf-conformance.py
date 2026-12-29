#!/usr/bin/env python3
"""Fetch only the pinned public AOM samples used by integration tests."""
import argparse
import hashlib
import os
from pathlib import Path
import tempfile
import urllib.request

REVISION = "67eaf127c78e4ca02f84c187a1511e731a459ad4"
BASE = f"https://raw.githubusercontent.com/AOMediaCodec/libiamf/{REVISION}/tests"
FIXTURES = {
    "test_000003.iamf": "6f455cca4198118da2eafcc8212edd46f7ec9d5a88ca189429582ea554b5cc0f",
    "test_000032.iamf": "652d14f376ab25bd263cb1662bdfd8c77616f9e057880d13312af10f0b76bcec",
    "test_000003_rendered_id_42_sub_mix_0_layout_0.wav": "ff8c679813805b3bf2d6f5a693a50de2663bef9a070014ea18a003af8bc4f02a",
    "test_000032_rendered_id_42_sub_mix_0_layout_0.wav": "cfadd51329b8ef32e2e41a5b4dc986f6a85ab80762ff3a8ae1fb7053b0f6447b",
    "test_000038.iamf": "de16e6e0d978619e009f2e3beeff3a6ef0e52bbdc6f4167563dd9072a82022fd",
    "test_000042.iamf": "764cc54d5004894f5b708cc3a78a59bf4043c90496b706892c69dda5a98b780a",
    "test_000044.iamf": "a1949d123e3753d64c4695a1968bdfa90e6999c2869c0663471303f16911d2c0",
    "test_000072.iamf": "4379c7e0d07d45fadb47996c33d32c92e077ee9c637df7438a7d465c4c31dea7",
    "test_000074.iamf": "7d2c4d622c7c7e6a9c15b64e81d6e52aef7cfda9558e6fd822991dcae9a2766a",
    "test_000076.iamf": "8129f1a21f4f340da9249985b8cd58f50ec1e64eef797f7d1e3d98118f4e0ba5",
    "test_000072_rendered_id_42_sub_mix_0_layout_0.wav": "31e25e256c4c6a7d68a1879f5809d5afeb643b6d2bb4bee484ab01a461353244",
    "test_000076_rendered_id_42_sub_mix_0_layout_0.wav": "08e6aceecb5fcc4e28eef87ec06ed1da2d9c4d9e7b5ebbb9894ed16378586fad",
    "sawtooth_10000_foa_48khz.wav": "47701b83e730649b457ca88ef2260622299f58a752f79cda62d6ff83f3d5cd01",
    "test_000203.iamf": "c25ce0d9456477b9e4dd659689c92ff3ab1ae8fd55fc46ff6dbfabdfa0b51306",
    "test_000203_rendered_id_42_sub_mix_0_layout_1.wav": "4cdb2acacd778fd471efb5ff532aae32a01dbe0fd1a0ab38efa675b6c73f33d0",
    "test_000003_s.mp4": "00382e5fb8bf106b933a4800a21ed861633c08280f961adfaa2e220a75d3eece",
    "test_000800.iamf": "547572776c3d5f206f910f6237a7d58e83ce2a75c866dc96836b7c44062a8cd7",
    "test_000801.iamf": "65e86350c9c58c3d2a88f92e8d12fc7380e4c2bb4175292b9ef2ce94574ff976",
    "test_000802.iamf": "5fdd2c6099c313c85ec6b11f99c3bb5e0f378f7a0e3833cadf8fe6697e6d269d",
    "test_000806.iamf": "3c22074d06532ff79f3460b2d02ff199ded7c1afda4e933c7d375c7b34b2faa0",
    "test_000807.iamf": "798302cc12373c013e88a5b23917b716ce0b29bbc5335af9685a12a91061838b",
    "test_000808.iamf": "ebe52a718df0805bc913e2cab84468e3c35564d69ce6c8f35aef31ac3a267159",
    "test_000812.iamf": "350f5417a8c203d762d6ac0615e8b400525bd9cc19bff0b75a27e4a3177c73bd",
    "test_000815.iamf": "51bf577bf11649946d9e4b43b539fddd5c26145e4c44c3b702a93882f4789ef1",
    "dialog_clip_stereo.wav": "814db6b20d1bca9e75c59c322aa32bc47c7d2baddaacc0f02593077ebb8e2b7f",
    "test_000900.iamf": "9d627afe712d830b331991cefc1cbedccb600cc0d9e6a1f435a4455681850dfe",
    "test_000903.iamf": "67a6c426d96ce43abfc2b68b881e383ea1c9007c35dd4204ec870eda1d99e45a",
    "test_001100.iamf": "e704fd1eee06d8a6559649ac5157cdc0f8705b2a120bff7ffbb7e5e79b5e02fa",
}
MAX_BYTES = 6 * 1024 * 1024


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    args.destination.mkdir(parents=True, exist_ok=True)
    for name, expected in FIXTURES.items():
        destination = args.destination / name
        if destination.exists():
            if destination.stat().st_size > MAX_BYTES or digest(destination.read_bytes()) != expected:
                raise SystemExit(f"Existing {name} does not match; not overwriting it")
            continue
        with urllib.request.urlopen(f"{BASE}/{name}", timeout=30) as response:
            data = response.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES or digest(data) != expected:
            raise SystemExit(f"Pinned IAMF reference hash mismatch: {name}")
        with tempfile.NamedTemporaryFile(dir=args.destination, delete=False) as output:
            temporary = Path(output.name)
            try:
                output.write(data)
                output.close()
                os.replace(temporary, destination)
            finally:
                temporary.unlink(missing_ok=True)
    print(args.destination.resolve())


if __name__ == "__main__":
    main()
