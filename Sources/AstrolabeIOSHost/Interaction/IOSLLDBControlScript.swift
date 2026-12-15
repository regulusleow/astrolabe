//
//  IOSLLDBControlScript.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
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


    def verify_dispatch_target(directory, usb):
        (directory / "dispatch-check").touch()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            check_cancel(directory)
            if (directory / "dispatch-refused").exists():
                if usb:
                    raise Refusal("usb_device_unavailable", "The target USB device disconnected before dispatch")
                raise Refusal("process_changed", "The target simulator process changed before dispatch")
            if (directory / "dispatch-approved").exists():
                return
            time.sleep(0.02)
        if usb:
            raise Refusal("usb_device_unavailable", "Could not reverify the target USB device before dispatch")
        raise Refusal("process_changed", "Could not reverify the target simulator process before dispatch")


    def attach(debugger, request):
        debugger.SetAsync(True)
        if request.get("device"):
            command(debugger, "device select " + request["device"])
            command(debugger, "device process attach -p " + str(request["pid"]))
        else:
            command(debugger, "process attach --pid " + str(request["pid"]))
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


    class CallbackObserver:
        def __init__(self, frame):
            self.thread = frame.GetThread()
            self.target = self.thread.GetProcess().GetTarget()
            self.breakpoints = []
            self.unresolved = 0
            self.diagnostic = None

        def arm(self, frame, options, directory):
            try:
                plan = self.read_plan(frame, options, directory)
                self.unresolved = plan["unresolved"]
                for symbol in plan["symbols"]:
                    breakpoint = self.target.BreakpointCreateByName(symbol)
                    if breakpoint.GetNumResolvedLocations() != 1:
                        self.target.BreakpointDelete(breakpoint.GetID())
                        self.unresolved += 1
                        continue
                    self.breakpoints.append((symbol, breakpoint))
                    breakpoint.SetThreadID(self.thread.GetThreadID())
                    breakpoint.SetAutoContinue(True)
            except Exception as error:
                self.diagnostic = "Callback observation could not be armed: " + str(error)
                self.remove()
            if not self.breakpoints and self.diagnostic is None:
                self.diagnostic = "No registered Objective-C action resolved to a unique breakpoint"

        def read_plan(self, frame, options, directory):
            process = self.thread.GetProcess()
            limit = 8192
            error = lldb.SBError()
            address = process.AllocateMemory(limit, lldb.ePermissionsReadable | lldb.ePermissionsWritable, error)
            if error.Fail() or address in (0, lldb.LLDB_INVALID_ADDRESS):
                raise RuntimeError("Could not allocate the callback metadata buffer")
            try:
                source = (directory / "callbacks.txt").read_text(encoding="utf-8")
                source = source.replace("ASTROLABE_CALLBACK_BUFFER", hex(address)).replace("ASTROLABE_CALLBACK_LIMIT", str(limit))
                size = frame.EvaluateExpression(source, options)
                if size.GetError().Fail() or not size.IsValid():
                    raise RuntimeError("Could not read the registered target-actions")
                length = size.GetValueAsUnsigned(0)
                if not 0 < length <= limit:
                    raise RuntimeError("Callback metadata was empty or exceeded the byte limit")
                data = process.ReadMemory(address, length, error)
                if error.Fail() or len(data) != length:
                    raise RuntimeError("Could not read the complete callback metadata")
                return json.loads(data)
            finally:
                process.DeallocateMemory(address)

        def finish(self, disposition):
            entries = [{"symbol": symbol, "hitCount": bp.GetHitCount()} for symbol, bp in self.breakpoints]
            diagnostic = self.diagnostic
            if not entries:
                status = "unavailable"
            elif disposition != "sent":
                status = "incomplete"
                diagnostic = "Event dispatch did not complete, so these hits establish method entry only"
            else:
                hit = any(item["hitCount"] > 0 for item in entries)
                status = "observed" if hit else ("incomplete" if self.unresolved else "notObserved")
                if self.unresolved:
                    diagnostic = "Some registered actions could not be traced"
            return {
                "status": status,
                "threadId": self.thread.GetThreadID() if entries else None,
                "callbacks": entries,
                "diagnostic": diagnostic,
            }

        def remove(self):
            for _, breakpoint in self.breakpoints:
                self.target.BreakpointDelete(breakpoint.GetID())
            self.breakpoints.clear()


    def execute(frame, request, directory, response):
        text_path = directory / "text.txt"
        text = text_path.read_bytes().decode("utf-8") if text_path.exists() else None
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
            INPUT="YES" if text is not None else "NO",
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
                8: ("unsupported_text_input", "The target is neither a UITextField nor a UITextView"),
            }
            raise Refusal(*reasons.get(code, ("preflight_failed", "LLDB returned no control lookup result")))
        if text is not None:
            dispatch(frame, options, directory, response, usb=bool(request.get("device")), text=text)
            return
        observer = CallbackObserver(frame)
        try:
            observer.arm(frame, options, directory)
            check_cancel(directory)
            dispatch(frame, options, directory, response, usb=bool(request.get("device")))
        finally:
            try:
                response["callbackTrace"] = observer.finish(response["disposition"])
            finally:
                observer.remove()


    def dispatch(frame, options, directory, response, usb, text=None):
        expression = (
            "@import UIKit; [(UIControl *)$astrolabe_target sendActionsForControlEvents:UIControlEventTouchUpInside]; "
            "$astrolabe_control_status = 0; $astrolabe_control_status"
        )
        if text is not None:
            expression = (directory / "input.txt").read_text(encoding="utf-8").replace("ASTROLABE_TEXT", literal(text))
        verify_dispatch_target(directory, usb)
        (directory / "dispatch-started").touch()
        response["disposition"] = "unknown"
        # LLDB can count hits here while ignoring breakpoint stops inside the expression.
        value = frame.EvaluateExpression(expression, options)
        error = value.GetError()
        compile_failed = error.GetType() == lldb.eErrorTypeExpression and error.GetError() in (
            lldb.eExpressionParseError, lldb.eExpressionSetupError,
        )
        if text is not None and not compile_failed:
            compile_failed = re.search(r"^error: <user expression \d+>:\d+:\d+: ", str(error), re.M) is not None
        if compile_failed:
            response["disposition"] = "rejected"
            if text is not None:
                raise Refusal("expression_compile_failed", "LLDB could not compile the text input expression")
            detail = next((line for line in str(error).splitlines() if line.startswith("error: <user expression")), "")
            raise Refusal("expression_compile_failed", ("LLDB could not compile the control expression " + detail).strip())
        if not value.IsValid() or value.GetError().Fail():
            if text is not None:
                raise RuntimeError("Could not confirm completion of text input. Inspect the app before retrying.")
            raise RuntimeError("Could not confirm completion of the control event: " + str(value.GetError()))
        code = value.GetValueAsSigned(-1)
        if code == 0:
            response["disposition"] = "sent"
        elif text is not None:
            refusals = {
                1: ("focus_changed", "The text input is no longer the first responder in the foreground window"),
                2: ("input_not_editable", "The text input is disabled or read-only"),
                3: ("sensitive_input", "Secure text, password, and one-time-code inputs require manual entry"),
                4: ("unsupported_text_input", "Could not verify the target's text input traits"),
            }
            reason = refusals.get(code)
            if reason:
                response["disposition"] = "rejected"
                raise Refusal(*reason)
            raise RuntimeError("LLDB returned an unrecognized text input result")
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

    static let callbackDiscovery = #"""
    @import UIKit;
    @import ObjectiveC;
    ({
        UIControl *astrolabeControl = (UIControl *)$astrolabe_target;
        NSMutableSet *astrolabeSymbols = [NSMutableSet set];
        NSUInteger astrolabeUnresolved = 0;
        NSSet *astrolabeTargets = [astrolabeControl allTargets];
        if ([astrolabeTargets count] > 32) {
            astrolabeUnresolved = [astrolabeTargets count];
        } else {
            for (id astrolabeReceiver in astrolabeTargets) {
                if (astrolabeReceiver == [NSNull null] || class_isMetaClass(object_getClass(astrolabeReceiver))) {
                    astrolabeUnresolved += 1;
                    continue;
                }
                NSArray *astrolabeActions = [astrolabeControl actionsForTarget:astrolabeReceiver
                                                              forControlEvent:UIControlEventTouchUpInside];
                if ([astrolabeActions count] > 32) {
                    astrolabeUnresolved += [astrolabeActions count];
                    continue;
                }
                for (NSString *astrolabeAction in astrolabeActions) {
                    SEL astrolabeSelector = NSSelectorFromString(astrolabeAction);
                    Class astrolabeOwner = object_getClass(astrolabeReceiver);
                    Method astrolabeMethod = class_getInstanceMethod(astrolabeOwner, astrolabeSelector);
                    if (astrolabeMethod == NULL || [astrolabeSymbols count] >= 32) {
                        astrolabeUnresolved += 1;
                        continue;
                    }
                    Class astrolabeParent = class_getSuperclass(astrolabeOwner);
                    while (astrolabeParent != Nil &&
                           class_getInstanceMethod(astrolabeParent, astrolabeSelector) == astrolabeMethod) {
                        astrolabeOwner = astrolabeParent;
                        astrolabeParent = class_getSuperclass(astrolabeOwner);
                    }
                    [astrolabeSymbols addObject:[NSString stringWithFormat:@"-[%@ %@]",
                        NSStringFromClass(astrolabeOwner), astrolabeAction]];
                }
            }
        }
        NSData *astrolabeData = [NSJSONSerialization dataWithJSONObject:@{
            @"symbols": [[astrolabeSymbols allObjects] sortedArrayUsingSelector:@selector(compare:)],
            @"unresolved": @(astrolabeUnresolved)
        } options:0 error:NULL];
        NSUInteger astrolabeSize = [astrolabeData length];
        if (astrolabeSize > ASTROLABE_CALLBACK_LIMIT) {
            astrolabeSize = 0;
        } else if (astrolabeSize > 0) {
            [astrolabeData getBytes:(void *)ASTROLABE_CALLBACK_BUFFER length:astrolabeSize];
        }
        astrolabeSize;
    })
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
                UIView *astrolabeView = [astrolabeMatches firstObject];
                if ([astrolabeMatches count] == 1 && [astrolabeView window] == astrolabeWindow) {
                    UIControl *astrolabeControl = (UIControl *)astrolabeView;
                    if (ASTROLABE_INPUT) {
                        if ([astrolabeView isKindOfClass:[UITextField class]] ||
                            [astrolabeView isKindOfClass:[UITextView class]]) {
                            $astrolabe_target = astrolabeView;
                            astrolabeStatus = 0;
                        } else {
                            astrolabeStatus = 8;
                        }
                    } else if (![astrolabeView isKindOfClass:[UIControl class]]) {
                        astrolabeStatus = 3;
                    } else if (![astrolabeControl isEnabled] || ![astrolabeControl isUserInteractionEnabled]) {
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

    static let textInput = #"""
    @import UIKit;
    @import ObjectiveC;
    ({
        using AstrolabeTextContentType = UITextContentType (*)(id, SEL);
        using AstrolabeSecureText = BOOL (*)(id, SEL);
        using AstrolabeInsertText = void (*)(id, SEL, NSString *);
        UIView *astrolabeView = (UIView *)$astrolabe_target;
        UIWindow *astrolabeWindow = [astrolabeView window];
        int astrolabeStatus = 1;
        if ([NSThread isMainThread] && [astrolabeView isFirstResponder] && [astrolabeWindow isKeyWindow] &&
            [[astrolabeWindow windowScene] activationState] == UISceneActivationStateForegroundActive) {
            BOOL astrolabeEditable = [astrolabeView isKindOfClass:[UITextField class]]
                ? [(UITextField *)astrolabeView isEnabled] : [(UITextView *)astrolabeView isEditable];
            if (!astrolabeEditable || ![astrolabeView isUserInteractionEnabled]) {
                astrolabeStatus = 2;
            } else if (![astrolabeView respondsToSelector:@selector(textContentType)] ||
                ![astrolabeView respondsToSelector:@selector(isSecureTextEntry)] ||
                ![astrolabeView respondsToSelector:@selector(insertText:)]) {
                astrolabeStatus = 4;
            } else {
                // LLDB's imported declarations can omit methods inherited from UIKit protocols.
                UITextContentType astrolabeContent = ((AstrolabeTextContentType)objc_msgSend)(
                    astrolabeView, @selector(textContentType));
                BOOL astrolabeSecure = ((AstrolabeSecureText)objc_msgSend)(astrolabeView, @selector(isSecureTextEntry));
                if (astrolabeSecure || [astrolabeContent isEqualToString:UITextContentTypePassword] ||
                    [astrolabeContent isEqualToString:UITextContentTypeNewPassword] ||
                    [astrolabeContent isEqualToString:UITextContentTypeOneTimeCode]) {
                    astrolabeStatus = 3;
                } else {
                    ((AstrolabeInsertText)objc_msgSend)(astrolabeView, @selector(insertText:), ASTROLABE_TEXT);
                    astrolabeStatus = 0;
                }
            }
        }
        astrolabeStatus;
    })
    """#
}
