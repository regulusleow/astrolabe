//
//  ScreenshotPayloadMetadata.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/15.
//

import Foundation

struct ScreenshotPayloadMetadata {
    /// Scale factor from logical coordinates to screenshot pixels.
    let scale: Double

    /// Screenshot pixel dimensions, or nil when the payload lacks valid dimensions.
    let dimensions: (width: Int, height: Int)?

    /// Opaque window root ID for a window screenshot.
    let windowID: String?

    /// Window screenshot rectangle in logical screen coordinates.
    let windowFrame: CGRect?

    init(rawPayload: [String: Any]) {
        let screenshot = rawPayload["screenshot"] as? [String: Any] ?? [:]
        windowID = screenshot["windowId"] as? String
        windowFrame = windowID == nil ? nil : CGRect(fields: screenshot["frameInScreen"])
        scale = Self.doubleValue(from: screenshot["scale"]) ?? 1
        if let width = Self.intValue(from: screenshot["width"]),
           let height = Self.intValue(from: screenshot["height"]),
           width > 0,
           height > 0 {
            dimensions = (width, height)
        } else {
            dimensions = nil
        }
    }

    func frameInWindow(from value: Any?) -> [String: Any]? {
        guard let windowFrame, let rect = CGRect(fields: value) else { return nil }
        return Self.rectFields(rect.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY))
    }

    func pixelFrame(for record: HierarchyNodeRecord) -> CGRect? {
        guard var rect = CGRect(fields: record.node["frame"]), scale.isFinite else { return nil }
        if windowFrame != nil {
            // Window captures include off-display pixels. Both visible and fullyClippedByAncestor
            // depend on display intersections, so apply the ancestor clip in window geometry.
            guard record.node["hierarchyVisible"] as? Bool == true else { return nil }
            if let clip = record.ancestorClipInScreen {
                rect = rect.intersection(clip)
                guard !rect.isEmpty else { return nil }
            }
        }
        let scale = max(scale, 0.0001)
        let origin = windowFrame?.origin ?? .zero
        let pixels = CGRect(x: (rect.minX - origin.x) * scale, y: (rect.minY - origin.y) * scale,
                            width: rect.width * scale, height: rect.height * scale)
        guard windowFrame != nil, let dimensions else { return pixels }
        let visible = pixels.intersection(CGRect(x: 0, y: 0, width: dimensions.width, height: dimensions.height))
        return visible.isEmpty ? nil : visible
    }

    static func rectFields(_ rect: CGRect) -> [String: Any] {
        ["x": Double(rect.minX), "y": Double(rect.minY), "width": Double(rect.width), "height": Double(rect.height)]
    }

    private static func doubleValue(from value: Any?) -> Double? {
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        if let double = value as? Double {
            return double
        }
        if let int = value as? Int {
            return Double(int)
        }
        return nil
    }

    private static func intValue(from value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let int = value as? Int {
            return int
        }
        if let double = value as? Double {
            return Int(double)
        }
        return nil
    }
}
