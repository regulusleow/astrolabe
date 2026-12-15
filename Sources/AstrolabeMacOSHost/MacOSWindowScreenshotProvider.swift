//
//  MacOSWindowScreenshotProvider.swift
//  astrolabe
//
//  Created by regulusleow on 2026/12/10.
//

import AstrolabeCLI
import AstrolabeScreenshotSupport
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import os

struct MacOSWindowScreenshotOptionsBuilder: ScreenshotCaptureOptionsBuilding {
    func build(from arguments: ScreenshotCaptureSourceArguments) throws -> ScreenshotCaptureOptions {
        guard arguments.source != .virtual else {
            throw CLIError.invalidArgument("macOS window screenshots support --source auto or physical")
        }
        return ScreenshotCaptureOptions(target: .automatic, targetIdentifier: arguments.targetIdentifier)
    }
}

struct MacOSWindowScreenshotProvider: PlatformScreenshotProviding {
    func capture(
        appId: String,
        options: ScreenshotCaptureOptions,
        screenMetadata: () throws -> [String: Any]
    ) throws -> [String: Any] {
        guard #available(macOS 14.2, *) else {
            throw CLIError.commandFailed("macOS window screenshots require macOS 14.2 or later")
        }
        let hierarchy = try screenMetadata()
        let windows = (hierarchy["displayItems"] as? [[String: Any]] ?? []).filter {
            $0["runtimeRole"] as? String == "window"
        }
        let selectedWindow: [String: Any]
        if let requestedID = options.targetIdentifier {
            guard let match = windows.first(where: { $0["oid"] as? String == requestedID }) else {
                throw CLIError.invalidArgument("--target-id must be a visible window oid from capture-hierarchy for this app")
            }
            selectedWindow = match
        } else {
            guard windows.count == 1, let window = windows.first else {
                throw CLIError.invalidArgument("Specify --target-id with a window oid from capture-hierarchy")
            }
            selectedWindow = window
        }
        guard let windowID = selectedWindow["oid"] as? String,
              let extensions = selectedWindow["extensions"] as? [String: Any],
              let number = extensions["macos.window.number"] as? Int64,
              let nativeID = CGWindowID(exactly: number), nativeID != kCGNullWindowID else {
            throw CLIError.commandFailed("The Runtime did not report a native window number. Update the macOS Runtime and recapture the hierarchy")
        }
        guard let app = hierarchy["app"] as? [String: Any],
              let processIdentifier = app["processIdentifier"] as? String,
              let pid = pid_t(processIdentifier), pid > 0,
              let bundleID = app["bundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw CLIError.commandFailed("The Runtime did not identify the application that owns this window")
        }

        // Query the display first to establish the WindowServer connection needed for background ScreenCaptureKit requests.
        guard CGMainDisplayID() != kCGNullDirectDisplay else {
            throw CLIError.commandFailed("No display is available for macOS window capture")
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw CLIError.commandFailed("Enable Screen Recording for the Astrolabe Host in System Settings, then retry")
        }

        let readiness = DispatchSemaphore(value: 0)
        let completion = OSAllocatedUnfairLock<Result<CapturedWindow, Error>?>(initialState: nil)
        let task = Task.detached {
            let result: Result<CapturedWindow, Error>
            do {
                result = .success(try await Self.captureWindow(nativeID: nativeID, pid: pid, bundleID: bundleID))
            } catch {
                result = .failure(error)
            }
            completion.withLock { $0 = result }
            readiness.signal()
        }
        guard readiness.wait(timeout: .now() + 10) == .success else {
            task.cancel()
            throw CLIError.commandFailed("Timed out capturing the macOS window")
        }
        guard let result = completion.withLock({ $0 }) else {
            throw CLIError.invalidScreenshot("ScreenCaptureKit returned no window image")
        }
        let captured = try result.get()
        return try SystemScreenshotPayloadBuilder().payload(
            appId: appId, hierarchy: hierarchy, pngData: captured.png, source: "macosWindow",
            sourceMetadata: [
                "windowId": windowID,
                "scale": captured.scale,
                "pointWidth": Double(captured.frame.width),
                "pointHeight": Double(captured.frame.height),
                "frameInScreen": [
                    "x": Double(captured.frame.minX), "y": Double(captured.frame.minY),
                    "width": Double(captured.frame.width), "height": Double(captured.frame.height),
                    "coordinateSpace": "screen", "unit": "logical"
                ]
            ]
        )
    }

    @available(macOS 14.2, *)
    private static func captureWindow(nativeID: CGWindowID, pid: pid_t, bundleID: String) async throws -> CapturedWindow {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: {
            $0.windowID == nativeID && $0.owningApplication?.processID == pid &&
                $0.owningApplication?.bundleIdentifier == bundleID
        }) else {
            throw CLIError.commandFailed("The requested window is no longer available. Recapture the hierarchy to obtain a current window oid")
        }
        try Task.checkCancellation()
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let frame = filter.contentRect
        let scale = Double(filter.pointPixelScale)
        let width = (Double(frame.width) * scale).rounded()
        let height = (Double(frame.height) * scale).rounded()
        guard let pixelWidth = Int(exactly: width), let pixelHeight = Int(exactly: height),
              pixelWidth > 0, pixelHeight > 0, scale > 0 else {
            throw CLIError.invalidScreenshot("ScreenCaptureKit reported invalid window dimensions")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = pixelWidth
        configuration.height = pixelHeight
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard image.width == pixelWidth, image.height == pixelHeight else {
            throw CLIError.invalidScreenshot("The captured image size does not match the window dimensions")
        }
        let data = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CLIError.invalidScreenshot("Could not create a PNG encoder for the window image")
        }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else {
            throw CLIError.invalidScreenshot("Could not encode the window image as PNG")
        }
        return CapturedWindow(png: data as Data, frame: frame, scale: scale)
    }

    private struct CapturedWindow: Sendable {
        /// PNG of the content area and window chrome, excluding the exterior shadow.
        let png: Data
        /// Capture bounds in logical screen coordinates.
        let frame: CGRect
        /// Ratio of pixels to logical points for this window capture.
        let scale: Double
    }
}
