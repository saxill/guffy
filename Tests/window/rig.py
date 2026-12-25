#!/usr/bin/env python3
"""Runs the real popup page in WebKit on Linux, joined to the real Guffy session.

This is everything in the app except the Mac window around it. Needs python3-gi, gir1.2-webkit2-4.1
and a display (xvfb-run works).

    rig.py MODEL.gguf SCRIPT.py OUTPUT_FOLDER

SCRIPT.py defines `def steps(rig)`, a generator: yield a number to wait that many seconds, or a
JavaScript condition to wait until it is true.
"""
import json, os, runpy, secrets, subprocess, sys, threading, time
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import GLib, Gtk, WebKit2

HERE = os.path.dirname(os.path.abspath(__file__))
PAGE = os.path.join(HERE, "../../Sources/Guffy/ui/popup.html")
GUFFY = os.environ.get("GUFFY", os.path.join(HERE, "../../.build/release/Guffy")).split()
SIZES = {"popup": (600, 540), "look": (760, 620), "chat": (760, 620)}


class Rig:
    def __init__(self, model, out, dark=False):
        self.out, self.frames, self.console = out, [], []
        os.makedirs(out, exist_ok=True)
        self.process = subprocess.Popen(GUFFY + ["session", model], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", dark)
        manager = WebKit2.UserContentManager()
        manager.connect("script-message-received::guffy", self.from_page)
        manager.register_script_message_handler("guffy")
        self.view = WebKit2.WebView(user_content_manager=manager)
        self.view.get_settings().set_enable_write_console_messages_to_stdout(True)
        self.window = Gtk.Window()
        self.window.set_default_size(*SIZES["popup"])
        self.window.add(self.view)
        self.window.show_all()
        page = open(PAGE).read().replace("NONCE", secrets.token_hex(16))
        self.view.load_html(page, None)
        threading.Thread(target=self.read, daemon=True).start()

    def from_page(self, _, result):
        line = result.get_js_value().to_string()
        message = json.loads(line)
        if message["do"] == "size":
            width, height = SIZES[message["view"]]
            self.window.resize(width, min(max(message["height"], 220), 720) or height if message["view"] == "popup" else height)
        else:
            self.process.stdin.write(line + "\n")

    def read(self):
        for line in self.process.stdout:
            GLib.idle_add(self.js, f"guffy.receive({json.dumps(line)})")

    def js(self, code, then=None):
        def finished(view, result):
            try:
                value = view.evaluate_javascript_finish(result).to_string()
            except GLib.Error as error:
                value = f"ERROR {error.message}"
                print(code[:80], value, file=sys.stderr)
            if then: then(value)
        self.view.evaluate_javascript(code, -1, None, None, None, finished)
        return False

    def picture(self, name):
        def finished(view, result):
            view.get_snapshot_finish(result).write_to_png(os.path.join(self.out, name + ".png"))
        self.view.get_snapshot(WebKit2.SnapshotRegion.VISIBLE, WebKit2.SnapshotOptions.NONE, None, finished)

    def film(self, on, every=100):
        self.filming = on
        def frame():
            if not self.filming: return False
            name = f"frame{len(self.frames):04d}"
            self.frames.append(time.time())
            self.picture(name)
            return True
        if on: GLib.timeout_add(every, frame)

    def run(self, steps):
        def advance(*_):
            try: wait = next(steps)
            except StopIteration:
                GLib.timeout_add(300, Gtk.main_quit)
                return False
            if isinstance(wait, (int, float)): GLib.timeout_add(int(wait * 1000), advance)
            else: poll(wait, time.time())
            return False
        def poll(condition, since):
            def answer(value):
                if value == "true": advance()
                elif time.time() - since > 40:
                    print("gave up waiting for", condition, file=sys.stderr); os._exit(1)
                else: GLib.timeout_add(60, lambda: self.js(f"!!({condition})", answer) and False)
            self.js(f"!!({condition})", answer)
        GLib.timeout_add(200, advance)
        Gtk.main()
        self.process.stdin.close()
        self.process.wait(5)


if __name__ == "__main__":
    model, script, out = sys.argv[1:4]
    rig = Rig(model, out, dark=os.environ.get("DARK") == "1")
    rig.run(runpy.run_path(script)["steps"](rig))
