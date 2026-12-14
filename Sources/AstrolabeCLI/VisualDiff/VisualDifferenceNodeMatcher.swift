//
//  VisualDifferenceNodeMatcher.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/7/3.
//

import Foundation

struct VisualDifferenceNodeMatcher {
    private let extractor: HierarchyNodeExtractor

    init(extractor: HierarchyNodeExtractor = HierarchyNodeExtractor()) {
        self.extractor = extractor
    }

    func matchAffectedNodes(
        hierarchy: [String: Any], comparison: [String: Any], screenshot: ScreenshotPayloadMetadata, nodeLimit: Int
    ) -> [String: Any] {
        let regions = regions(from: comparison)
        if regions.isEmpty || nodeLimit == 0 {
            return [
                "affectedNodeCount": 0,
                "omittedAffectedNodeCount": 0,
                "affectedNodes": []
            ]
        }

        let matches = extractor.collectNodeRecords(in: hierarchy)
            .filter { extractor.isVisibleNode($0.node) }
            .compactMap { matchedNode(from: $0, regions: regions, screenshot: screenshot) }
            .sorted { lhs, rhs in
                let lhsRegion = lhs["regionIndex"] as? Int ?? 0
                let rhsRegion = rhs["regionIndex"] as? Int ?? 0
                if lhsRegion != rhsRegion {
                    return lhsRegion < rhsRegion
                }
                let lhsRegionRatio = lhs["regionOverlapRatio"] as? Double ?? 0
                let rhsRegionRatio = rhs["regionOverlapRatio"] as? Double ?? 0
                if lhsRegionRatio != rhsRegionRatio {
                    return lhsRegionRatio > rhsRegionRatio
                }
                let lhsNodeRatio = lhs["nodeOverlapRatio"] as? Double ?? 0
                let rhsNodeRatio = rhs["nodeOverlapRatio"] as? Double ?? 0
                if lhsNodeRatio != rhsNodeRatio {
                    return lhsNodeRatio > rhsNodeRatio
                }
                if screenshot.windowID != nil {
                    let lhsPriority = windowTargetPriority(lhs)
                    let rhsPriority = windowTargetPriority(rhs)
                    if lhsPriority != rhsPriority {
                        return lhsPriority > rhsPriority
                    }
                }
                let lhsDepth = lhs["depth"] as? Int ?? 0
                let rhsDepth = rhs["depth"] as? Int ?? 0
                if lhsDepth != rhsDepth {
                    return lhsDepth > rhsDepth
                }
                let lhsArea = lhs["overlapArea"] as? Double ?? 0
                let rhsArea = rhs["overlapArea"] as? Double ?? 0
                if lhsArea != rhsArea {
                    return lhsArea > rhsArea
                }
                let lhsOid = extractor.nodeIdentifier(from: lhs["oid"]) ?? ""
                let rhsOid = extractor.nodeIdentifier(from: rhs["oid"]) ?? ""
                return lhsOid < rhsOid
            }

        let returnedMatches = Array(matches.prefix(nodeLimit))
        return [
            "affectedNodeCount": matches.count,
            "omittedAffectedNodeCount": max(0, matches.count - returnedMatches.count),
            "affectedNodes": returnedMatches
        ]
    }

    // Resolve equal coverage before truncation so a control beats its internal drawing view.
    private func windowTargetPriority(_ node: [String: Any]) -> Int {
        let roles = node["semanticRoles"] as? [String] ?? []
        if roles.contains(NodeSemanticRole.window.rawValue) { return 0 }
        return roles.isEmpty ? 1 : 2
    }

    private func matchedNode(
        from record: HierarchyNodeRecord, regions: [IndexedRect], screenshot: ScreenshotPayloadMetadata
    ) -> [String: Any]? {
        guard let nodeRect = screenshot.pixelFrame(from: record.node["frame"]) else {
            return nil
        }

        var bestRegion: IndexedRect?
        var bestOverlapArea = 0.0
        for region in regions {
            let overlapArea = nodeRect.intersection(region.rect).area
            if overlapArea > bestOverlapArea {
                bestOverlapArea = overlapArea
                bestRegion = region
            }
        }

        guard let bestRegion, bestOverlapArea > 0 else {
            return nil
        }

        var snapshot = extractor.nodeSnapshot(from: record)
        snapshot["frameInWindow"] = screenshot.frameInWindow(from: record.node["frame"])
        snapshot["regionIndex"] = bestRegion.index
        snapshot["overlapArea"] = bestOverlapArea
        snapshot["regionOverlapRatio"] = bestRegion.rect.area == 0 ? 0 : bestOverlapArea / bestRegion.rect.area
        snapshot["nodeOverlapRatio"] = nodeRect.area == 0 ? 0 : bestOverlapArea / nodeRect.area
        snapshot["frameInPixels"] = ScreenshotPayloadMetadata.rectFields(nodeRect)
        snapshot["matchedRegion"] = ScreenshotPayloadMetadata.rectFields(bestRegion.rect)
        return snapshot
    }

    private func regions(from comparison: [String: Any]) -> [IndexedRect] {
        guard let regionDictionaries = comparison["mismatchRegions"] as? [[String: Any]] else {
            return []
        }
        return regionDictionaries.enumerated().compactMap { index, region in
            guard let rect = ScreenshotPayloadMetadata.rect(from: region) else {
                return nil
            }
            return IndexedRect(index: index, rect: rect)
        }
    }
}

private struct IndexedRect {
    /// Index of the difference region in mismatchRegions.
    let index: Int

    /// Difference-region rectangle.
    let rect: CGRect
}

private extension CGRect {
    var area: Double {
        isEmpty ? 0 : width * height
    }
}
