//
//  IOSLLDBControlScript.swift
//  astrolabe
//
//  Created by regulusleow on 2026/12/15.
//

enum IOSLLDBControlScript {
    // The fixed script ships with the Host. Target data is read from JSON in a private temporary directory.
    static let session = #"""
    import json
    from pathlib import Path
    import re
    import shlex
    import time
    import lldb


    class Refusal(RuntimeError):
        def __init__(self, code, message):
            super().__init__(message)
            self.code = code


    def command(debugger, line):
        result = lldb.SBCommandReturnObject()
        debugger.GetCommandInterpreter().HandleCommand(line, result)
        if not result.Succeeded() and result.GetStatus() != lldb.eReturnStatusStarted:
            raise Refusal("attach_failed", result.GetError() or "LLDB command failed")


    def check_cancel(directory):
        if (directory / "cancel").exists():
            raise Refusal("cancelled", "Control activation was cancelled")


    def attach(debugger, request):
        debugger.SetAsync(True)
        command(debugger, "device select " + request["device"])
        command(debugger, "device process attach -p " + str(request["pid"]))
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            process = debugger.GetSelectedTarget().GetProcess()
            if process.IsValid():
                state = process.GetState()
                if state == lldb.eStateStopped and process.GetProcessID() == request["pid"]:
                    debugger.SetAsync(False)
                    return process
                if state in (lldb.eStateExited, lldb.eStateDetached, lldb.eStateCrashed):
                    detail = process.GetExitDescription() or ""
                    if "already being debugged" in detail.casefold():
                        raise Refusal("debugger_occupied", "The target process is already being debugged")
                    raise Refusal("attach_failed", detail or "LLDB could not attach")
            time.sleep(0.05)
        raise Refusal("attach_timeout", "Timed out waiting for LLDB to attach to the target process")


    def main_frame(process, directory):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            check_cancel(directory)
            candidates = [t for t in process if t.GetQueueName() == "com.apple.main-thread"]
            if len(candidates) == 1:
                frame = candidates[0].GetFrameAtIndex(0)
                if frame.IsValid():
                    return frame
            time.sleep(0.05)
        raise Refusal("main_thread_unavailable", "Could not uniquely identify the UIKit main-thread stack frame")


    def literal(value):
        if value is None:
            return "nil"
        return '@"' + "".join("\%03o" % byte for byte in value.encode("utf-8")) + '"'


