#!/usr/bin/env python3
"""Turns the pictures from Tests/window/demo.py into docs/demo.gif.  make-gif.py FRAMES_FOLDER"""
import glob, pathlib, subprocess, sys, tempfile
from PIL import Image

HERE = pathlib.Path(__file__).parent.parent
frames = sorted(glob.glob(sys.argv[1] + "/frame*.png"))
with tempfile.TemporaryDirectory() as folder:
    for i, name in enumerate(frames):
        picture = Image.open(name).convert("RGB")
        canvas = Image.new("RGB", (800, 660), "#cfd6d2")
        canvas.paste(picture, ((800 - picture.width) // 2, (660 - picture.height) // 2))
        canvas.save(f"{folder}/{i:04d}.png")
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", "10", "-i", f"{folder}/%04d.png", "-vf",
                    "split[a][b];[a]palettegen=max_colors=96:stats_mode=diff[p];[b][p]paletteuse=dither=none:diff_mode=rectangle",
                    str(HERE / "docs/demo.gif")], check=True)
print(f"{len(frames)} pictures, {(HERE / 'docs/demo.gif').stat().st_size / 1e6:.1f} MB")
