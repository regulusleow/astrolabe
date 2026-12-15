//
//  IOSLLDBDebugApp.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

import AstrolabeCLI
import Foundation

struct IOSLLDBDebugApp {
    /// Bundle identifier from the explicitly selected development build.
    let identifier: String
    /// Local executable used by LLDB to load the development build's symbols.
    let executable: URL

    init(path: String, deviceKind: InteractionDeviceKind) throws {
        guard path.hasPrefix("/"), let bundle = Bundle(url: URL(fileURLWithPath: path)),
              let identifier = bundle.bundleIdentifier, let executable = bundle.executableURL else {
            throw ControlActivationFailure("invalid_debug_app", "The debug app bundle path is invalid")
        }
        switch deviceKind {
        case .physical:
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
        case .virtual:
            guard let platforms = bundle.object(forInfoDictionaryKey: "CFBundleSupportedPlatforms") as? [String],
                  platforms.contains("iPhoneSimulator") else {
                throw ControlActivationFailure("invalid_debug_app", "The configured simulator app must be built for iOS Simulator")
            }
        }
        self.identifier = identifier
        self.executable = executable
    }
}
