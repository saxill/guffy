#!/usr/bin/env python3
"""Runs the Swift and the Rust reader on the same files and reports any difference.

    scripts/compare-cores.py SWIFT_GUFFY RUST_GUFFY [MODEL.gguf …]
"""
import json, os, pathlib, subprocess, sys, tempfile

swift, rust = (str(pathlib.Path(p).resolve()) for p in sys.argv[1:3])
here = pathlib.Path(__file__).resolve().parent.parent


def run(program, file):
    done = subprocess.run([program, "json", file], capture_output=True, timeout=60)
    try:
        report = json.loads(done.stdout.decode("utf-8", "replace").replace("a newer one from Homebrew", "a newer llama.cpp on this computer"))
        report["folder"] = os.path.realpath(report["folder"])
    except ValueError:
        report = None
    # Two sentences differ on purpose.
    return done.returncode, report, done.stderr.decode("utf-8", "replace").replace("on a Mac.", "here.")


with tempfile.TemporaryDirectory() as folder:
    subprocess.run([sys.executable, "-I", str(here / "rust/core/make-test-files.py"), folder], check=True)
    files = sorted(str(p) for p in pathlib.Path(folder).iterdir()) + sys.argv[3:]
    differ = [f for f in files if run(swift, f) != run(rust, f)]
print(f"{len(files)} files, {len(differ)} differ")
for f in differ[:20]:
    print("  " + os.path.basename(f))
sys.exit(bool(differ))
