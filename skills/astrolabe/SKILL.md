---
name: astrolabe
description: Use when inspecting a running app UI, reviewing implementation against supplied designs, or testing explicitly requested UIKit interactions on an eligible iOS device or simulator.
---

# Astrolabe

Use Astrolabe MCP to read the UI hierarchy and node properties of a running app. Read screenshots on platforms that provide screenshot capture. UI review is read-only by default, and every conclusion must be based on current runtime evidence.

## 1. Acceptance prerequisites

First use `list_apps` to check runtime availability and compatibility. Only then use `inspect_screen` to confirm the target state. Before formal acceptance, all of these conditions must hold:

- The app must be running and remain in the foreground.
- `list_apps` finds the target app, and its `compatibility.status` allows inspection to continue.
- `inspect_screen` confirms that the current screen shows the UI, component, or state to be reviewed.

A successful build, passed unit tests, completed installation, or an app that was launched and then killed does not make the app inspectable.

If `list_apps` cannot find the target app, stop and ask the developer to launch it and keep it in the foreground. If compatibility does not allow inspection, report `compatibility.status` and `recoverySuggestion`, then stop. If the target state is not shown, state which UI, component, or state the developer must prepare, then wait for the developer.

Keep design acceptance read-only: do not click, scroll, type, trigger UI elements, events, routes or deep links, or change business state.

After the developer prepares the target state, restart from `list_apps`.

## 2. Basic Astrolabe MCP calls

Call the tools in this order:

1. `list_apps`: confirm that the target app is discoverable and obtain the latest `appId`; check `compatibility.status`, and report `recoverySuggestion` and stop if incompatible.
2. `inspect_screen`: confirm that the current UI and state match the acceptance target, then obtain a new `snapshotId`.
3. `find_nodes`: find candidate nodes by text, semantic role, or class name.
4. `inspect_node` or `summarize_node_detail`: read a node's frame, text, style, and other properties.
5. `capture_screenshot`: capture the current rendered result on platforms that provide screenshot capture. For a native macOS app, use the AppKit hierarchy and node details.
6. For exact assertions, use `check_node`, `check_node_detail`, `check_style`, or `check_layout`.

Within one static inspection, reuse the same `appId` and `snapshotId` for hierarchy, lookup, detail, and assertion tools. A screenshot represents the latest state at capture time and is not guaranteed to be synchronized with an older snapshot.

After the app is restarted, killed, or reinstalled, run `list_apps` and `inspect_screen` again and discard the old `appId`, `snapshotId`, and node identifiers. If only the target state changes, run `list_apps` again to confirm the current `appId`, then run `inspect_screen` for a new `snapshotId`; the `appId` may stay the same, but do not reuse the old snapshot or node evidence.

If multiple nodes match, narrow the selector instead of guessing. When evidence is missing, report “unable to verify” instead of inferring runtime behavior from source code.

## 3. Authorized Debug interaction

Run interactions only on explicit user request. Keep the Debug app in the foreground. Configure the MCP server with the absolute path of the matching local Debug `.app` for the target.

- For a USB iOS device, set `ASTROLABE_IOS_LLDB_DEBUG_APP` to the signed device build. Keep the paired device unlocked with Developer Mode enabled.
- For iOS Simulator, set `ASTROLABE_IOS_LLDB_SIMULATOR_DEBUG_APP` to the build installed on the booted simulator.

Use `list_apps` to select the `appId` with the requested `connectionKind`. Require the action advertised for that `appId` in `interactionActionsByAppId`. After unlock or foreground return, discover the target again and capture a fresh snapshot.

1. Confirm the entry page using `inspect_screen`. Use `find_nodes` with that snapshot to identify exactly one visible native control, preferably by its accessibility identifier.
2. For `activateControl`, call `activate_control` once with `appId`, `snapshotId`, and `oid`. Allow at least 180 seconds for the client request so the Host can complete debugger cleanup. Record the dispatch status, callback trace, and detach status.
3. For `inputText`, call `input_text` once with `appId`, `snapshotId`, `oid`, and `text` for an already focused, editable `UITextField` or `UITextView`. Ask the user to enter passwords and verification codes directly. Keep the input value out of notes and reports.
4. After detach, take fresh snapshots until the expected page or field state is visible or a finite deadline expires. If dispatch is uncertain or the tool times out, inspect the current state before considering a retry. Repeat observation during the assertion window.
5. Report dispatch, observed callbacks when available, and the page or field assertion independently. If the assertion times out, preserve the last snapshot and the missing conditions.

When the target or capability is unavailable, report the blocker and wait for the developer to restore the target state.

## 4. Design consistency review

Confirm the design references, target UI state, and runtime environment before inspecting the current screen. Design references may include design tool files, images, annotations, visual specifications, design systems, or an accepted reference UI. If the runtime state does not match the acceptance target, follow the prerequisites and wait for the developer.

Compare each design requirement with the runtime actual:

- Text, font family, font size, font weight, line height, and wrapping
- Text, background, border, and icon colors and opacity
- Position, width, height, alignment, relative spacing, and safe areas
- Corner radius, borders, shadows, clipping, and occlusion
- Image or icon assets, aspect ratio, scaling, and rendered output

Use node properties for exact values and screenshots for overall composition. Verify relative spacing from the relevant node frames or with `check_layout`.

Use this report structure:

```markdown
### Target
- App, runtime environment, target state, `appId`, `snapshotId`, and node `oid`

### Differences
| Item | Design requirement | Runtime actual | Evidence | Result |
| --- | --- | --- | --- | --- |

### Conclusion
- Aligned / Not aligned / Unable to verify
```
