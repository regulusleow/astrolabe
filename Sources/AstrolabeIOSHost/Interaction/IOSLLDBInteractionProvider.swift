//
//  IOSLLDBInteractionProvider.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

import AstrolabeCLI
import AstrolabeIOSDeviceSupport
import Foundation

struct IOSLLDBInteractionProvider: PlatformInteractionPerforming, InteractionCapabilityAdvertising {
    let descriptor: InteractionProviderDescriptor
    private let debugApps: [InteractionDeviceKind: IOSLLDBDebugApp]
    private let devices = IOSLLDBDeviceBinding()
    private let simulators = IOSLLDBSimulatorBinding()

    init(debugApps: [InteractionDeviceKind: IOSLLDBDebugApp]) throws {
        self.debugApps = debugApps
        descriptor = try InteractionProviderDescriptor(
            identifier: "astrolabe-ios-lldb", platform: .ios,
            supportedDeviceKinds: Set(debugApps.keys), supportedActionKinds: [.activateControl, .inputText]
        )
    }

    func availableActions(for app: InspectableAppRecord) -> Set<InteractionActionKind> {
        guard app.platform == .ios, let kind = InteractionDeviceKind(iosConnectionKind: app.connectionKind),
              app.applicationIdentifier == debugApps[kind]?.identifier, app.capabilities.contains(.hierarchy),
              let pid = Int32(app.processIdentifier), pid > 0 else { return [] }
        return descriptor.supportedActionKinds
    }

    func canHandle(target: InteractionTarget) -> Bool {
        guard let app = IOSRuntimeAppIdentifier(rawValue: target.appId),
              InteractionDeviceKind(iosConnectionKind: app.connectionKind) == target.deviceKind,
              app.deviceIdentifier == target.deviceIdentifier, let debugApp = debugApps[target.deviceKind],
              case .control(let control) = target.locator else { return false }
        return control.applicationIdentifier == debugApp.identifier
    }

    func perform(_ request: InteractionRequest) throws -> InteractionResult {
        guard descriptor.supportedActionKinds.contains(request.action.kind), canHandle(target: request.target),
              let debugApp = debugApps[request.target.deviceKind], case .control(let control) = request.target.locator,
              let pid = Int32(request.target.processIdentifier), pid > 0 else {
            throw ControlActivationFailure("invalid_target", "The target must be an LLDB-enabled iOS control on a USB device or simulator")
        }
        let attachment = try resolveAttachment(for: request.target, pid: pid, debugApp: debugApp)
        let directory = try IOSLLDBProcess.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let program = directory.appendingPathComponent("astrolabe_lldb_control.py")
        let expression = directory.appendingPathComponent("control.txt")
        let callbacks = directory.appendingPathComponent("callbacks.txt")
        let payload = directory.appendingPathComponent("request.json")
        let receipt = directory.appendingPathComponent("response.json")
        let cancel = directory.appendingPathComponent("cancel")
        let started = directory.appendingPathComponent("dispatch-started")
        let textURL = directory.appendingPathComponent("text.txt")
        try IOSLLDBControlScript.session.write(to: program, atomically: true, encoding: .utf8)
        try IOSLLDBControlScript.expression.write(to: expression, atomically: true, encoding: .utf8)
        if case .inputText(let text) = request.action {
            try text.write(to: textURL, atomically: true, encoding: .utf8)
            try IOSLLDBControlScript.textInput.write(
                to: directory.appendingPathComponent("input.txt"), atomically: true, encoding: .utf8
            )
        } else {
            try IOSLLDBControlScript.callbackDiscovery.write(to: callbacks, atomically: true, encoding: .utf8)
        }
        try JSONEncoder().encode(IOSLLDBControlRequest(
            device: attachment.device, pid: pid, bundle: debugApp.identifier,
            className: control.className, identifier: control.identifier, label: control.label,
            frame: [control.screenFrame.minX, control.screenFrame.minY, control.screenFrame.width, control.screenFrame.height],
            portrait: request.target.orientation == .portrait
        )).write(to: payload, options: .atomic)
        let process = try IOSLLDBProcess.run(
            executable: "/usr/bin/xcrun",
            arguments: ["lldb", "--no-lldbinit", "--no-use-colors", "--batch", debugApp.executable.path,
                        "-o", "command script import \(quoted(program.path))",
                        "-o", "astrolabe-activate-control \(quoted(payload.path))"],
            timeout: 65, cancelURL: cancel,
            dispatchGate: IOSLLDBDispatchGate(directory: directory, verifyTarget: attachment.verifyTarget)
        )
        if let data = try? Data(contentsOf: receipt),
           let response = try? JSONDecoder().decode(IOSLLDBControlResponse.self, from: data) {
            let evidence = InteractionEvidence(
                detached: response.detached,
                diagnostic: response.message,
                callbackTrace: response.callbackTrace
            )
            switch response.disposition {
            case "sent":
                return InteractionResult(request: request, status: .sent, evidence: evidence)
            case "unknown":
                return InteractionResult(request: request, status: .uncertain, evidence: evidence)
            default:
                throw ControlActivationFailure(response.code ?? "lldb_rejected", response.message ?? "LLDB stopped before dispatching the event")
            }
        }
        if FileManager.default.fileExists(atPath: started.path) {
            let diagnostic = "LLDB exited without reporting the execution result. Inspect the app before retrying."
            let callback = request.action.kind == .activateControl
                ? InteractionCallbackTrace(status: .incomplete, diagnostic: "LLDB exited before returning callback evidence")
                : nil
            return InteractionResult(request: request, status: .uncertain, evidence: InteractionEvidence(
                detached: false,
                diagnostic: diagnostic,
                callbackTrace: callback
            ))
        }
        throw ControlActivationFailure("lldb_unavailable", "LLDB exited before dispatching the event (status \(process.status))")
    }

