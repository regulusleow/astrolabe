//
//  IOSLLDBDeviceBinding.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

import AstrolabeCLI
import AstrolabeIOSDeviceSupport
import Foundation

struct IOSLLDBDebugApp {
    /// Bundle identifier from the explicitly selected development build.
    let identifier: String
    /// Local executable used by LLDB to load the development build's symbols.
    let executable: URL

    init(path: String) throws {
        guard path.hasPrefix("/"), let bundle = Bundle(url: URL(fileURLWithPath: path)),
              let identifier = bundle.bundleIdentifier, let executable = bundle.executableURL else {
            throw ControlActivationFailure("invalid_debug_app", "The debug app bundle path is invalid")
        }
        let result = try IOSLLDBProcess.run(
            executable: "/usr/bin/codesign",
            arguments: ["-d", "--entitlements", ":-", bundle.bundleURL.path], timeout: 5
        )
        guard result.status == 0,
              let entitlements = try PropertyListSerialization.propertyList(
                from: result.stdout, options: [], format: nil
              ) as? [String: Any],
              entitlements["get-task-allow"] as? Bool == true else {
            throw ControlActivationFailure("not_debuggable", "The debug app bundle lacks the get-task-allow entitlement")
        }
        self.identifier = identifier
        self.executable = executable
    }
}

struct IOSLLDBBoundDevice {
    /// CoreDevice identifier used to attach through LLDB.
    let identifier: String
    /// Original USBMux handle and serial required at dispatch.
    let usbIdentity: USBMuxDeviceIdentity
}

struct IOSLLDBDeviceBinding {
    private let discovery = CoreUSBMuxDeviceDiscovery()

    func resolveDevice(for target: InteractionTarget, bundleIdentifier: String) throws -> IOSLLDBBoundDevice {
        let devices = try discovery.connectedDevices().filter { $0.deviceIdentifier == target.deviceIdentifier }
        guard devices.count == 1, let usb = devices.first, let serial = usb.serialNumber, !serial.isEmpty else {
            throw ControlActivationFailure("usb_device_unavailable", "Could not uniquely identify the USB device running the target app")
        }
        let details = try query("details", device: serial)
        let hardware = details["hardwareProperties"] as? [String: Any]
        let connection = details["connectionProperties"] as? [String: Any]
        let properties = details["deviceProperties"] as? [String: Any]
        guard let identifier = details["identifier"] as? String, UUID(uuidString: identifier) != nil,
              let udid = hardware?["udid"] as? String, udid.caseInsensitiveCompare(serial) == .orderedSame,
              connection?["transportType"] as? String == "wired",
              connection?["pairingState"] as? String == "paired",
              properties?["developerModeStatus"] as? String == "enabled" else {
            throw ControlActivationFailure("debug_device_unavailable", "CoreDevice has no paired wired debug connection for the USB device")
        }
        let lock = try query("lockState", device: identifier)
        guard lock["passcodeRequired"] as? Bool != true, lock["unlockedSinceBoot"] as? Bool == true else {
            throw ControlActivationFailure("device_locked", "The target iPhone is locked")
        }
        let apps = try query("apps", device: identifier)["apps"] as? [[String: Any]] ?? []
        let installed = apps.filter { $0["bundleIdentifier"] as? String == bundleIdentifier }
        let processes = try query("processes", device: identifier)["runningProcesses"] as? [[String: Any]] ?? []
        guard let expectedPID = Int(target.processIdentifier), expectedPID > 0 else {
            throw ControlActivationFailure("invalid_pid", "The Runtime did not report a valid process identifier")
        }
        let matching = processes.filter { $0["processIdentifier"] as? Int == expectedPID }
        guard installed.count == 1, installed[0]["builtByDeveloper"] as? Bool == true,
              let appURL = fileURL(installed[0]["url"]),
              matching.count == 1, let executableURL = fileURL(matching[0]["executable"]),
              executableURL.deletingLastPathComponent().path == appURL.path else {
            throw ControlActivationFailure("process_mismatch", "CoreDevice could not verify that the PID belongs to the target development app")
        }
        return IOSLLDBBoundDevice(identifier: identifier, usbIdentity: usb)
    }

    func isConnected(_ device: IOSLLDBBoundDevice) -> Bool {
        (try? discovery.connectedDevices().contains(device.usbIdentity)) == true
    }

    private func fileURL(_ value: Any?) -> URL? {
        guard let string = value as? String, let url = URL(string: string), url.isFileURL else { return nil }
        return url.standardizedFileURL
    }

    private func query(_ kind: String, device: String) throws -> [String: Any] {
        let directory = try IOSLLDBProcess.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("device.json")
        let result = try IOSLLDBProcess.run(executable: "/usr/bin/xcrun", arguments: [
            "devicectl", "device", "info", kind, "--device", device, "--quiet", "--timeout", "10",
            "--json-output", output.path
        ], timeout: 12)
        guard result.status == 0 else {
            throw ControlActivationFailure("coredevice_failed", "CoreDevice query failed (\(kind))")
        }
        guard let response = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any],
              let data = response["result"] as? [String: Any] else {
            throw ControlActivationFailure("invalid_coredevice_result", "CoreDevice did not return valid device information")
        }
        return data
    }
}
