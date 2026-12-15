//
//  BaselineNodeIndexBuilder.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/3.
//

import Foundation

struct BaselineNodeIndexBuilder {
    private let extractor: HierarchyNodeExtractor

    init(extractor: HierarchyNodeExtractor = HierarchyNodeExtractor()) {
        self.extractor = extractor
    }

    func buildIndex(from hierarchy: [String: Any], screenshot: ScreenshotPayloadMetadata) -> [String: Any] {
        let nodes = extractor.collectNodeRecords(in: hierarchy)
            .filter { extractor.isVisibleNode($0.node) }
            .map { record in
                var snapshot = extractor.nodeSnapshot(from: record)
                snapshot["frameInWindow"] = screenshot.frameInWindow(from: record.node["frame"])
                return snapshot
            }
        return [
            "schemaVersion": 2,
            "nodeCount": nodes.count,
            "nodes": nodes
        ]
    }
}
