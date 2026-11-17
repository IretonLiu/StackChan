#!/usr/bin/env python3
"""Pack selected ESP-SR models for the minimal Pet Base image."""

import argparse
import pathlib
import struct
import sys

_STRING_SIZE = 32
_REQUIRED_FILES = {
    "wn9_histackchan_tts3": ("_MODEL_INFO_", "wn9_data", "wn9_index"),
    "vadnet1_medium": ("_MODEL_INFO_", "vadn1_data", "vadn1_index"),
    "nsnet2": ("_MODEL_INFO_", "nsnet2_data", "nsnet2_index"),
}


def fixed_string(value: str) -> bytes:
    encoded = value.encode("ascii")
    if len(encoded) >= _STRING_SIZE:
        raise ValueError(f"name is too long for ESP-SR model package: {value!r}")
    return encoded.ljust(_STRING_SIZE, b"\0")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=pathlib.Path, required=True, action="append")
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()

    models: list[tuple[str, list[tuple[str, bytes]]]] = []
    for directory in args.model_dir:
        model_dir = directory.resolve()
        if not model_dir.is_dir():
            raise ValueError(f"model directory does not exist: {model_dir}")
        model_name = model_dir.name
        if model_name not in _REQUIRED_FILES:
            raise ValueError(f"unsupported model: {model_name}")
        if any(existing == model_name for existing, _ in models):
            raise ValueError(f"duplicate model: {model_name}")
        files: list[tuple[str, bytes]] = []
        for name in _REQUIRED_FILES[model_name]:
            path = model_dir / name
            if not path.is_file():
                raise ValueError(f"required model file is missing: {path}")
            files.append((name, path.read_bytes()))
        models.append((model_name, files))

    header_size = 4 + sum(32 + 4 + len(files) * (32 + 4 + 4) for _, files in models)
    header = bytearray(struct.pack("<I", len(models)))
    offset = header_size
    payload = bytearray()
    for model_name, files in models:
        header.extend(fixed_string(model_name))
        header.extend(struct.pack("<I", len(files)))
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
    print(f"packed {', '.join(name for name, _ in models)}: {args.output} ({args.output.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, RuntimeError) as error:
        print(f"pack_pet_wakenet_model.py: {error}", file=sys.stderr)
        raise SystemExit(1)
