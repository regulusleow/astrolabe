"""LLDB command for the first-stage UIKit Demo validation."""

import argparse
import json
from pathlib import Path
import re
import shlex
import time

import lldb


_ACTIONS = {
    "increment": ("astrolabe.lldb.increment", "-[AstrolabeLLDBDemoViewController incrementCount:]"),
    "open-list": ("astrolabe.lldb.openList", "-[AstrolabeLLDBDemoViewController openList:]"),
}
_REJECTION_REASONS = {
    1: "The process, thread, or Demo launch arguments did not match",
    2: "Could not identify a unique foreground window",
    3: "Could not uniquely identify an enabled Demo control with a registered action",
    4: "The window hit test did not resolve to the target control",
}


class DemoProbe:
    """Coordinate one validation run with the process driving LLDB."""

    def __init__(self, directory, pause_at):
        self.directory = directory
        self.pause_at = pause_at

    def check_cancellation(self):
        if self.directory and (self.directory / "cancel").exists():
            raise RuntimeError("The operation was cancelled")

    def checkpoint(self, phase, evidence=None):
        self.check_cancellation()
        if self.pause_at != phase:
            return
        (self.directory / phase).write_text(json.dumps(evidence), encoding="utf-8")
        deadline = time.monotonic() + (300 if phase == "after-send" else 125)
        while time.monotonic() < deadline:
            self.check_cancellation()
            if (self.directory / "resume").exists():
                return
            time.sleep(0.05)
        raise RuntimeError("Timed out waiting for the validation run to resume")


def _command(debugger, text):
    response = lldb.SBCommandReturnObject()
    debugger.GetCommandInterpreter().HandleCommand(text, response)
    if not response.Succeeded() and response.GetStatus() != lldb.eReturnStatusStarted:
        detail = response.GetError() or response.GetOutput() or f"status {response.GetStatus()}"
        raise RuntimeError(f"LLDB command failed ({text}): {detail}")


def _callback_evidence(frame):
    thread = frame.GetThread()
    process = thread.GetProcess()
    frames = []
    for index in range(min(12, thread.GetNumFrames())):
        name = thread.GetFrameAtIndex(index).GetDisplayFunctionName()
        if not name:
            break
        frames.append(name)
    sender = frame.FindVariable("sender")
    return {
        "pid": process.GetProcessID(),
        "threadId": thread.GetThreadID(),
        "queue": thread.GetQueueName(),
        "senderAddress": sender.GetValue() if sender.IsValid() else None,
        "frames": frames,
    }


def _main_frame(process, probe):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        probe.check_cancellation()
        threads = [thread for thread in process if thread.GetQueueName() == "com.apple.main-thread"]
        if len(threads) == 1:
            frame = threads[0].GetFrameAtIndex(0)
            if frame.IsValid():
                return frame
        time.sleep(0.05)
    raise RuntimeError("Could not uniquely identify the main-thread stack frame")


def _attach(debugger, pid, device, probe):
    if device:
        _command(debugger, f"device select {device}")
        _command(debugger, f"device process attach -p {pid}")
    else:
        _command(debugger, f"process attach --pid {pid}")

    deadline = time.monotonic() + 25
    last_state = "waiting for the process to be created"
    while time.monotonic() < deadline:
        probe.check_cancellation()
        process = debugger.GetSelectedTarget().GetProcess()
        if process.IsValid():
            state = process.GetState()
            last_state = f"{lldb.SBDebugger.StateAsCString(state)}, PID {process.GetProcessID()}"
            if state == lldb.eStateStopped and process.GetProcessID() == pid:
                return process
            if state in (lldb.eStateDetached, lldb.eStateExited, lldb.eStateCrashed):
                description = process.GetExitDescription() or ""
                if "already being debugged" in description.casefold():
                    raise RuntimeError("The target process is already being debugged")
                raise RuntimeError(f"Attach failed in process state {lldb.SBDebugger.StateAsCString(state)}")
        time.sleep(0.05)
    raise RuntimeError(f"Timed out waiting for LLDB to attach and stop the target process ({last_state})")


