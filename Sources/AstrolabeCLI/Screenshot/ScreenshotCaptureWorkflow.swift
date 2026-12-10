//
//  ScreenshotCaptureWorkflow.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/7/3.
//

import Foundation

struct ScreenshotCapture {
    /// Raw screenshot and metadata returned by the platform provider.
    let payload: [String: Any]
    /// Coordinates and target of the captured image.
    let metadata: ScreenshotPayloadMetadata
    /// Live hierarchy used by the provider when resolving a window.
    let sourceHierarchy: [String: Any]?

    func windowHierarchy() throws -> [String: Any]? {
        guard let windowID = metadata.windowID else { return nil }
        guard var hierarchy = sourceHierarchy,
              let roots = hierarchy["displayItems"] as? [[String: Any]],
              let root = roots.first(where: { $0["oid"] as? String == windowID }),
              let hierarchyFrame = ScreenshotPayloadMetadata.rect(from: root["frame"]),
              let screenshotFrame = metadata.windowFrame, metadata.scale > 0, metadata.scale.isFinite else {
            throw CLIError.invalidScreenshot("The window screenshot has no matching hierarchy")
        }
        let pointTolerance = 1 / metadata.scale
        guard abs(hierarchyFrame.minX - screenshotFrame.minX) <= pointTolerance,
              abs(hierarchyFrame.minY - screenshotFrame.minY) <= pointTolerance,
              abs(hierarchyFrame.width - screenshotFrame.width) <= pointTolerance,
              abs(hierarchyFrame.height - screenshotFrame.height) <= pointTolerance else {
            throw CLIError.invalidScreenshot("The window moved or resized during capture. Capture it again once stationary")
        }
        hierarchy["displayItems"] = [root]
        hierarchy["viewport"] = root["frame"]
        hierarchy["semanticItems"] = nil
        hierarchy["semanticCapture"] = nil
        hierarchy["relations"] = nil
        hierarchy["extensions"] = nil
        return hierarchy
    }
}

struct ScreenshotCaptureWorkflow {
    private let service: any RuntimeUIHierarchyCapturing
    private let screenshotProvider: ScreenshotProviding

    init(
        service: any RuntimeUIHierarchyCapturing,
        screenshotProvider: ScreenshotProviding
    ) {
        self.service = service
        self.screenshotProvider = screenshotProvider
    }

    func capture(appId: String, options: ScreenshotCaptureOptions) throws -> ScreenshotCapture {
        var sourceHierarchy: [String: Any]?
        let payload = try screenshotProvider.capture(
            appId: appId,
            options: options,
            screenMetadata: {
                let hierarchy = try service.fetchHierarchy(appId: appId)
                sourceHierarchy = hierarchy
                return hierarchy
            }
        )
        return ScreenshotCapture(payload: payload, metadata: ScreenshotPayloadMetadata(rawPayload: payload),
                                 sourceHierarchy: sourceHierarchy)
    }
}
