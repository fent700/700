#!/usr/bin/env python3
"""Drives the in-game screenshot tour (`ScreenshotTour`, launch argument
-GDATour) in a booted iOS Simulator: installs and launches the app, then for
every `NN-name.ready` file the game writes into its Documents/tour folder, takes
a Simulator screenshot (rotated to landscape) and answers `NN-name.done`.

  run_tour.py --udid UDID --app path/to/App.app --bundle com.example.App --out DIR
"""
import argparse
import json
import os
import subprocess
import sys
import time


def simctl(*args, check=True, capture=False):
    result = subprocess.run(["xcrun", "simctl", *args], check=check,
                            stdout=subprocess.PIPE if capture else None, stderr=subprocess.STDOUT if capture else None,
                            text=True)
    return result.stdout.strip() if capture else ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--udid", required=True)
    parser.add_argument("--app", required=True)
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--timeout", type=float, default=900)
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)

    simctl("install", args.udid, args.app)
    log = open(os.path.join(args.out, "app.log"), "w")
    launch = subprocess.Popen(["xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process",
                               args.udid, args.bundle, "-GDATour"], stdout=log, stderr=subprocess.STDOUT)
    container = None
    for _ in range(60):
        try:
            container = simctl("get_app_container", args.udid, args.bundle, "data", capture=True)
            if container and os.path.isdir(container):
                break
        except subprocess.CalledProcessError:
            pass
        time.sleep(1)
    if not container:
        print("ERROR: no app container")
        return 1
    tour = os.path.join(container, "Documents", "tour")
    print(f"tour folder: {tour}")

    handled = set()
    started = time.time()
    shots = []
    while time.time() - started < args.timeout:
        if launch.poll() is not None:
            print(f"ERROR: the app exited (code {launch.returncode}); see app.log")
            break
        if os.path.isfile(os.path.join(tour, "finished")):
            print("tour finished")
            break
        ready = sorted(f for f in (os.listdir(tour) if os.path.isdir(tour) else []) if f.endswith(".ready"))
        for name in ready:
            if name in handled:
                continue
            handled.add(name)
            step = name[:-len(".ready")]
            with open(os.path.join(tour, name)) as f:
                stats = f.read().strip()
            png = os.path.join(args.out, step + ".png")
            simctl("io", args.udid, "screenshot", "--type=png", png)
            # The app is landscape: rotate portrait framebuffer captures.
            dims = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", png],
                                  stdout=subprocess.PIPE, text=True).stdout
            w = int(dims.split("pixelWidth:")[1].split()[0])
            h = int(dims.split("pixelHeight:")[1].split()[0])
            if h > w:
                subprocess.run(["sips", "-r", "270", png], stdout=subprocess.DEVNULL)
            open(os.path.join(tour, step + ".done"), "w").close()
            shots.append(step)
            print(f"[{time.time() - started:6.1f}s] {stats}")
        time.sleep(0.25)

    with open(os.path.join(args.out, "shots.json"), "w") as f:
        json.dump(shots, f)
    try:
        simctl("terminate", args.udid, args.bundle, check=False)
    except Exception:
        pass
    launch.wait(timeout=20)
    log.close()
    print(f"{len(shots)} screenshots")
    if not shots or launch.returncode not in (0, None):
        dump_diagnostics(args)
    return 0 if shots else 1


def dump_diagnostics(args):
    """Why did it stop? The app's own output, its unified log and any crash report."""
    print("---- app.log (tail) ----")
    try:
        with open(os.path.join(args.out, "app.log"), errors="replace") as f:
            print("".join(f.readlines()[-120:]))
    except OSError:
        pass
    print("---- simulator unified log (GrandDylanAutoVI, last 6 min) ----")
    process = args.bundle.split(".")[-1]
    shown = subprocess.run(["xcrun", "simctl", "spawn", args.udid, "log", "show", "--last", "6m", "--style", "compact",
                            "--predicate", f'process == "{process}"'], stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, text=True).stdout.splitlines()
    interesting = [l for l in shown if any(k in l.lower() for k in ("error", "fault", "fatal", "crash", "assert",
                                                                   "exception", "[assets]", "[tour]", "terminat"))]
    print("\n".join((interesting or shown)[-150:]))
    print("---- crash reports ----")
    reports = os.path.expanduser("~/Library/Logs/DiagnosticReports")
    for name in sorted(os.listdir(reports) if os.path.isdir(reports) else []):
        if process in name:
            path = os.path.join(reports, name)
            print(f"== {name}")
            with open(path, errors="replace") as f:
                text = f.read()
            # .ips: a JSON header line, then the JSON body; print the useful part.
            for key in ("\"exception\"", "\"termination\"", "\"asi\"", "crashed", "\"faultingThread\""):
                i = text.find(key)
                if i >= 0:
                    print(text[i:i + 700])
            frames = text.find("\"frames\"")
            if frames >= 0:
                print(text[frames:frames + 3500])


if __name__ == "__main__":
    sys.exit(main())
