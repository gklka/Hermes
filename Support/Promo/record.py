#!/usr/bin/env python3
"""Records the promo video's clips from the app in demo mode, as JPEG frames (60 fps) in
build/Promo/clips/<clip>/, for promo.swift.

    record.py <Hermes.app> [clip …]

Like Support/Demo/capture.py: launches the app on the sample chats, sets each clip up with
DemoDirector's commands, then records the app's windows (record.swift) while more commands act
it out. The app comes to the front while it runs; it's quit at the end.
"""
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "Support", "Demo"))
from capture import MAIN, run, wait_for, windows  # noqa: E402

OUT = os.path.join(ROOT, "build", "Promo", "clips")
EMMA, GROUP, NOAH, MIA = "201", "301", "202", "203"

# name: (setup, actions while recording, seconds, area).
CLIPS = {
    "app": (["appearance light", *MAIN, f"select {EMMA}", "wait 1500"],
            ["wait 500", f"select {GROUP}", "wait 800", "appearance dark", "wait 800", f"select {MIA}", "wait 800",
             f"select {NOAH}"], 4.5, "main"),
    "tapbacks": (["appearance light", *MAIN, f"select {EMMA}", "wait 1500"],
                 ["wait 500", "tapback m6", "wait 1200", "pick ❤️"], 4.0, "main"),
    "typing": (["appearance dark", *MAIN, f"select {GROUP}", "wait 1500"],
               ["wait 400", f"typing {GROUP} {NOAH}", "wait 1500",
                f"receive {GROUP} {NOAH} Bring *snacks* and _sunscreen_ ☀️", "wait 300", f"stoptyping {GROUP} {NOAH}"],
               4.5, "main"),
    "find": (["appearance light", *MAIN, f"select {GROUP}", "wait 1200"],
             ["wait 500", "find t", "wait 180", "find tr", "wait 180", "find tra", "wait 180", "find trai", "wait 180",
              "find trail"], 4.0, "main"),
    "calls": (["appearance dark", *MAIN, f"select {NOAH}", "wait 1500"], ["wait 600", f"call {NOAH}"], 4.0, "call"),
    "windows": (["appearance light", *MAIN, f"select {EMMA}", "wait 1200"],
                ["wait 600", f"window {GROUP}"], 4.0, "tall"),
    "pin": (["appearance dark", *MAIN, f"select {GROUP}", "wait 1500"],
            ["wait 400", "pin", "wait 700", "pintype 3", "wait 250", "pintype 1", "wait 250", "pintype 4", "wait 250",
             "pintype 1", "wait 250", "pintype 5", "wait 250", "pintype 9"], 4.5, "main"),
    "signin": (["appearance light", "closewindows", "hidemain", "signin 1", "wait 800"],
               ["wait 600", "signinstep 2", "wait 1000", "signinstep 3"], 3.5, "login"),
}


def command(data, lines, wait=True):
    done = os.path.join(data, "done")
    if os.path.exists(done):
        os.remove(done)
    with open(os.path.join(data, "command.tmp"), "w") as f:
        f.write("\n".join(lines) + "\n")
    os.rename(os.path.join(data, "command.tmp"), os.path.join(data, "command"))
    if wait and not wait_for(done):
        print("timed out:", lines)


def area(tool, pid, kind):
    found = [w for w in windows(tool, pid) if w["layer"] == 0]
    window = max(found, key=lambda w: w["width"] * w["height"])
    x, y, w, h = window["x"], window["y"], window["width"], window["height"]
    if kind == "call":
        # The call panel is past the main window's top right corner.
        return x, y - 60, w + 60, h + 60
    if kind == "tall":
        # A chat window (720 points tall) opens over the main window, taller than it.
        return x, y - 40, w, h + 80
    return x, y, w, h


def main():
    app = os.path.abspath(sys.argv[1])
    names = sys.argv[2:] or list(CLIPS)
    work = tempfile.mkdtemp(prefix="hermes-promo-")
    data = os.path.join(work, "data")
    run([sys.executable, os.path.join(ROOT, "Support", "Demo", "make-demo.py"), data])
    tool = os.path.join(work, "windows")
    run(["xcrun", "swiftc", "-O", os.path.join(ROOT, "Support", "Demo", "windows.swift"), "-o", tool])
    recorder = os.path.join(work, "record")
    run(["xcrun", "swiftc", "-O", os.path.join(HERE, "record.swift"), "-o", recorder])

    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        bundle_id = plistlib.load(f)["CFBundleIdentifier"]
    subprocess.run(["defaults", "delete", bundle_id], capture_output=True)
    subprocess.run(["open", "-n", app, "--args", "-DemoData", data, "-ApplePersistenceIgnoreState", "YES"], check=True)
    pid = None
    for _ in range(100):
        out = subprocess.run(["pgrep", "-f", f"DemoData {data}"], capture_output=True, text=True).stdout.split()
        if out:
            pid = int(out[0])
            break
        time.sleep(0.1)
    if not pid:
        sys.exit("The app didn't start")
    time.sleep(3)
    try:
        for name in names:
            setup, actions, seconds, kind = CLIPS[name]
            subprocess.run(["open", app], check=True)
            command(data, setup)
            x, y, w, h = area(tool, pid, kind)
            movie = os.path.join(work, f"{name}.mov")
            rec = subprocess.Popen([recorder, str(pid), str(x), str(y), str(w), str(h), str(seconds), movie],
                                   stdout=subprocess.PIPE, text=True)
            rec.stdout.readline()  # "recording"
            time.sleep(0.3)
            command(data, actions, wait=False)
            print(name, rec.communicate()[0].strip())
            wait_for(os.path.join(data, "done"))
            frames = os.path.join(OUT, name)
            shutil.rmtree(frames, ignore_errors=True)
            os.makedirs(frames)
            subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", movie, "-vf", "fps=60", "-q:v", "2",
                            os.path.join(frames, "%04d.jpg")], check=True)
            print(f"{name}: {len(os.listdir(frames))} frames")
    finally:
        subprocess.run(["kill", str(pid)])


if __name__ == "__main__":
    main()
