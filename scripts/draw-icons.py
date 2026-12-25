#!/usr/bin/env python3
"""Draws Guffy: the face in the popup, the app icon and the icon that .gguf files get in Finder.

Needs rsvg-convert and Pillow. The results are in the repository, so nobody has to run this to build the app.
"""
import io, math, pathlib, subprocess
from PIL import Image

HERE = pathlib.Path(__file__).parent.parent
FUR, SHADE, INK = "#f5b400", "#d99a00", "#211800"


def fluff(cx, cy, r, bumps, depth, turn=0.0):
    """A round cloud: arcs between points on a circle."""
    points = [(cx + r * math.cos(turn + 2 * math.pi * i / bumps), cy + r * math.sin(turn + 2 * math.pi * i / bumps)) for i in range(bumps)]
    path = f"M{points[0][0]:.1f} {points[0][1]:.1f}"
    for x, y in points[1:] + points[:1]:
        path += f"A{depth} {depth} 0 0 1 {x:.1f} {y:.1f}"
    return path + "Z"


def eyes(cx, cy, s, look=(0.0, 0.0)):
    out = ""
    for side in (-1, 1):
        x = cx + side * 13 * s
        out += f'<circle cx="{x:.1f}" cy="{cy:.1f}" r="{10.5 * s:.1f}" fill="#fff"/>'
        out += f'<circle cx="{x + look[0] * s:.1f}" cy="{cy + look[1] * s:.1f}" r="{5.2 * s:.1f}" fill="{INK}"/>'
        out += f'<circle cx="{x + (look[0] + 1.8) * s:.1f}" cy="{cy + (look[1] - 1.8) * s:.1f}" r="{1.6 * s:.1f}" fill="#fff"/>'
    return out


face = (f'<path d="{fluff(50, 50, 37, 13, 10.2, 0.2)}" fill="{FUR}"/>'
        f'<path d="M36 84q2 7-4 9M64 84q-2 7 4 9" stroke="{SHADE}" stroke-width="5" stroke-linecap="round" fill="none"/>'
        + eyes(50, 45, 1, (1.6, 1.2))
        + f'<path d="M42 62q8 7.5 16 0" stroke="{INK}" stroke-width="3.6" stroke-linecap="round" fill="none"/>')

# The app: Guffy looking over the edge of an open folder of a page.
app = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
<rect x="100" y="100" width="824" height="824" rx="185" fill="#26241f"/>
<g transform="translate(222 176) scale(5.8)">{face}</g>
<path d="M100 660h824v79a185 185 0 0 1-185 185H285a185 185 0 0 1-185-185z" fill="#fbfaf4"/>
<g stroke="#cfccbf" stroke-width="22" stroke-linecap="round"><path d="M236 748h330M236 822h210"/></g>
<g fill="{FUR}"><ellipse cx="372" cy="664" rx="52" ry="36"/><ellipse cx="652" cy="664" rx="52" ry="36"/></g>
</svg>'''

page = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
<path d="M232 60h380l220 220v640a44 44 0 0 1-44 44H232a44 44 0 0 1-44-44V104a44 44 0 0 1 44-44z" fill="#fdfcf8" stroke="#d4d1c5" stroke-width="10"/>
<path d="M612 60v176a44 44 0 0 0 44 44h176z" fill="#e9e6da" stroke="#d4d1c5" stroke-width="10" stroke-linejoin="round"/>
<g transform="translate(270 290) scale(4.8)">{face}</g>
<text x="510" y="900" font-family="Inter" font-weight="700" font-size="118" text-anchor="middle" fill="#6b675a" letter-spacing="6">GGUF</text>
</svg>'''


def picture(svg, size):
    png = subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size)], input=svg.encode(), capture_output=True, check=True).stdout
    return Image.open(io.BytesIO(png)).convert("RGBA")


for name, svg in (("AppIcon", app), ("GGUFIcon", page)):
    (HERE / f"app/art/{name}.svg").write_text(svg)
    big = picture(svg, 1024)
    big.save(HERE / f"app/{name}.icns", append_images=[picture(svg, s) for s in (16, 32, 64, 128, 256, 512)])
picture(app, 256).save(HERE / "docs/icon.png")
(HERE / "app/art/face.svg").write_text(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">{face}</svg>')

popup = HERE / "Sources/Guffy/ui/popup.html"
text = popup.read_text()
start = text.index('<symbol id="guffy" viewBox="0 0 100 100">') + len('<symbol id="guffy" viewBox="0 0 100 100">')
popup.write_text(text[:start] + face + text[text.index("</symbol>"):])
