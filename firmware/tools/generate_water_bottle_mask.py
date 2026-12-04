#!/usr/bin/env python3
"""Export the offline water-bottle study's 53x40 silhouette as a bitmask.

Requires NumPy and Pillow, like the visual study. Use --check to verify that
its checked-in generated header is current; firmware does not require Python.
"""
import argparse
from pathlib import Path
from render_water_bottle_study import bottle_mask

ROOT=Path(__file__).resolve().parents[1]
OUT=ROOT/'main/pet/face/water_bottle_mask.generated.h'

def generate():
    values=bottle_mask().flatten(); packed=[]
    for i in range(0,len(values),8):
        value=0
        for bit in range(8):
            if i+bit<len(values) and values[i+bit]: value|=1<<bit
        packed.append(value)
    rows=['    '+', '.join(f'0x{x:02x}' for x in packed[i:i+16])+',' for i in range(0,len(packed),16)]
    return ('/* SPDX-License-Identifier: MIT */\n#pragma once\n\n#include <array>\n#include <cstdint>\n\n'
            'namespace pet::face {\n// 53x40 target silhouette, authored by render_water_bottle_study.py.\n'
            'inline constexpr std::array<uint8_t, 265> kWaterBottleMask = {\n'+'\n'.join(rows)+'\n};\n}\n')

def main():
    parser=argparse.ArgumentParser();parser.add_argument('--check',action='store_true');args=parser.parse_args()
    content=generate()
    if args.check:
        if not OUT.exists() or OUT.read_text()!=content: raise SystemExit(f'{OUT} is stale')
    else:
        OUT.write_text(content)

if __name__=='__main__':main()
