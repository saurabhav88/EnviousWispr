#!/usr/bin/env python3
"""Paint the Sunlit light-mode backdrop pictures from the website's sunrise wall (#5452).

The app's light look shows the enviouswispr.com home page wall: lavender shade with still,
rosy-peach sunrise rays. This script takes the ray shapes from the website's own hero picture
and paints them in the four Sunlit colors from DESIGN.md's values block:

- sunlit-canvas.jpg: the stronger layer between the window's cards
  (Color.stSunlitCanvasShade -> Color.stSunlitCanvasSun);
- sunlit-page.jpg: the lighter layer under pages, the sidebar, sheets and pop-ups
  (Color.stSunlitPageShade -> Color.stSunlitPageSun);
- sunlit-art.json: the colors and settings used, so SunlitArtSyncTests can fail when a
  Sunlit color changes in DESIGN.md without re-running this script.

The ray settings are the ones the founder approved in the mock after the Skydive design review
(rays 10% up and left, 15% more contrast, crisper edges).

Usage (needs numpy and pillow):
  uv run -q --no-project --with numpy --with pillow \
    python3 scripts/design/generate-sunlit-art.py
"""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

REPO = Path(__file__).resolve().parents[2]
BOOK = REPO / "DESIGN.md"
HERO = REPO / "website/src/assets/home/hero-light.png"
OUT = REPO / "Sources/EnviousWisprAppKit/Resources"
FENCE = re.compile(r"^```json design-tokens\n(.*?)^```$", re.MULTILINE | re.DOTALL)

# The wall region of the hero picture (pixels), its blur, and the approved ray tweaks.
WALL_CROP = (0, 0, 1090, 1150)
# The approved mock moved the rays 10% up and left. Taking a 10% smaller wall region whose
# top-left corner sits 10% lower and further right does that without inventing any edge
# (a padded shift streaked or mirrored the borders). The region ends before the window frame
# and the table top.
RAY_CROP = (154, 412, 1000, 1150)
FIRST_BLUR = 5
RAY_BLUR = 2
RAY_SHIFT = 0.10  # recorded only: RAY_CROP already applies it
RAY_CONTRAST = 1.15
# Output size: the mock's 820 x 880 pt window at 2x.
SIZE = (1640, 1760)
QUALITY = 90

LAYERS = {
    "sunlit-canvas.jpg": ("Color.stSunlitCanvasShade", "Color.stSunlitCanvasSun"),
    "sunlit-page.jpg": ("Color.stSunlitPageShade", "Color.stSunlitPageSun"),
}


def light_rgb(colors: dict, key: str) -> np.ndarray:
    entry = colors[key]
    r, g, b, a = entry["light"]
    if a != 1:
        raise SystemExit(f"{key} light value must be opaque")
    return np.array([r, g, b], float) * 255


def hex_of(rgb: np.ndarray) -> str:
    return "#" + "".join(f"{int(round(v)):02x}" for v in rgb)


def ray_mask() -> np.ndarray:
    hero = Image.open(HERO).convert("RGB").crop(WALL_CROP).filter(ImageFilter.GaussianBlur(FIRST_BLUR))
    wall = hero.crop(RAY_CROP).filter(ImageFilter.GaussianBlur(RAY_BLUR))
    red = np.asarray(wall, float)[..., 0]
    lo, hi = np.percentile(red, 3), np.percentile(red, 97)
    s = np.clip((red - lo) / (hi - lo), 0, 1)
    s = np.clip((s - 0.5) * RAY_CONTRAST + 0.5, 0, 1)
    s = s * s * (3 - 2 * s)
    resized = Image.fromarray((s * 65535).astype(np.uint16)).resize(SIZE, Image.LANCZOS)
    return np.clip(np.asarray(resized, float) / 65535, 0, 1)[..., None]


def main() -> None:
    blocks = FENCE.findall(BOOK.read_text())
    if len(blocks) != 1:
        raise SystemExit(f"expected one design-tokens block, found {len(blocks)}")
    colors = json.loads(blocks[0])["colors"]
    mask = ray_mask()
    record = {
        "hero_sha256": hashlib.sha256(HERO.read_bytes()).hexdigest(),
        "size": list(SIZE),
        "ray_shift": RAY_SHIFT,
        "ray_contrast": RAY_CONTRAST,
        "ray_blur": RAY_BLUR,
        "layers": {},
    }
    for name, (shade_key, sun_key) in LAYERS.items():
        shade, sun = light_rgb(colors, shade_key), light_rgb(colors, sun_key)
        pixels = shade * (1 - mask) + sun * mask
        Image.fromarray(np.clip(pixels + 0.5, 0, 255).astype("uint8")).save(
            OUT / name, quality=QUALITY, optimize=True)
        record["layers"][name] = {shade_key: hex_of(shade), sun_key: hex_of(sun)}
        print(f"wrote {name}: {hex_of(shade)} -> {hex_of(sun)}")
    (OUT / "sunlit-art.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    print("wrote sunlit-art.json")


if __name__ == "__main__":
    main()
