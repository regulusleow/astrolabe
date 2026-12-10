//
//  ScreenshotNodeRegionBuilder.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/7/3.
//

import Foundation

struct ScreenshotNodeRegionBuilder {
    private let extractor: HierarchyNodeExtractor

    init(extractor: HierarchyNodeExtractor = HierarchyNodeExtractor()) {
        self.extractor = extractor
    }

    func ignoreRegion(from record: HierarchyNodeRecord, screenshot: ScreenshotPayloadMetadata) -> ScreenshotIgnoreRegion? {
        guard let frame = screenshot.pixelFrame(from: record.node["frame"])?.integral,
              let x = Int(exactly: frame.minX), let y = Int(exactly: frame.minY),
              let width = Int(exactly: frame.width), let height = Int(exactly: frame.height),
              width > 0, height > 0 else { return nil }
        return ScreenshotIgnoreRegion(x: x, y: y, width: width, height: height)
    }

    func ignoredRegionMetadata(record: HierarchyNodeRecord, region: ScreenshotIgnoreRegion) -> [String: Any] {
        var snapshot = extractor.nodeSnapshot(from: record)
        snapshot["frameInPixels"] = region.dictionary
        snapshot["ignoreRegion"] = region.dictionary
        return snapshot
    }
}