    def execute(frame, request, directory, response):
        options = lldb.SBExpressionOptions()
        options.SetLanguage(lldb.eLanguageTypeObjC_plus_plus)
        options.SetTimeoutInMicroSeconds(8_000_000)
        options.SetTryAllThreads(False)
        options.SetIgnoreBreakpoints(True)
        options.SetUnwindOnError(True)
        init = frame.EvaluateExpression(
            "id $astrolabe_target = (id)0; int $astrolabe_control_status = -1; $astrolabe_control_status", options
        )
        if not init.IsValid() or init.GetError().Fail():
            raise Refusal("expression_setup_failed", "Could not initialize the LLDB control expression")
        replacements = dict(
            PID=str(request["pid"]), BUNDLE=literal(request["bundle"]), CLASS=literal(request["className"]),
            IDENTIFIER=literal(request.get("identifier")), LABEL=literal(request.get("label")),
            X=str(request["frame"][0] + request["frame"][2] / 2),
            Y=str(request["frame"][1] + request["frame"][3] / 2),
            PORTRAIT="YES" if request["portrait"] else "NO",
        )
        source = re.sub(
            r"ASTROLABE_([A-Z]+)", lambda match: replacements[match.group(1)],
            (directory / "control.txt").read_text(encoding="utf-8"),
        )
        check_cancel(directory)
        checked = frame.EvaluateExpression(source, options)
        if not checked.IsValid() or checked.GetError().Fail():
            detail = next((line for line in str(checked.GetError()).splitlines() if line.startswith("error: <user expression")), "")
            raise Refusal("preflight_failed", ("The LLDB control lookup expression failed " + detail).strip())
        code = checked.GetValueAsSigned(-1)
        if code != 0:
            reasons = {
                1: ("process_changed", "Target process or main-thread verification failed"),
                2: ("foreground_changed", "The foreground window or interface orientation changed"),
                3: ("control_unavailable", "The control from the snapshot is unavailable"),
                4: ("control_obstructed", "The hit test resolved to a view outside the target control"),
                5: ("ambiguous_control", "Multiple controls match the target identity"),
                6: ("control_disabled", "The target control is disabled or noninteractive"),
                7: ("control_event_unavailable", "The target control has no touch-up-inside action"),
            }
            raise Refusal(*reasons.get(code, ("preflight_failed", "LLDB returned no control lookup result")))
        check_cancel(directory)
        (directory / "dispatch-started").touch()
        response["disposition"] = "unknown"
        value = frame.EvaluateExpression(
            "@import UIKit; [(UIControl *)$astrolabe_target sendActionsForControlEvents:UIControlEventTouchUpInside]; "
            "$astrolabe_control_status = 0; $astrolabe_control_status", options
        )
        error = value.GetError()
        if error.GetType() == lldb.eErrorTypeExpression and error.GetError() in (
            lldb.eExpressionParseError, lldb.eExpressionSetupError,
        ):
            response["disposition"] = "rejected"
            detail = next((line for line in str(error).splitlines() if line.startswith("error: <user expression")), "")
            raise Refusal("expression_compile_failed", ("LLDB could not compile the control expression " + detail).strip())
        if not value.IsValid() or value.GetError().Fail():
            raise RuntimeError("Could not confirm completion of the control event: " + str(value.GetError()))
        code = value.GetValueAsSigned(-1)
        if code == 0:
            response["disposition"] = "sent"
        else:
            raise RuntimeError("The LLDB expression returned an unrecognized result")


    def run(debugger, raw, result, _context):
        directory = Path(shlex.split(raw)[0]).parent
        request = json.loads((directory / "request.json").read_text(encoding="utf-8"))
        response = {"disposition": "rejected", "detached": False}
        previous_async = debugger.GetAsync()
        try:
            check_cancel(directory)
            process = attach(debugger, request)
            frame = main_frame(process, directory)
            execute(frame, request, directory, response)
        except (Exception, KeyboardInterrupt) as error:
            response["code"] = getattr(error, "code", "lldb_failed")
            response["message"] = str(error) or "The LLDB operation was interrupted"
        finally:
            try:
                target = debugger.GetSelectedTarget()
                process = target.GetProcess()
                if process.IsValid() and process.GetProcessID() == request["pid"] and process.GetState() in (
                    lldb.eStateStopped, lldb.eStateRunning, lldb.eStateSuspended, lldb.eStateCrashed,
                ):
                    detached = process.Detach()
                    response["detached"] = detached.Success()
                    if detached.Fail():
                        message = response.get("message", "")
                        response["message"] = (message + " Debugger detach failed: " + str(detached)).strip()
            finally:
                debugger.SetAsync(previous_async)
                pending = directory / "response.tmp"
                pending.write_text(json.dumps(response, ensure_ascii=False), encoding="utf-8")
                pending.replace(directory / "response.json")