    private func resolveAttachment(
        for target: InteractionTarget, pid: Int32, debugApp: IOSLLDBDebugApp
    ) throws -> IOSLLDBAttachment {
        switch target.deviceKind {
        case .physical:
            let device = try devices.resolveDevice(for: target, bundleIdentifier: debugApp.identifier)
            return IOSLLDBAttachment(device: device.identifier, verifyTarget: { devices.isConnected(device) })
        case .virtual:
            let executable = try simulators.resolveExecutable(pid: pid, debugApp: debugApp)
            return IOSLLDBAttachment(device: nil, verifyTarget: { simulators.runningExecutable(pid: pid) == executable })
        }
    }

    private func quoted(_ token: String) -> String {
        "\"" + token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

}

private struct IOSLLDBAttachment {
    /// CoreDevice identifier when LLDB attaches to a remote process.
    let device: String?
    /// Revalidates the original attachment target immediately before dispatch.
    let verifyTarget: () -> Bool
}

private struct IOSLLDBControlRequest: Encodable {
    /// CoreDevice identifier for a USB app, or nil for a local simulator app.
    let device: String?
    /// Runtime PID checked against the selected application.
    let pid: Int32
    /// Bundle identifier of the debug build.
    let bundle: String
    /// Exact native class name from the latest hierarchy.
    let className: String
    /// Preferred accessibility identifier.
    let identifier: String?
    /// Label used with the class and frame when there is no identifier.
    let label: String?
    /// Logical screen rectangle in x, y, width, height order.
    let frame: [Double]
    /// Whether the observed interface orientation was portrait.
    let portrait: Bool
}

private struct IOSLLDBControlResponse: Decodable {
    /// Whether the expression sent, rejected, or could not confirm the event.
    let disposition: String
    /// Stable reason when activation was rejected.
    let code: String?
    /// Error or incomplete evidence description.
    let message: String?
    /// Whether the session explicitly detached.
    let detached: Bool
    /// Registered action methods observed during this dispatch.
    let callbackTrace: InteractionCallbackTrace?
}
