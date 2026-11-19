#!/usr/bin/env python3
"""Render selected authored poses with shell-clipped lids for visual review.

Requires the sibling Kiwi Studio CLI, rsvg-convert and Pillow. This is an SVG
approximation of the device's scanline renderer, not a device screenshot.
"""
from __future__ import annotations

import argparse
import copy
import json
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

SVG = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG)
FIRMWARE = Path(__file__).resolve().parents[1]


def clip_and_order(svg: Path, nodes: list[dict]) -> None:
    tree = ET.parse(svg)
    root = tree.getroot()
    children = list(root)
    if len(children) != len(nodes) + 1 or children[0].tag != f"{{{SVG}}}rect":
        raise ValueError("Studio export does not contain one path per visible node")
    paths = children[1:]
    if any(path.tag != f"{{{SVG}}}path" for path in paths):
        raise ValueError("Studio export contains a non-path node")
    shell_index = next(i for i, node in enumerate(nodes) if not node.get("occluder", False))
    shell = paths[shell_index]
    color = nodes[shell_index]["style"]["color"]
    defs = ET.Element(f"{{{SVG}}}defs")
    clip = ET.SubElement(defs, f"{{{SVG}}}clipPath", {"id": "shell"})
    ET.SubElement(clip, f"{{{SVG}}}path", {"d": shell.attrib["d"]})
    root.insert(1, defs)
    for node, path in zip(nodes, paths, strict=True):
        root.remove(path)
        if node.get("occluder", False):
            path.set("clip-path", "url(#shell)")
            path.set("fill", "rgb(%d,%d,%d)" % tuple(color))
    for index in sorted(range(len(nodes)), key=lambda i: nodes[i].get("layer", 0)):
        root.append(paths[index])
    tree.write(svg, encoding="unicode")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--studio", type=Path, default=FIRMWARE.parent.parent / "kiwi-studio/build/kiwi_studio")
    parser.add_argument("--source", type=Path, default=FIRMWARE / "pet_faces/kiwi_v2.petface.json")
    parser.add_argument("--output", type=Path, default=FIRMWARE / "previews/emotion-study")
    args = parser.parse_args()
    document = json.loads(args.source.read_text())
    names = ("idle", "angry", "sad")
    poses = {pose["id"] for pose in document["poses"]}
    if not set(names) <= poses:
        raise ValueError("the scene must contain idle, angry and sad poses")
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="kiwi-pose-review-") as temp:
        for name in names:
            scene = copy.deepcopy(document)
            goal_id = scene["animations"]["default_goal"]
            goal = next(goal for goal in scene["animations"]["goals"] if goal["id"] == goal_id)
            goal["pose"] = name
            goal["programs"] = []  # Snapshot the pose, not idle blink or ear motion.
            input_path = Path(temp) / f"{name}.petface.json"
            input_path.write_text(json.dumps(scene))
            svg = args.output / f"{name}.svg"
            png = args.output / f"{name}.png"
            subprocess.run([str(args.studio), "--export-svg-frame", str(input_path), "0", str(svg)], check=True)
            clip_and_order(svg, document["nodes"])
            subprocess.run(["rsvg-convert", "-o", str(png), str(svg)], check=True)
    sheet = Image.new("RGB", (960, 280), (248, 245, 237))
    draw = ImageDraw.Draw(sheet)
    font = ImageFont.load_default(size=18)
    for index, name in enumerate(names):
        image = Image.open(args.output / f"{name}.png").convert("RGB")
        if image.size != (320, 240):
            raise ValueError(f"unexpected preview dimensions for {name}: {image.size}")
        sheet.paste(image, (index * 320, 0))
        draw.text((index * 320 + 160, 252), name.title(), fill=(7, 16, 24), font=font, anchor="mt")
    sheet.save(args.output / "comparison.png")
    print(f"Wrote pose previews to {args.output}")


if __name__ == "__main__":
    main()
