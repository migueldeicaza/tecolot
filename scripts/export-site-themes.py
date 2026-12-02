#!/usr/bin/env python3
"""Export Tecolot's bundled themes into a compact JSON index for the website."""

from __future__ import annotations

import json
import pathlib
import sys


def hex_to_rgb(color: str) -> tuple[float, float, float]:
    value = color.strip().lstrip("#")
    if len(value) == 3:
        value = "".join(ch * 2 for ch in value)
    if len(value) != 6:
        raise ValueError(f"Unsupported hex color: {color!r}")
    return (
        int(value[0:2], 16) / 255.0,
        int(value[2:4], 16) / 255.0,
        int(value[4:6], 16) / 255.0,
    )


def relative_luminance(color: str) -> float:
    def linearize(channel: float) -> float:
        if channel <= 0.04045:
            return channel / 12.92
        return ((channel + 0.055) / 1.055) ** 2.4

    r, g, b = hex_to_rgb(color)
    return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)


def contrast_ratio(a: str, b: str) -> float:
    la = relative_luminance(a)
    lb = relative_luminance(b)
    hi, lo = (la, lb) if la >= lb else (lb, la)
    return (hi + 0.05) / (lo + 0.05)


def main() -> int:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    themes_dir = repo_root / "Tecolot" / "Profiles" / "Resources" / "Themes"
    output_path = repo_root / "website" / "public" / "assets" / "themes.json"

    if not themes_dir.is_dir():
        print(f"error: themes directory not found: {themes_dir}", file=sys.stderr)
        return 1

    entries = []
    for path in sorted(themes_dir.glob("*.json")):
        raw = json.loads(path.read_text(encoding="utf-8"))
        bg = raw["background"]
        fg = raw["foreground"]
        lum = relative_luminance(bg)
        ratio = contrast_ratio(fg, bg)
        entries.append(
            {
                "id": path.stem,
                "name": raw["name"],
                "kind": "light" if lum >= 0.35 else "dark",
                "luminance": round(lum, 4),
                "contrast": round(ratio, 2),
                "bg": bg,
                "fg": fg,
                "cursor": raw.get("cursor", fg),
                "selection": raw.get("selectionBackground", ""),
                "ansi": raw["ansi"],
            }
        )

    entries.sort(key=lambda item: item["name"].casefold())
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(
        json.dumps(entries, separators=(",", ":"), ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    dark_count = sum(1 for item in entries if item["kind"] == "dark")
    light_count = len(entries) - dark_count
    print(f"Wrote {len(entries)} themes ({dark_count} dark, {light_count} light) to {output_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
