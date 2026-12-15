//
//  IOSLLDBSimulatorBinding.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

import AstrolabeCLI
import Darwin
import Foundation

struct IOSLLDBSimulatorBinding {
    func resolveExecutable(pid: Int32, debugApp: IOSLLDBDebugApp) throws -> URL {
        guard let executable = runningExecutable(pid: pid),
              let installedBundle = Bundle(url: executable.deletingLastPathComponent()),
              installedBundle.bundleIdentifier == debugApp.identifier,
              installedBundle.executableURL?.resolvingSymlinksInPath() == executable,
              try isInstalledInBootedSimulator(installedBundle) else {
            throw ControlActivationFailure("process_mismatch", "Could not verify the PID belongs to the selected app in a booted iOS simulator")
        }
        guard matchesBuild(executable, debugApp.executable) else {
            throw ControlActivationFailure("debug_app_mismatch", "The installed simulator executable does not match the configured debug app")
        }
        return executable
    }

    func runningExecutable(pid: Int32) -> URL? {
        // The system header defines the maximum for proc_pidpath as four times MAXPATHLEN.
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let capacity = UInt32(buffer.count)
        guard proc_pidpath(pid, &buffer, capacity) > 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { bytes in
            bytes.baseAddress.flatMap { String(validatingUTF8: $0) }
        }
        guard let path, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    private func isInstalledInBootedSimulator(_ bundle: Bundle) throws -> Bool {
        guard let identifier = bundle.bundleIdentifier else { return false }
        let inventory = try IOSLLDBProcess.run(executable: "/usr/bin/xcrun", arguments: [
            "simctl", "list", "devices", "booted", "--json"
        ], timeout: 5)
        guard inventory.status == 0,
              let result = try? JSONDecoder().decode(SimulatorInventory.self, from: inventory.stdout) else {
            throw ControlActivationFailure("simulator_discovery_failed", "Could not discover booted iOS simulators")
        }
        let installedBundle = bundle.bundleURL.resolvingSymlinksInPath()
        return try result.devices.values.joined().filter { $0.state == "Booted" }.contains { simulator in
            let result = try IOSLLDBProcess.run(executable: "/usr/bin/xcrun", arguments: [
                "simctl", "get_app_container", simulator.udid.uuidString, identifier, "app"
            ], timeout: 5)
            let path = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
            return result.status == 0 && path.hasPrefix("/")
                && URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() == installedBundle
        }
    }

    private func matchesBuild(_ installed: URL, _ configured: URL) -> Bool {
        let files = FileManager.default
        guard files.contentsEqual(atPath: installed.path, andPath: configured.path) else { return false }
        // Xcode can put the app code in a sibling debug dylib and leave a launcher in the main executable.
        let installedLibrary = installed.appendingPathExtension("debug.dylib")
        let configuredLibrary = configured.appendingPathExtension("debug.dylib")
        if !files.fileExists(atPath: installedLibrary.path), !files.fileExists(atPath: configuredLibrary.path) {
            return true
        }
        return files.contentsEqual(atPath: installedLibrary.path, andPath: configuredLibrary.path)
    }
}

private struct SimulatorInventory: Decodable {
    struct Device: Decodable {
        /// CoreSimulator identifier of the device.
        let udid: UUID
        /// Current simulator lifecycle state.
        let state: String
    }

    /// Devices returned by simctl, grouped by installed simulator runtime.
    let devices: [String: [Device]]
}