def _complete_expression(debugger, process, thread_id, breakpoint, value, options, probe):
    hits = []
    deadline = time.monotonic() + 8
    while value.GetError().Fail():
        thread = process.GetThreadByID(thread_id)
        reason = thread.GetStopReason()
        stop_data = range(0, thread.GetStopReasonDataCount(), 2)
        if reason != lldb.eStopReasonBreakpoint or [
            thread.GetStopReasonDataAtIndex(i) for i in stop_data
        ] != [breakpoint.GetID()]:
            raise RuntimeError(f"Could not confirm completion of the control event: {value.GetError()}")
        hits.append(_callback_evidence(thread.GetFrameAtIndex(0)))
        checkpoint_started = time.monotonic()
        probe.checkpoint("callback", hits[-1])
        deadline += time.monotonic() - checkpoint_started
        stop_id = process.GetStopID()
        debugger.SetAsync(True)
        try:
            continued = process.Continue()
            if continued.Fail():
                raise RuntimeError(f"Could not continue from the callback breakpoint: {continued}")
            while time.monotonic() < deadline:
                probe.check_cancellation()
                state = process.GetState()
                if state == lldb.eStateStopped and process.GetStopID() != stop_id:
                    break
                if state in (lldb.eStateExited, lldb.eStateCrashed, lldb.eStateDetached):
                    raise RuntimeError("The target process exited or detached during event dispatch")
                time.sleep(0.025)
            else:
                raise RuntimeError("Timed out waiting for event dispatch to finish")
        finally:
            debugger.SetAsync(False)
        thread = process.GetThreadByID(thread_id)
        if thread.GetStopReason() == lldb.eStopReasonPlanComplete:
            # Read the persistent expression result after continuing, without parsing LLDB console output.
            value = thread.GetFrameAtIndex(0).EvaluateExpression("$astrolabe_demo_status", options)
            break
    return value, hits


def _activate(debugger, frame, identifier, bundle_id, pid, breakpoint, probe):
    options = lldb.SBExpressionOptions()
    options.SetLanguage(lldb.eLanguageTypeObjC_plus_plus)
    options.SetTimeoutInMicroSeconds(8_000_000)
    options.SetTryAllThreads(False)
    options.SetIgnoreBreakpoints(False)
    options.SetUnwindOnError(True)
    initialized = frame.EvaluateExpression("int $astrolabe_demo_status = -1; $astrolabe_demo_status", options)
    if not initialized.IsValid() or initialized.GetError().Fail():
        raise RuntimeError("Could not initialize the LLDB expression result")
    template = Path(__file__).with_name("ios_lldb_demo_control.txt").read_text(encoding="utf-8")
    source = (template.replace("ASTROLABE_DEMO_CONTROL_ID", identifier)
              .replace("ASTROLABE_DEMO_BUNDLE_ID", bundle_id)
              .replace("ASTROLABE_DEMO_PID", str(pid)))
    thread = frame.GetThread()
    process = thread.GetProcess()
    thread_id = thread.GetThreadID()
    value = frame.EvaluateExpression(source, options)
    value, hits = _complete_expression(debugger, process, thread_id, breakpoint, value, options, probe)
    if not value.IsValid() or value.GetError().Fail():
        raise RuntimeError("Could not read the control event result")
    status = value.GetValueAsSigned(-1)
    if status != 0:
        raise RuntimeError(_REJECTION_REASONS.get(status, f"Unrecognized execution result {status}"))
    return hits


