#!/usr/bin/env python3
"""Pack exactly one ESP-SR WakeNet model for the minimal Pet Base image."""

import argparse
import pathlib
import struct
import sys

_STRING_SIZE = 32
_REQUIRED_FILES = ("_MODEL_INFO_", "wn9_data", "wn9_index")


def fixed_string(value: str) -> bytes:
    encoded = value.encode("ascii")
    if len(encoded) >= _STRING_SIZE:
        raise ValueError(f"name is too long for ESP-SR model package: {value!r}")
    return encoded.ljust(_STRING_SIZE, b"\0")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=pathlib.Path, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()

    model_dir = args.model_dir.resolve()
    if not model_dir.is_dir():
        raise ValueError(f"model directory does not exist: {model_dir}")

    files: list[tuple[str, bytes]] = []
    for name in _REQUIRED_FILES:
        path = model_dir / name
        if not path.is_file():
            raise ValueError(f"required WakeNet model file is missing: {path}")
        files.append((name, path.read_bytes()))

    model_name = model_dir.name
    header_size = 4 + 32 + 4 + len(files) * (32 + 4 + 4)
    header = bytearray(struct.pack("<I", 1))
    header.extend(fixed_string(model_name))
    header.extend(struct.pack("<I", len(files)))

    offset = header_size
    payload = bytearray()
    for name, content in files:
        header.extend(fixed_string(name))
        header.extend(struct.pack("<I", offset))
        header.extend(struct.pack("<I", len(content)))
        payload.extend(content)
        offset += len(content)

    if len(header) != header_size:
        raise RuntimeError("internal model-package size calculation mismatch")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(header + payload)
    print(f"packed {model_name}: {args.output} ({args.output.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, RuntimeError) as error:
        print(f"pack_pet_wakenet_model.py: {error}", file=sys.stderr)
        raise SystemExit(1)
