"""Regenerate the DSH-LIVE launcher icons from the 1024 px source art.

Writes, for the default launcher only (ic_launcher / ic_launcher_round /
ic_launcher_foreground), all five density buckets. The three optional icon sets
(night / frost / ink) are left untouched.

The adaptive foreground is the artwork with its backdrop *faded out radially*:
the adaptive launcher paints `ic_launcher_background.xml` behind it and crops
the pair to a circle / squircle / rounded square, so an opaque square left in
the foreground shows up as corners on a circular home screen. A luminance
threshold was tried first and left a white smear where the art's own glow is
brightest; a radial falloff follows the art's shape instead.

Usage: python tool/make_launcher_icons.py
"""

import math
import os

from PIL import Image, ImageDraw

SRC = r"D:\Antigravity\项目区\dsh-live-icon-1024.png"
RES = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "android", "app", "src", "main", "res",
)

# density suffix -> (legacy px, adaptive foreground px)
BUCKETS = [
    ("mdpi", 48, 108),
    ("hdpi", 72, 162),
    ("xhdpi", 96, 216),
    ("xxhdpi", 144, 324),
    ("xxxhdpi", 192, 432),
]

# The orb sits inside this fraction of the art's width; outside it the pixels are
# the backdrop plus the orb's own glow, and only the glow is kept.
ORB_RADIUS = 0.335
# The glow is opaque right at the orb and gone by here.
GLOW_EDGE = 0.475


def rounded(size, radius_ratio=0.22):
    """The square icon with its corners rounded, as the legacy launcher wants."""
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    radius = int(size * radius_ratio)
    draw.rounded_rectangle((0, 0, size - 1, size - 1), radius=radius, fill=255)
    return mask


def circle(size):
    mask = Image.new("L", (size, size), 0)
    draw = ImageDraw.Draw(mask)
    draw.ellipse((0, 0, size - 1, size - 1), fill=255)
    return mask


def radial_fade(src):
    """The art with its backdrop faded away outside the orb.

    Inside ORB_RADIUS nothing changes. Between there and GLOW_EDGE the alpha
    falls off quadratically, which keeps the halo around the orb and drops the
    flat backdrop. That leaves a soft, roughly circular silhouette the adaptive
    launcher can crop without revealing corners.
    """
    out = src.convert("RGBA")
    pixels = out.load()
    width, height = out.size
    cx, cy = width / 2.0, height / 2.0
    inner = ORB_RADIUS * width
    outer = GLOW_EDGE * width
    for y in range(height):
        for x in range(width):
            distance = math.hypot(x + 0.5 - cx, y + 0.5 - cy)
            if distance <= inner:
                continue
            if distance >= outer:
                r, g, b, _ = pixels[x, y]
                pixels[x, y] = (r, g, b, 0)
                continue
            t = (distance - inner) / (outer - inner)
            r, g, b, _ = pixels[x, y]
            pixels[x, y] = (r, g, b, int(255 * (1.0 - t) ** 2))
    return out


def main():
    src = Image.open(SRC).convert("RGB")
    faded = radial_fade(src)

    for suffix, legacy, adaptive in BUCKETS:
        folder = os.path.join(RES, f"mipmap-{suffix}")

        # ic_launcher: rounded square, the shape most launchers fall back to.
        base = src.resize((legacy, legacy), Image.LANCZOS)
        out = base.convert("RGBA")
        out.putalpha(rounded(legacy))
        out.save(os.path.join(folder, "ic_launcher.png"), optimize=True)

        # ic_launcher_round: the same art, circular.
        out = base.convert("RGBA")
        out.putalpha(circle(legacy))
        out.save(os.path.join(folder, "ic_launcher_round.png"), optimize=True)

        # ic_launcher_foreground: the orb and its halo, on transparency. The
        # launcher crops the pair to a 66 % safe zone, so the art sits at 72 %
        # and centred.
        canvas = Image.new("RGBA", (adaptive, adaptive), (0, 0, 0, 0))
        inner = int(adaptive * 0.72)
        art = faded.resize((inner, inner), Image.LANCZOS)
        offset = (adaptive - inner) // 2
        canvas.alpha_composite(art, (offset, offset))
        canvas.save(os.path.join(folder, "ic_launcher_foreground.png"), optimize=True)

        print(f"{suffix}: legacy {legacy}, foreground {adaptive}")


if __name__ == "__main__":
    main()