def _run(debugger, pid, device, bundle_id, action, probe):
    identifier, symbol = _ACTIONS[action]
    existing = debugger.GetSelectedTarget().GetProcess()
    if existing.IsValid() and existing.GetState() not in (lldb.eStateExited, lldb.eStateDetached):
        raise RuntimeError("Run Demo validation in a separate LLDB session")

    started = time.monotonic()
    attach_ms = None
    breakpoint_id = None
    did_detach = False
    previous_async = debugger.GetAsync()
    debugger.SetAsync(True)
    try:
        process = _attach(debugger, pid, device, probe)
        debugger.SetAsync(False)
        attach_ms = round((time.monotonic() - started) * 1000)
        target = process.GetTarget()
        frame = _main_frame(process, probe)
        breakpoint = target.BreakpointCreateByName(symbol)
        breakpoint_id = breakpoint.GetID()
        if breakpoint.GetNumResolvedLocations() != 1:
            raise RuntimeError("The Demo callback breakpoint did not resolve to a unique location")
        probe.checkpoint("before-send", {"pid": pid, "breakpointId": breakpoint_id})
        try:
            hits = _activate(debugger, frame, identifier, bundle_id, pid, breakpoint, probe)
        except (RuntimeError, KeyboardInterrupt) as error:
            raise RuntimeError(f"Control event dispatch is uncertain: {error}") from error
        if probe.pause_at == "after-send":
            debugger.SetAsync(True)
            continued = process.Continue()
            if continued.Fail():
                raise RuntimeError(f"The event was dispatched, but the app could not resume: {continued}")
            probe.checkpoint("after-send", {"pid": pid, "callbackHits": len(hits)})
    finally:
        target = debugger.GetSelectedTarget()
        if breakpoint_id is not None:
            target.BreakpointDelete(breakpoint_id)
        process = target.GetProcess()
        try:
            if process.IsValid() and process.GetProcessID() == pid and process.GetState() in (
                lldb.eStateStopped, lldb.eStateRunning, lldb.eStateCrashed, lldb.eStateSuspended
            ):
                detached = process.Detach()
                if detached.Fail():
                    raise RuntimeError(f"Could not detach the debugger. Check whether the app resumed: {detached}")
                did_detach = True
        finally:
            debugger.SetAsync(previous_async)

    if not did_detach:
        raise RuntimeError("The target process exited or disconnected before the debug session ended")
    return {
        "pid": pid,
        "action": action,
        "controlIdentifier": identifier,
        "attachMilliseconds": attach_ms,
        "dispatch": "sent",
        "callbackHits": len(hits),
        "callbacks": hits,
        "detached": True,
    }


def demo_command(debugger, command, result, _context):
    parser = argparse.ArgumentParser(prog="astrolabe-lldb-demo")
    connection = parser.add_mutually_exclusive_group(required=True)
    connection.add_argument("--device")
    connection.add_argument("--simulator", action="store_true")
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--probe-dir", type=Path)
    parser.add_argument("--pause-at", choices=("before-send", "callback", "after-send"))
    parser.add_argument("action", choices=_ACTIONS)
    try:
        args = parser.parse_args(shlex.split(command))
        if not 1 <= args.pid <= 2**31 - 1:
            raise ValueError("The target PID is invalid")
        if args.device and not re.fullmatch(r"[0-9A-Fa-f-]{24,36}", args.device):
            raise ValueError("The device identifier format is invalid")
        if not re.fullmatch(r"[A-Za-z0-9.-]+", args.bundle_id):
            raise ValueError("The Demo bundle identifier format is invalid")
        if args.pause_at and not args.probe_dir:
            raise ValueError("Pausing validation requires an evidence directory")
        probe = DemoProbe(args.probe_dir, args.pause_at)
        evidence = _run(debugger, args.pid, args.device, args.bundle_id, args.action, probe)
        result.AppendMessage(json.dumps(evidence, ensure_ascii=False))
    except SystemExit:
        result.SetError("Invalid LLDB Demo arguments")
    except (RuntimeError, ValueError, OSError, KeyboardInterrupt) as error:
        result.SetError(str(error) or "The LLDB Demo run was cancelled")


def __lldb_init_module(debugger, _context):
    _command(debugger, f"command script add -f {__name__}.demo_command astrolabe-lldb-demo")
