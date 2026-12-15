//
//  SnapshotInteractionCommandGroup.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

import Foundation

package extension InteractionDeviceKind {
    init?(iosConnectionKind: String) {
        switch iosConnectionKind {
        case "usb": self = .physical
        case "simulator": self = .virtual
        default: return nil
        }
    }

    var iosLLDBDebugAppEnvironmentKey: String {
        switch self {
        case .physical: return "ASTROLABE_IOS_LLDB_DEBUG_APP"
        case .virtual: return "ASTROLABE_IOS_LLDB_SIMULATOR_DEBUG_APP"
        }
    }
}

package struct ControlActivationFailure: CLIErrorMetadataProviding, CustomStringConvertible {
    /// Host failure reason without the command prefix.
    package let code: String
    /// Stable failure identifier for the CLI envelope.
    package let errorCode: String
    /// Description of the failed precondition or action.
    package let description: String
    /// Recovery that preserves the single-dispatch contract.
    package let errorRecoverySuggestion: String

    package init(_ code: String, _ description: String, action: InteractionActionKind = .activateControl) {
        self.code = code
        let prefix = action == .inputText ? "input_text" : "activate_control"
        self.errorCode = "\(prefix)_\(code)"
        self.description = description
        self.errorRecoverySuggestion = "Inspect the target app again and address the reported condition before deciding whether to retry"
    }
}

struct SnapshotInteractionCommandGroup: CLICommandHandling {
    let supportedCommands = ["activate-control", "input-text"]
    let service: any RuntimeApplicationDiscovering
    let hierarchyResolver: PageHierarchyResolver
    let interactionRegistry: InteractionRegistry?

    private let extractor = HierarchyNodeExtractor()

    func run(command: String, arguments: [String]) throws -> CLICommandOutput {
        let kind: InteractionActionKind = command == "input-text" ? .inputText : .activateControl
        do {
            return try perform(command: command, arguments: arguments, kind: kind)
        } catch let error as ControlActivationFailure where kind == .inputText {
            throw ControlActivationFailure(error.code, error.description, action: kind)
        }
    }

    private func perform(command: String, arguments: [String], kind: InteractionActionKind) throws -> CLICommandOutput {
        guard arguments.count >= 2 else { throw CLIError.missingArgument("appId") }
        let appId = arguments[1]
        let selectors = try parseSelectors(arguments.dropFirst(2).filter { $0 != "--json" }, command: command)
        guard let interactionRegistry else {
            throw ControlActivationFailure("unavailable", "The Host has no interaction provider")
        }
        let snapshot = try hierarchyResolver.resolve(appId: appId, snapshotIdentifier: selectors.snapshot).snapshot
        let age = Date().timeIntervalSince(snapshot.createdAt)
        guard age >= 0, age <= 60 else {
            throw ControlActivationFailure("stale_snapshot", "The interaction snapshot has expired")
        }
        let expected = try control(in: snapshot, oid: selectors.oid)
        let apps = try service.fetchApps().filter { $0.appId == appId }
        guard apps.count == 1, let app = apps.first, app.platform == .ios,
              let deviceKind = InteractionDeviceKind(iosConnectionKind: app.connectionKind) else {
            throw ControlActivationFailure("target_unavailable", "The iOS Runtime for this snapshot is unavailable")
        }
        guard interactionRegistry.availableActions(for: app).contains(kind.rawValue) else {
            let actionName = kind == .inputText ? "text input" : "control activation"
            throw ControlActivationFailure("disabled", "Set \(deviceKind.iosLLDBDebugAppEnvironmentKey) to enable \(actionName) for this debug app")
        }
        let action: InteractionAction
        if kind == .inputText {
            action = .inputText(try readInputText())
            guard Date().timeIntervalSince(snapshot.createdAt) <= 60 else {
                throw ControlActivationFailure("stale_snapshot", "The interaction snapshot has expired")
            }
        } else {
            action = .activateControl
        }
        let live = try hierarchyResolver.resolve(appId: appId, snapshotIdentifier: nil).snapshot
        guard expected == (try? control(in: live, oid: selectors.oid)),
              let appFields = live.hierarchy["app"] as? [String: Any],
              app.applicationIdentifier == expected.applicationIdentifier,
              appFields["processIdentifier"] as? String == app.processIdentifier,
              let viewport = CGRect(fields: live.hierarchy["viewport"]),
              let rawOrientation = live.hierarchy["interfaceOrientation"] as? String,
              let orientation = orientation(from: rawOrientation),
              snapshot.hierarchy["interfaceOrientation"] as? String == rawOrientation else {
            throw ControlActivationFailure("target_changed", "The target control, app process, or interface orientation changed")
        }
        let request = try InteractionRequest(action: action, target: InteractionTarget(
            appId: appId, deviceIdentifier: app.deviceId, deviceKind: deviceKind,
            processIdentifier: app.processIdentifier, observedAtUnixTime: live.createdAt.timeIntervalSince1970,
            orientation: orientation, viewport: InteractionViewport(width: viewport.width, height: viewport.height),
            locator: .control(expected)
        ))
        let result = try interactionRegistry.perform(request)
        return CLICommandResponse.success(command: command, data: output(result, source: snapshot, oid: selectors.oid))
    }

