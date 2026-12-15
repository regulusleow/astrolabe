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
    private let debugApp: IOSLLDBDebugApp
    private let devices = IOSLLDBDeviceBinding()

    init(debugApp: IOSLLDBDebugApp) throws {
        self.debugApp = debugApp
        descriptor = try InteractionProviderDescriptor(
            identifier: "astrolabe-ios-lldb", platform: .ios,
            supportedDeviceKinds: [.physical], supportedActionKinds: [.activateControl, .inputText]
        )
    }

    func availableActions(for app: InspectableAppRecord) -> Set<InteractionActionKind> {
        guard app.platform == .ios, app.connectionKind == "usb",
              app.applicationIdentifier == debugApp.identifier, app.capabilities.contains(.hierarchy),
              let pid = Int32(app.processIdentifier), pid > 0 else { return [] }
        return [.activateControl, .inputText]
    }

    func canHandle(target: InteractionTarget) -> Bool {
        guard let app = IOSRuntimeAppIdentifier(rawValue: target.appId),
              app.connectionKind == "usb", app.deviceIdentifier == target.deviceIdentifier,
              case .control(let control) = target.locator else { return false }
        return control.applicationIdentifier == debugApp.identifier
    }

    func perform(_ request: InteractionRequest) throws -> InteractionResult {
        guard descriptor.supportedActionKinds.contains(request.action.kind), canHandle(target: request.target),
              case .control(let control) = request.target.locator,
              let pid = Int32(request.target.processIdentifier), pid > 0 else {
            throw ControlActivationFailure("invalid_target", "The target must be an LLDB-enabled control on a USB iOS device")
        }
        let device = try devices.resolveDevice(for: request.target, bundleIdentifier: debugApp.identifier)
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
            device: device.identifier, pid: pid, bundle: debugApp.identifier,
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
            dispatchGate: IOSLLDBDispatchGate(directory: directory, isConnected: { devices.isConnected(device) })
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

    private func quoted(_ token: String) -> String {
        "\"" + token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

}

private struct IOSLLDBControlRequest: Encodable {
    /// CoreDevice identifier of the wired debug device.
    let device: String
    /// Runtime PID checked against the application on that device.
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
