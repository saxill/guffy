#!/usr/bin/env python3
"""Checks the Linux engine box: what is inside it can read the model, and nothing else of yours.

    scripts/check-box.py rust/core/target/release/guffy
"""
import http.server, json, os, pathlib, struct, subprocess, sys, tempfile, threading, time

guffy = str(pathlib.Path(sys.argv[1]).resolve())
failed = 0


def check(name, good):
    global failed
    failed += not good
    print(f"{'ok    ' if good else 'FAILED'}  {name}", flush=True)


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass


with tempfile.TemporaryDirectory(dir=pathlib.Path.home()) as folder:
    model, other = f"{folder}/model.gguf", f"{folder}/private.txt"
    pathlib.Path(model).write_text("model")
    pathlib.Path(other).write_text("secret")

    def box(*command):
        return subprocess.run([guffy, "box", model, *command], capture_output=True, text=True, timeout=30)

    check("the box lets the engine read the model", box("/usr/bin/cat", model).stdout == "model")
    check("the box hides other files in the home folder", "secret" not in box("/usr/bin/cat", other).stdout)
    box("/usr/bin/touch", f"{folder}/written")
    box("/usr/bin/cp", "/usr/bin/true", model)
    check("the box stops writing", not os.path.exists(f"{folder}/written") and pathlib.Path(model).read_text() == "model")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    ask = ["/usr/bin/curl", "-s", "-m", "5", "--noproxy", "*", f"http://127.0.0.1:{server.server_port}/"]
    check("the box stops the internet", box(*ask).returncode != 0)
    check("without the box the same address works", subprocess.run(ask, capture_output=True).returncode == 0)

    python = "/usr/bin/python3"
    for name, code in [("UDP", "socket.socket(socket.AF_INET, socket.SOCK_DGRAM)"),
                       ("local sockets", "socket.socket(socket.AF_UNIX)")]:
        check(f"the box stops {name}", "PermissionError" in box(python, "-I", "-c", f"import socket; {code}").stderr)
    if os.uname().machine == "x86_64":
        x32 = "import ctypes; c = ctypes.CDLL(None, use_errno=True); c.syscall(0x40000000 | 41, 2, 1, 0); print(ctypes.get_errno())"
        check("the box stops x32 calls", box(python, "-I", "-c", x32).stdout.strip() == "1")
    def refused(path, mode):
        return "PermissionError" in box(python, "-I", "-c", f"open({path!r}, {mode!r})").stderr

    # The box opens the graphics devices, and nothing else in /dev.
    check("the box stops other devices", refused("/dev/zero", "wb"))
    with tempfile.NamedTemporaryFile("w", dir="/dev/shm") as shared:
        check("the box hides other programs' shared memory", refused(shared.name, "r"))
    for card in sorted(pathlib.Path("/dev/dri").glob("card*")):
        if os.access(card, os.R_OK | os.W_OK):
            check(f"the box stops the screen's own device, {card.name}", refused(str(card), "r+b"))

    listen = "import socket; s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(); print('yes')"
    check("the engine can still listen on this computer", box(python, "-I", "-c", listen).stdout.strip() == "yes")



def small_model():
    """The least a model file needs for Guffy to offer to load it."""
    def text(x): return struct.pack("<Q", len(x)) + x.encode()
    def field(key, kind, value): return text(key) + struct.pack("<I", kind) + value
    fields = [field("general.architecture", 8, text("llama")), field("llama.block_count", 4, struct.pack("<I", 1)),
              field("tokenizer.chat_template", 8, text("{{ messages }}"))]
    tensor = text("token_embd.weight") + struct.pack("<IQIQ", 1, 8, 0, 0)
    head = b"GGUF" + struct.pack("<IQQ", 3, 1, len(fields)) + b"".join(fields) + tensor
    return head + bytes(-len(head) % 32) + bytes(32)


# An engine that dies with the graphics card gets one more go, on the processor.
with tempfile.TemporaryDirectory(dir=pathlib.Path.home()) as folder:
    model, engine = f"{folder}/model.gguf", pathlib.Path(folder, "engine", "llama-server")
    pathlib.Path(model).write_bytes(small_model())
    engine.parent.mkdir()
    engine.write_text("#!/bin/sh\nexit 1\n")
    engine.chmod(0o755)
    session = subprocess.Popen([guffy, "session", model], env={**os.environ, "GUFFY_RESOURCES": folder},
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    session.stdin.write('{"do":"look"}\n{"do":"load","context":4096}\n')
    session.stdin.flush()
    time.sleep(5)
    events = [json.loads(line) for line in session.communicate(timeout=30)[0].splitlines()]
    loads = [e["engine"] for e in events if e["event"] == "loading"]
    check("a failed load is tried again on the processor", len(loads) == 2 and "processor" in loads[1])
    check("and reported once if that fails too", [e["event"] for e in events].count("failed") == 1)

print("All good." if not failed else f"{failed} failed.")
sys.exit(bool(failed))