    def __lldb_init_module(debugger, _context):
        command(debugger, "command script add -f " + __name__ + ".run astrolabe-activate-control")
    """#

    static let expression = #"""
    @import UIKit;
    @import ObjectiveC;
    ({
        // Pass the point as two CGFloat values using the arm64 ABI to avoid LLDB's duplicate CGPoint type imports.
        struct AstrolabePoint {
            double x;
            double y;
        };
        static_assert(sizeof(AstrolabePoint) == sizeof(CGPoint), "Unsupported UIKit point layout");
        using AstrolabeConvertPoint = AstrolabePoint (*)(id, SEL, AstrolabePoint, UIWindow *);
        using AstrolabeHitTest = UIView *(*)(id, SEL, AstrolabePoint, UIEvent *);
        int astrolabeStatus = 1;
        if ([NSThread isMainThread] && getpid() == ASTROLABE_PID &&
            [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:ASTROLABE_BUNDLE]) {
            astrolabeStatus = 2;
            NSMutableArray *astrolabeWindows = [NSMutableArray array];
            for (UIScene *astrolabeScene in [[UIApplication sharedApplication] connectedScenes]) {
                if (![astrolabeScene isKindOfClass:[UIWindowScene class]] ||
                    [astrolabeScene activationState] != UISceneActivationStateForegroundActive) continue;
                UIWindowScene *astrolabeWindowScene = (UIWindowScene *)astrolabeScene;
                UIInterfaceOrientation astrolabeDirection = [astrolabeWindowScene interfaceOrientation];
                BOOL astrolabePortrait = astrolabeDirection == UIInterfaceOrientationPortrait ||
                    astrolabeDirection == UIInterfaceOrientationPortraitUpsideDown;
                if (astrolabeDirection == UIInterfaceOrientationUnknown || astrolabePortrait != ASTROLABE_PORTRAIT) continue;
                UIWindow *astrolabeWindow = [astrolabeWindowScene keyWindow];
                if (astrolabeWindow != nil && ![astrolabeWindow isHidden]) [astrolabeWindows addObject:astrolabeWindow];
            }
            if ([astrolabeWindows count] == 1) {
                astrolabeStatus = 3;
                UIWindow *astrolabeWindow = [astrolabeWindows firstObject];
                AstrolabePoint astrolabeScreenPoint = {ASTROLABE_X, ASTROLABE_Y};
                AstrolabePoint astrolabeWindowPoint = ((AstrolabeConvertPoint)objc_msgSend)(
                    astrolabeWindow, @selector(convertPoint:fromWindow:), astrolabeScreenPoint, nil);
                UIView *astrolabeHit = ((AstrolabeHitTest)objc_msgSend)(
                    astrolabeWindow, @selector(hitTest:withEvent:), astrolabeWindowPoint, nil);
                NSMutableArray *astrolabePending = [NSMutableArray arrayWithObject:astrolabeWindow];
                NSMutableArray *astrolabeMatches = [NSMutableArray array];
                NSString *astrolabeIdentifier = ASTROLABE_IDENTIFIER;
                NSString *astrolabeLabel = ASTROLABE_LABEL;
                while ([astrolabePending count] != 0) {
                    UIView *astrolabeView = [astrolabePending lastObject];
                    [astrolabePending removeLastObject];
                    if ([astrolabeView isHidden] || [astrolabeView alpha] <= 0.01) continue;
                    [astrolabePending addObjectsFromArray:[astrolabeView subviews]];
                    if (![NSStringFromClass([astrolabeView class]) isEqualToString:ASTROLABE_CLASS]) continue;
                    if (astrolabeIdentifier != nil) {
                        if ([[astrolabeView accessibilityIdentifier] isEqualToString:astrolabeIdentifier]) {
                            [astrolabeMatches addObject:astrolabeView];
                        }
                    } else if ([[astrolabeView accessibilityLabel] isEqualToString:astrolabeLabel] &&
                        (astrolabeHit == astrolabeView || [astrolabeHit isDescendantOfView:astrolabeView])) {
                        [astrolabeMatches addObject:astrolabeView];
                    }
                }
                UIControl *astrolabeControl = [astrolabeMatches firstObject];
                if ([astrolabeMatches count] == 1 && [astrolabeControl isKindOfClass:[UIControl class]] &&
                    [astrolabeControl window] == astrolabeWindow) {
                    if (![astrolabeControl isEnabled] || ![astrolabeControl isUserInteractionEnabled]) {
                        astrolabeStatus = 6;
                    } else if (([astrolabeControl allControlEvents] & UIControlEventTouchUpInside) == 0) {
                        astrolabeStatus = 7;
                    } else if (astrolabeHit != astrolabeControl && ![astrolabeHit isDescendantOfView:astrolabeControl]) {
                        astrolabeStatus = 4;
                    } else {
                        $astrolabe_target = astrolabeControl;
                        astrolabeStatus = 0;
                    }
                } else if ([astrolabeMatches count] > 1) {
                    astrolabeStatus = 5;
                }
            }
        }
        astrolabeStatus;
    })
    """#
}
