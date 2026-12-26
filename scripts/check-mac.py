#!/usr/bin/env python3
"""Checks a built Guffy.app on a real Mac: the reader, the engine, the sandbox and the clean-up.

    scripts/check-mac.py build/Guffy.app ~/Downloads/some-model.gguf

It changes nothing outside a temporary folder in your home folder, which it deletes. The window is
the one thing it can't see: double-click a .gguf file for that.
"""
import json, os, pathlib, platform, signal, subprocess, sys, tempfile, time

app, model = pathlib.Path(sys.argv[1]).resolve(), str(pathlib.Path(sys.argv[2]).expanduser().resolve())
guffy = str(app / "Contents/MacOS/Guffy") if app.suffix == ".app" else str(app)
failed = 0


def check(name, good, detail=""):
    global failed
    failed += not good
    print(f"{'ok    ' if good else 'FAILED'}  {name}{'  (' + str(detail) + ')' if detail != '' else ''}", flush=True)
    return good


def scratch():
    """The engines' temporary folders. On a Mac the app asks the system where they go, not TMPDIR."""
    where = tempfile.gettempdir()
    if platform.system() == "Darwin":
        where = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    return set(pathlib.Path(where).glob("guffy-engine-*"))


def engines():
    """Engines this script started, by the model they hold."""
    out = subprocess.run(["ps", "-axo", "pid=,args="], capture_output=True, text=True).stdout
    return [line.split()[0] for line in out.splitlines() if "llama-server --model " + model in line and "guffy-engine" not in line and "sandbox-exec" not in line]


class Session:
    def __init__(self):
        self.p = subprocess.Popen([guffy, "session", model], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def send(self, **message):
        self.p.stdin.write(json.dumps(message) + "\n")

    def until(self, *names):
        seen = []
        for line in self.p.stdout:
            seen.append(json.loads(line))
            if seen[-1]["event"] in names: break
        return seen


print(f"{platform.system()} {platform.mac_ver()[0]} on {platform.machine()}")
look = subprocess.run([guffy, "look", model], capture_output=True, text=True)
print(look.stdout or look.stderr)
check("reads the file", look.returncode == 0)

before = scratch()
s = Session()
s.send(do="look")
opened = s.until("opened", "unreadable")[-1]
mac = opened.get("mac", {})
check("knows this computer", mac.get("memory", 0) > 0 and mac.get("free", 0) > 0, {k: v for k, v in mac.items()})
if platform.system() == "Darwin" and mac.get("appleSilicon"):
    check("knows the graphics share", bool(mac.get("graphics")), mac.get("graphics"))
    # A virtual machine's chip has no published memory speed, so no estimate is the right answer.
    if "Virtual" not in mac.get("chip", ""):
        check("knows the chip's memory speed", bool(mac.get("bandwidth")), mac.get("bandwidth"))
choice = opened["choices"][opened["suggested"]]

s.send(do="load", context=4096)
state = s.until("ready", "failed")[-1]
if check("loads the model", state["event"] == "ready", round(state.get("seconds", 0), 1) if state["event"] == "ready" else state.get("text")):
    s.send(do="say", messages=[{"role": "user", "content": "Write a short story about a lighthouse."}])
    events = []
    while not events or events[-1]["event"] != "done":
        events += s.until("text", "thinking", "done")
        if len(events) == 150: s.send(do="stop")  # small models can go on for minutes
    text = "".join(e.get("text", "") for e in events if e["event"] in ("text", "thinking"))
    check("answers", len(text) > 0, repr(text[:70]))
    s.send(do="say", messages=[{"role": "user", "content": "Say hi."}])
    rate = 0
    while not rate:
        rate = s.until("done")[-1].get("perSecond") or -1
    print(f"        measured {rate:.1f} tokens a second, estimate {choice.get('speed')}")
    s.send(do="unload")
    time.sleep(1.5)
    check("unloading stops the engine", not engines(), engines() or "")
    s.send(do="load", context=4096)
    s.until("ready", "failed")
    check("loads again", len(engines()) == 1)
    check("the engine has its own temporary folder", len(scratch() - before) == 1, scratch() - before)
    s.p.send_signal(signal.SIGKILL)
    time.sleep(1.5)
    check("a crash leaves no engine behind", not engines(), engines() or "")
    check("no temporary folder is left behind", not scratch() - before, scratch() - before or "")
else:
    print(state.get("details", "")[-3000:])
    s.p.kill()

if platform.system() == "Darwin":
    with tempfile.TemporaryDirectory(prefix=".guffy-check-", dir=pathlib.Path.home()) as folder:
        secret = os.path.join(folder, "secret.txt")
        pathlib.Path(secret).write_text("private")

        def box(tool, *arguments):
            return subprocess.run([guffy, "box", model, tool, *arguments], capture_output=True, timeout=30).returncode

        check("the box lets the engine read the model", box("/usr/bin/head", "-c", "4", model) == 0)
        check("the box hides other files in the home folder", box("/bin/cat", secret) != 0)
        check("the box stops writing", box("/usr/bin/touch", os.path.join(folder, "new")) != 0 and not os.path.exists(os.path.join(folder, "new")))
        with tempfile.TemporaryDirectory(prefix="guffy-other-") as other:  # where other apps keep temporary files
            new = os.path.join(other, "new")
            check("the box stops writing to other apps' temporary files", box("/usr/bin/touch", new) != 0 and not os.path.exists(new))
        ask = ["/usr/bin/defaults", "read", "-g"]  # answered by a macOS service, not read from a file
        check("the box can't ask macOS services for things", box(*ask) != 0)
        check("without the box the service answers", subprocess.run(ask, capture_output=True).returncode == 0)
        check("the box stops the internet", box("/usr/bin/curl", "--silent", "--max-time", "8", "https://www.apple.com") != 0)
        check("without the box the same address works", subprocess.run(["/usr/bin/curl", "--silent", "--output", "/dev/null", "--max-time", "8", "https://www.apple.com"]).returncode == 0)

print("\nAll good." if not failed else f"\n{failed} failed.")
sys.exit(1 if failed else 0)
