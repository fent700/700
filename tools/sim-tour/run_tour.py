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
    parser.add_argument("--stall", type=float, default=150)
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
    last_progress = time.time()
    shots = []
    while time.time() - started < args.timeout:
        if launch.poll() is not None:
            print(f"ERROR: the app exited (code {launch.returncode}); see app.log")
            break
        # Watchdog: no new screenshot for a long while means the game is stuck.
        if time.time() - last_progress > args.stall:
            print(f"ERROR: no tour progress for {args.stall:.0f} s after {len(shots)} screenshots; sampling the app")
            report_stall(args)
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
            last_progress = time.time()
            print(f"[{time.time() - started:6.1f}s] {stats}")
        time.sleep(0.25)

    with open(os.path.join(args.out, "shots.json"), "w") as f:
        json.dump(shots, f)
    try:
        simctl("terminate", args.udid, args.bundle, check=False)
    except Exception:
        pass
    try:
        launch.wait(timeout=20)
    except subprocess.TimeoutExpired:
        launch.kill()
    log.close()
    print(f"{len(shots)} screenshots")
    if not shots or launch.returncode not in (0, None):
        dump_diagnostics(args)
    return 0 if shots else 1


def report_stall(args):
    """Screenshot of the stuck frame, the app's last log lines and a 3 s
    sample of every thread of the simulator process (main / render thread
    stacks show where it hangs)."""
    stuck = os.path.join(args.out, "zz-stall.png")
    try:
        subprocess.run(["xcrun", "simctl", "io", args.udid, "screenshot", "--type=png", stuck], timeout=30)
    except Exception as error:  # noqa: BLE001
        print(f"stall screenshot failed: {error}")
    print("---- app.log (tail) ----")
    try:
        with open(os.path.join(args.out, "app.log"), errors="replace") as f:
            print("".join(f.readlines()[-60:]))
    except OSError:
        pass
    process = args.bundle.split(".")[-1]
    pids = subprocess.run(["pgrep", "-x", process], stdout=subprocess.PIPE, text=True).stdout.split()
    if not pids:
        print("no app process found to sample")
        return
    report = os.path.join(args.out, "stall-sample.txt")
    try:
        subprocess.run(["sample", pids[0], "3", "-file", report], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=60)
    except Exception as error:  # noqa: BLE001
        print(f"sample failed: {error}")
    try:
        with open(report, errors="replace") as f:
            lines = f.readlines()
        print("---- thread sample (head) ----")
        print("".join(lines[:260]))
    except OSError:
        print("sample failed")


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