    private func readInputText() throws -> String {
        let maximumBytes = 16_384
        let data = FileHandle.standardInput.readData(ofLength: maximumBytes + 1)
        guard data.count <= maximumBytes, !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
            throw ControlActivationFailure("invalid_text", "Provide between 1 and \(maximumBytes) bytes of UTF-8 text on standard input")
        }
        return text
    }

    private func parseSelectors(_ tail: [String], command: String) throws -> (snapshot: String, oid: String) {
        guard tail.count == 4 else {
            throw CLIError.invalidArgument("\(command) <appId> --snapshot-id <snapshotId> --oid <oid>")
        }
        var values = [String: String]()
        for index in [0, 2] {
            let key = tail[index]
            let value = tail[index + 1]
            guard key == "--snapshot-id" || key == "--oid", !value.isEmpty, !value.hasPrefix("--"),
                  values.updateValue(value, forKey: key) == nil else {
                throw CLIError.invalidArgument("\(command) requires one --snapshot-id and one --oid")
            }
        }
        guard let snapshot = values["--snapshot-id"], let oid = values["--oid"] else {
            throw CLIError.invalidArgument("\(command) requires both selectors")
        }
        return (snapshot, oid)
    }

    private func control(in snapshot: PageHierarchySnapshot, oid: String) throws -> InteractionControlLocator {
        let nodes = extractor.collectNodeRecords(in: snapshot.hierarchy).map(\.node)
        let matches = nodes.filter { extractor.nodeIdentifier(from: $0["oid"]) == oid && $0["kind"] as? String != "semantic" }
        guard matches.count == 1, let node = matches.first,
              extractor.isVisibleNode(node),
              let name = node["className"] as? String, !name.isEmpty,
              let frame = CGRect(fields: node["frame"]), !frame.isEmpty,
              frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              let app = snapshot.hierarchy["app"] as? [String: Any],
              let bundle = app["bundleIdentifier"] as? String, !bundle.isEmpty else {
            throw ControlActivationFailure("invalid_node", "The snapshot node must identify a unique visible native control with screen coordinates")
        }
        let identifier = extractor.accessibilityIdentifier(from: node)
        let accessibility = node["accessibility"] as? [String: Any]
        let label = extractor.nodeIdentifier(from: accessibility?["label"])
        guard identifier != nil || label?.isEmpty == false else {
            throw ControlActivationFailure("missing_identity", "The target control requires a verifiable accessibility identifier or label")
        }
        return InteractionControlLocator(
            applicationIdentifier: bundle, className: name, identifier: identifier, label: label, screenFrame: frame
        )
    }

    private func orientation(from value: String) -> InteractionOrientation? {
        if value.hasPrefix("portrait") { return .portrait }
        if value.hasPrefix("landscape") { return .landscape }
        return nil
    }

    private func output(_ result: InteractionResult, source: PageHierarchySnapshot, oid: String) -> [String: Any] {
        var data: [String: Any] = [
            "appId": source.appId,
            "snapshotId": source.identifier,
            "oid": oid,
            "action": result.request.action.kind.rawValue,
            "status": result.status.rawValue
        ]
        if let evidence = result.evidence {
            data["detached"] = evidence.detached
            data["diagnostic"] = evidence.diagnostic
            if let trace = evidence.callbackTrace {
                var callbackTrace: [String: Any] = [
                    "status": trace.status.rawValue,
                    "hitCount": trace.callbacks.reduce(0) { $0 + $1.hitCount },
                    "callbacks": trace.callbacks.map { ["symbol": $0.symbol, "hitCount": $0.hitCount] }
                ]
                callbackTrace["threadId"] = trace.threadId
                callbackTrace["diagnostic"] = trace.diagnostic
                data["callbackTrace"] = callbackTrace
            }
        }
        do {
            let observation = try hierarchyResolver.resolve(appId: source.appId, snapshotIdentifier: nil).snapshot
            if let app = observation.hierarchy["app"] as? [String: Any],
               app["processIdentifier"] as? String == result.request.target.processIdentifier {
                data["observationSnapshotId"] = observation.identifier
            } else {
                data["observationError"] = "The app process changed after activation"
            }
        } catch {
            data["observationError"] = "The app snapshot is temporarily unavailable after activation"
        }
        return data
    }
}
