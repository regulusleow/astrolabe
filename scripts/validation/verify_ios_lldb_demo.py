"""Run one Demo action and record independent dispatch, callback, and page evidence."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import time


def _run(args, report):
    app = args.app.resolve()
    with (app / "Info.plist").open("rb") as info_file:
        info = plistlib.load(info_file)
    bundle_id = info["CFBundleIdentifier"]
    simulator_build = "iPhoneSimulator" in info.get("CFBundleSupportedPlatforms", [])
    connection_kind = "simulator" if simulator_build else "usb"
    debug_app_key = "ASTROLABE_IOS_LLDB_SIMULATOR_DEBUG_APP" if simulator_build else "ASTROLABE_IOS_LLDB_DEBUG_APP"
    environment = {**os.environ, debug_app_key: str(app)}
    controls = {
        "open-list": ("openList", "openList:", {"list": None, "firstRow": "Test Item 01"}),
        "increment": ("increment", "incrementCount:", {"entry": None, "countValue": "Count 1"}),
    }
    control, selector, expected = controls[args.action]
    report["expectedPage"] = expected
    report["pageWaitSeconds"] = args.wait_seconds

    def call(label, *command, timeout=30):
        event = {"step": label, "startedAt": datetime.now(timezone.utc).isoformat()}
        report["timeline"].append(event)
        result = subprocess.run(
            [args.astrolabe_bin, *command, "--json"], env=environment, capture_output=True,
            text=True, timeout=timeout,
        )
        event["finishedAt"] = datetime.now(timezone.utc).isoformat()
        try:
            envelope = json.loads(result.stdout)
        except ValueError:
            event["stderr"] = result.stderr.strip()
            raise RuntimeError(f"{label} did not return JSON (exit {result.returncode})") from None
        event["result"] = envelope
        if result.returncode or not envelope["success"]:
            raise RuntimeError(f"{label} failed: {envelope.get('error') or result.stderr.strip()}")
        return envelope["data"]

    discovered = call("discovery", "list-apps")["apps"]
    matches = [item for item in discovered if item["connectionKind"] == connection_kind
               and item["applicationIdentifier"] == bundle_id]
    if len(matches) != 1 or matches[0]["compatibility"]["status"] != "compatible":
        raise RuntimeError(f"Expected one compatible {connection_kind} installation of the Demo")
    demo = matches[0]
    app_id, pid = demo["appId"], demo["processIdentifier"]
    report.update(appId=app_id, pid=pid, connectionKind=connection_kind, runtime=demo["compatibility"]["runtimeVersion"])

    def snapshot(label, timeout=30):
        observed = call(label, "inspect-screen", app_id, "--target-limit", "6", timeout=timeout)
        if observed["app"]["processIdentifier"] != pid:
            raise RuntimeError("The Demo PID changed during validation")
        return observed["snapshotId"]

    def node(name, snapshot_id, timeout=30):
        data = call(
            name, "find-nodes", app_id, "--snapshot-id", snapshot_id,
            "--accessibility-identifier", f"astrolabe.lldb.{name}", "--visible-only", timeout=timeout,
        )
        if data["snapshotId"] != snapshot_id:
            raise RuntimeError("Node lookup used a different snapshot")
        return data["nodes"][0] if data["totalCount"] == 1 else None

    start_snapshot = snapshot("entrySnapshot")
    if not node("entry", start_snapshot):
        raise RuntimeError("Expected the Demo entry page")
    count = node("countValue", start_snapshot)
    if not count or count.get("text") != "Count 0":
        raise RuntimeError("Expected the Demo to start at Count 0")
    target = node(control, start_snapshot)
    if not target:
        raise RuntimeError("Expected one visible Demo control")
    frame = target["frame"]
    report["targetCenter"] = {axis: frame[axis] + frame[size] / 2
                              for axis, size in (("x", "width"), ("y", "height"))}

    # Send once. Observation retries below never dispatch another event.
    result = call("activation", "activate-control", app_id, "--snapshot-id", start_snapshot,
                  "--oid", target["oid"], timeout=160)
    report["dispatch"] = result["status"]
    report["callback"] = result.get("callbackTrace")
    report["detached"] = result.get("detached")
    report["hostObservationSnapshotId"] = result.get("observationSnapshotId")
    callback = report["callback"]
    if report["dispatch"] != "sent" or not report["detached"]:
        raise RuntimeError("The event was not confirmed sent with the debugger detached")
    symbol = f"-[AstrolabeLLDBDemoViewController {selector}]"
    if (not callback or callback["status"] != "observed" or callback["hitCount"] != 1
            or callback.get("threadId", 0) <= 0
            or callback["callbacks"] != [{"symbol": symbol, "hitCount": 1}]):
        raise RuntimeError("Expected one confirmed main-thread hit in the Demo callback")

    deadline = time.monotonic() + args.wait_seconds

    def remaining():
        # Allow an in-flight observation to finish at the deadline without starting another sample.
        return max(1, deadline - time.monotonic())

    while time.monotonic() < deadline:
        observed_snapshot = snapshot("pageSnapshot", timeout=remaining())
        if observed_snapshot == start_snapshot:
            raise RuntimeError("Page observation reused the entry snapshot")
        report["lastPageSnapshotId"] = observed_snapshot
        checks = {}
        for name, text in expected.items():
            observed = node(name, observed_snapshot, timeout=remaining())
            checks[name] = observed is not None and (text is None or observed.get("text") == text)
        report["pageChecks"] = checks
        if all(checks.values()):
            report["outcome"] = "passed"
            return 0
        time.sleep(min(0.75, max(0, deadline - time.monotonic())))

    # Preserve the last visible entry control in the same final snapshot as the failed checks.
    report["entryVisibleAtTimeout"] = node("entry", report["lastPageSnapshotId"]) is not None
    report["outcome"] = "pageAssertionTimedOut"
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--astrolabe-bin", default="astrolabe")
    parser.add_argument("--app", type=Path, required=True, help="Local Debug .app matching the installed Demo")
    parser.add_argument("--wait-seconds", type=int, default=6, choices=range(1, 31), metavar="1..30")
    parser.add_argument("action", choices=("open-list", "increment"))
    args = parser.parse_args()
    report = {"scenario": args.action, "timeline": []}
    try:
        return _run(args, report)
    except (KeyError, OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        report.update(outcome="executionFailed", error=str(error))
        return 2
    finally:
        print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    sys.exit(main())
