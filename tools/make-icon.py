#!/usr/bin/env python3
"""Generate the app icon (256x256 PNG) — no external assets, no fonts."""
import sys
from PIL import Image, ImageDraw

S = 256
BG = (27, 40, 56, 255)      # Steam-ish dark slate
EDGE = (44, 62, 84, 255)
FG = (102, 192, 244, 255)   # Steam link blue

img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(img)

d.rounded_rectangle([8, 8, S - 8, S - 8], radius=54, fill=BG, outline=EDGE, width=4)


def arrow(draw, x_from, x_to, y, shaft=26, head=34):
    """A horizontal arrow with the point at x_to."""
    sign = 1 if x_to > x_from else -1
    tip = x_to
    base = tip - sign * head
    draw.rectangle([min(x_from, base), y - shaft // 2, max(x_from, base), y + shaft // 2], fill=FG)
    draw.polygon(
        [(tip, y), (base, y - head // 2 - 2), (base, y + head // 2 + 2)],
        fill=FG,
    )


arrow(d, 62, 194, 100)
arrow(d, 194, 62, 156)

img.save(sys.argv[1] if len(sys.argv) > 1 else "droiddeck-steam-mover.png")
