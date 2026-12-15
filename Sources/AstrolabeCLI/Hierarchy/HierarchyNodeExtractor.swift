//
//  HierarchyNodeExtractor.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/3.
//

import Foundation

struct HierarchyNodeRecord {
    /// Raw node dictionary returned by the Runtime UI Provider.
    let node: [String: Any]

    /// Stable hierarchy path from the root to the current node.
    let hierarchyPath: String

    /// Depth of the current node, where the root is 0.
    let depth: Int

    /// Index of the current node among its siblings.
    let siblingIndex: Int

    /// Native window that owns this render or semantic node, when known.
    let windowID: String?

    /// Intersection of clipping ancestors in screen points. Nil means no clip, null means empty.
    var ancestorClipInScreen: CGRect?

    /// Only clipping views restrict descendants, which may overflow other parents.
    fileprivate var childClipInScreen: CGRect? {
        guard node["clipsToBounds"] as? Bool == true else { return ancestorClipInScreen }
        guard let frame = CGRect(fields: node["frame"]) else { return .null }
        return ancestorClipInScreen?.intersection(frame) ?? frame
    }
}

struct HierarchyNodeVisibility {
    /// Whether render hidden/alpha states permit display; nil when no render proof was captured.
    let hierarchyVisible: Bool?

    /// Runtime basic visibility; semantic AX geometry alone does not prove this fact.
    let onscreen: Bool?
}

struct HierarchyNodeExtractor {
    private let valueFormatter = NodeDetailValueFormatter()
    private let semanticRoleClassifier = NodeSemanticRoleClassifier()

    func collectNodes(in hierarchy: [String: Any]) -> [[String: Any]] {
        collectNodes(from: hierarchy["displayItems"]) + collectNodes(from: hierarchy["semanticItems"])
    }

    func collectNodeRecords(in hierarchy: [String: Any]) -> [HierarchyNodeRecord] {
        let capture = hierarchy["semanticCapture"] as? [String: Any]
        return collectNodeRecords(from: hierarchy["displayItems"], parentPath: "", depth: 0, windowID: nil)
            + collectNodeRecords(from: hierarchy["semanticItems"], parentPath: "semantic", depth: 0,
                                 windowID: capture?["windowID"] as? String)
    }

    func isVisibleNode(_ node: [String: Any]) -> Bool {
        visibility(from: node).onscreen == true
    }

    func nodeSnapshot(from node: [String: Any]) -> [String: Any] {
        if node["kind"] as? String == "semantic" {
            var result = node
            result.removeValue(forKey: "subitems")
            result["text"] = text(from: node)
            result["semanticRoles"] = semanticRoles(from: node).map(\.rawValue).sorted()
            return result
        }
        let visibility = visibility(from: node)
        var snapshot: [String: Any] = [
            "oid": nodeIdentifier(from: node["oid"]) ?? "",
            "detailOid": nodeIdentifier(from: node["detailOid"])
                ?? nodeIdentifier(from: node["oid"])
                ?? "",
            "className": node["className"] as? String ?? "",
            "frame": node["frame"] ?? [:],
            "bounds": node["bounds"] ?? [:],
            "visible": visibility.onscreen == true,
            "onscreen": visibility.onscreen == true,
            "hierarchyVisible": visibility.hierarchyVisible == true,
            "hidden": node["hidden"] as? Bool ?? false,
            "inHiddenHierarchy": node["inHiddenHierarchy"] as? Bool ?? false,
            "alpha": numericValue(from: node["alpha"]) ?? 1,
            "semanticRoles": semanticRoles(from: node).map(\.rawValue).sorted()
        ]
        if let classChain = node["classChain"] as? [String] {
            snapshot["classChain"] = classChain
        }
        if let memoryAddress = node["memoryAddress"] as? String, !memoryAddress.isEmpty {
            snapshot["memoryAddress"] = memoryAddress
        }
        if let backgroundColor = node["backgroundColor"] {
            snapshot["backgroundColor"] = backgroundColor
            if let colorHex = valueFormatter.colorHex(from: backgroundColor, attrTypeName: "color") {
                snapshot["backgroundColorHex"] = colorHex
            }
            if let colorRGBA = valueFormatter.colorRGBA(from: backgroundColor, attrTypeName: "color") {
                snapshot["backgroundColorRGBA"] = colorRGBA
            }
        }
        if let text = text(from: node) {
            snapshot["text"] = text
        }
        if let kind = node["kind"] as? String {
            snapshot["kind"] = kind
        }
        if let indentLevel = node["indentLevel"] {
            snapshot["indentLevel"] = indentLevel
        }
        return snapshot
    }

