#!/usr/bin/env python3
"""Rewrites Sources/GuffyCore/KnownModels.swift from a llama.cpp checkout.

Run it when the packed engine changes:  scripts/known-models.py ~/src/llama.cpp b13171
"""
import pathlib, re, sys

checkout, build = sys.argv[1:3]
text = pathlib.Path(checkout, "src/llama-arch.cpp").read_text()
block = text[text.index("LLM_ARCH_NAMES = {"):]
block = block[: block.index("};")]
names = sorted(n for n in re.findall(r'"([^"]+)"', block) if n != "(unknown)")

lines, line = [], "        "
for name in names:
    item = f'"{name}", '
    if len(line) + len(item) > 110:
        lines.append(line.rstrip())
        line = "        "
    line += item
lines.append(line.rstrip())

out = pathlib.Path(__file__).parent.parent / "Sources/GuffyCore/KnownModels.swift"
out.write_text(
    "/// Which kinds of model the packed engine can open. "
    "Written by scripts/known-models.py from llama.cpp's own list.\n"
    "enum KnownModels {\n"
    f'    static let engineBuild = "{build}"\n\n'
    "    static let architectures: Set<String> = [\n" + "\n".join(lines) + "\n    ]\n}\n"
)
print(f"{len(names)} kinds of model written for {build}")
