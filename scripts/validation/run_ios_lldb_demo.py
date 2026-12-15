"""Run the LLDB probe against one USB-connected UIKit Demo."""

import argparse
import json
from pathlib import Path, PurePosixPath
import plistlib
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.parse import unquote, urlparse


_SCENARIO = {
    "increment": ("increment", "countValue", "Count 1"),
    "open-list": ("openList", "firstRow", "Test Item 01"),
}


def _read(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=18).stdout


def _device_info(kind, device):
    with TemporaryDirectory(prefix="astrolabe-demo-") as directory:
        output = Path(directory) / "result.json"
        _read("/usr/bin/xcrun", "devicectl", "device", "info", kind, "--device", device,
              "--timeout", "12", "--quiet", "--json-output", str(output))
        return json.loads(output.read_text())["result"]


def _require_one(items, message):
    if len(items) != 1:
        raise RuntimeError(message)
    return items[0]


def _wired_device(pid, bundle_id):
    serial = _require_one(_read("idevice_id", "-l").split(), "Connect exactly one iPhone by USB")
    details = _device_info("details", serial)
    connection = details["connectionProperties"]
    if (details["hardwareProperties"]["udid"].casefold() != serial.casefold()
            or connection["transportType"] != "wired"
            or connection["pairingState"] != "paired"
            or details["deviceProperties"]["developerModeStatus"] != "enabled"):
        raise RuntimeError("USBMux and CoreDevice did not identify the same paired, developer-enabled USB iPhone")
    device = details["identifier"]
    bundle = _require_one(
        [app for app in _device_info("apps", device)["apps"] if app["bundleIdentifier"] == bundle_id],
        "Could not find a unique Demo installation on the USB iPhone",
    )
    current = _require_one(
        [proc for proc in _device_info("processes", device)["runningProcesses"]
         if proc["processIdentifier"] == pid],
        "The USB iPhone did not report the Demo PID observed by Astrolabe",
    )
    app_path = PurePosixPath(unquote(urlparse(bundle["url"]).path))
    process_path = PurePosixPath(unquote(urlparse(current["executable"]).path))
    if not bundle["builtByDeveloper"] or process_path.parent != app_path:
        raise RuntimeError("The target process does not match the installed development Demo")
    return device, details["deviceProperties"]["osVersionNumber"]


def _astrolabe(binary, *args):
    envelope = json.loads(_read(binary, *args, "--json"))
    if not envelope["success"]:
        raise RuntimeError(envelope.get("error") or "Astrolabe inspection failed")
    return envelope["data"]


def _running_demo(binary, app_id, bundle_id):
    apps = _astrolabe(binary, "list-apps")["apps"]
    return _require_one(
        [app for app in apps if app["appId"] == app_id and app["applicationIdentifier"] == bundle_id
         and app["connectionKind"] == "usb" and app["compatibility"]["status"] == "compatible"],
        "No matching USB Demo Runtime compatible with the Host was found",
    )


def _visible_node(binary, app_id, name):
    return _astrolabe(binary, "find-nodes", app_id, "--accessibility-identifier",
                      "astrolabe.lldb." + name, "--visible-only")


def _run(args):
    bundle = args.app.resolve()
    with (bundle / "Info.plist").open("rb") as info_file:
        info = plistlib.load(info_file)
    bundle_id = info["CFBundleIdentifier"]
    if info["CFBundleExecutable"] != "lookinMCPTest" or not re.fullmatch(r"[A-Za-z0-9.-]+", bundle_id):
        raise RuntimeError("The local app bundle for debug symbols is not lookinMCPTest")
    executable = bundle / info["CFBundleExecutable"]
    app = _running_demo(args.astrolabe_bin, args.app_id, bundle_id)
    pid = int(app["processIdentifier"])
    device, os_version = _wired_device(pid, bundle_id)
    control, expected_node, expected_text = _SCENARIO[args.action]
    baseline = _visible_node(args.astrolabe_bin, args.app_id, control)
    _require_one(baseline["nodes"], "The latest snapshot does not contain a unique visible Demo control")
    if baseline["totalCount"] != 1:
        raise RuntimeError("The latest snapshot contains multiple matching Demo controls")
    command = Path(__file__).with_name("ios_lldb_demo.py").resolve()
    process = subprocess.run(
        ["/usr/bin/xcrun", "lldb", "--no-lldbinit", "--no-use-colors", "--batch",
         str(executable),
         "-o", "command script import " + json.dumps(str(command), ensure_ascii=False),
         "-o", f"astrolabe-lldb-demo --device {device} --pid {pid} --bundle-id {bundle_id} {args.action}"],
        capture_output=True, text=True, check=True,
    )
    evidence = json.loads(process.stdout.splitlines()[-1])
    observed_app = _running_demo(args.astrolabe_bin, args.app_id, bundle_id)
    if observed_app["processIdentifier"] != app["processIdentifier"]:
        raise RuntimeError("The Demo PID changed after activation")
    observed = _visible_node(args.astrolabe_bin, args.app_id, expected_node)
    result = {
        "iosVersion": os_version,
        "appId": args.app_id,
        "target": baseline,
        "action": evidence,
        "observation": observed,
        "passed": (evidence["callbackHits"] == 1 and observed["totalCount"] == 1
                   and observed["nodes"][0].get("text") == expected_text
                   and observed["snapshotId"] != baseline["snapshotId"]),
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["passed"] else 1


def main():
    parser = argparse.ArgumentParser(description="Validate the running Astrolabe LLDB Demo on a USB iPhone")
    parser.add_argument("--astrolabe-bin", default="astrolabe")
    parser.add_argument("--app", type=Path, required=True, help="Local debug .app matching the installed Demo")
    parser.add_argument("--app-id", required=True)
    parser.add_argument("action", choices=_SCENARIO)
    try:
        return _run(parser.parse_args())
    except subprocess.CalledProcessError as error:
        print("\n".join(part for part in (error.stdout, error.stderr) if part) or str(error), file=sys.stderr)
        return 1
    except (KeyError, OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        print(f"Demo validation failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