    func visibility(from node: [String: Any]) -> HierarchyNodeVisibility {
        if node["kind"] as? String == "semantic" {
            return HierarchyNodeVisibility(hierarchyVisible: node["hierarchyVisible"] as? Bool,
                                           onscreen: node["onscreen"] as? Bool)
        }
        let hidden = node["hidden"] as? Bool ?? false
        let hiddenByAncestor = node["inHiddenHierarchy"] as? Bool ?? false
        let effectiveAlpha = numericValue(from: node["effectiveAlpha"])
            ?? numericValue(from: node["alpha"])
            ?? 1
        return HierarchyNodeVisibility(
            hierarchyVisible: !hidden && !hiddenByAncestor && effectiveAlpha > 0.01,
            onscreen: node["visible"] as? Bool ?? false
        )
    }

    func nodeSnapshot(from record: HierarchyNodeRecord) -> [String: Any] {
        var snapshot = nodeSnapshot(from: record.node)
        snapshot["hierarchyPath"] = record.hierarchyPath
        snapshot["depth"] = record.depth
        snapshot["siblingIndex"] = record.siblingIndex
        return snapshot
    }

    func textNodeSnapshot(from node: [String: Any]) -> [String: Any]? {
        guard let text = text(from: node) else {
            return nil
        }
        return [
            "oid": nodeIdentifier(from: node["oid"]) ?? "",
            "detailOid": nodeIdentifier(from: node["detailOid"])
                ?? nodeIdentifier(from: node["oid"])
                ?? "",
            "className": node["className"] as? String ?? "",
            "text": text,
            "frame": node["frame"] ?? [:]
        ]
    }

    func textNodeSnapshot(from record: HierarchyNodeRecord) -> [String: Any]? {
        guard var snapshot = textNodeSnapshot(from: record.node) else {
            return nil
        }
        snapshot["hierarchyPath"] = record.hierarchyPath
        snapshot["depth"] = record.depth
        snapshot["siblingIndex"] = record.siblingIndex
        return snapshot
    }

    func text(from node: [String: Any]) -> String? {
        guard let text = node["customDisplayTitle"] as? String, !text.isEmpty else {
            return nil
        }
        return text
    }

    func semanticRoles(from node: [String: Any]) -> Set<NodeSemanticRole> {
        semanticRoleClassifier.roles(for: node)
    }

    func accessibilityIdentifier(from node: [String: Any]) -> String? {
        let accessibility = node["accessibility"] as? [String: Any]
        return nodeIdentifier(from: accessibility?["identifier"])
    }

    func numericValue(from value: Any?) -> Double? {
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

    func nodeIdentifier(from value: Any?) -> String? {
        guard let identifier = value as? String, !identifier.isEmpty else {
            return nil
        }
        return identifier
    }

    private func collectNodes(from value: Any?) -> [[String: Any]] {
        guard let value else {
            return []
        }

        var result: [[String: Any]] = []
        var stack: [Any] = [value]
        while let current = stack.popLast() {
            if let array = current as? [Any] {
                stack.append(contentsOf: array.reversed())
                continue
            }
            guard let dictionary = current as? [String: Any] else {
                continue
            }
            if dictionary["className"] is String {
                result.append(dictionary)
            }
            if let subitems = dictionary["subitems"] as? [Any] {
                stack.append(contentsOf: subitems.reversed())
            }
        }
        return result
    }

    private func collectNodeRecords(
        from value: Any?,
        parentPath: String,
        depth: Int,
        windowID: String?,
        ancestorClipInScreen: CGRect? = nil
    ) -> [HierarchyNodeRecord] {
        guard let array = value as? [Any] else {
            return []
        }

        var result: [HierarchyNodeRecord] = []
        for (index, item) in array.enumerated() {
            guard let dictionary = item as? [String: Any],
                  dictionary["className"] is String else {
                continue
            }
            let pathComponent = "\(dictionary["className"] as? String ?? "Unknown")[\(index)]"
            let hierarchyPath = parentPath.isEmpty ? pathComponent : "\(parentPath)/\(pathComponent)"
            let isWindowRoot = parentPath.isEmpty && (dictionary["runtimeRole"] as? String == "window"
                || semanticRoles(from: dictionary).contains(.window))
            let owner = isWindowRoot ? nodeIdentifier(from: dictionary["oid"]) : windowID
            let record = HierarchyNodeRecord(
                node: dictionary,
                hierarchyPath: hierarchyPath,
                depth: depth,
                siblingIndex: index,
                windowID: owner,
                ancestorClipInScreen: ancestorClipInScreen
            )
            result.append(record)
            result.append(contentsOf: collectNodeRecords(
                from: dictionary["subitems"],
                parentPath: hierarchyPath,
                depth: depth + 1,
                windowID: owner,
                ancestorClipInScreen: record.childClipInScreen
            ))
        }
        return result
    }
}
