//
//  IOSLLDBDispatchGateTests.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/12/15.
//

@testable import AstrolabeIOSHost
import Foundation
import XCTest

final class IOSLLDBDispatchGateTests: XCTestCase {
    func testApprovedConnectionAllowsDispatch() throws {
        XCTAssertEqual(try dispatchProbe(isConnected: true), "sent")
    }

    func testDisconnectedDeviceIsStoppedBeforeDispatch() throws {
        XCTAssertEqual(try dispatchProbe(isConnected: false), "refused")
    }

    private func dispatchProbe(isConnected: Bool) throws -> String {
        let directory = try IOSLLDBProcess.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let child = #"""
        touch "$1/dispatch-check" || exit 1
        while [ ! -e "$1/dispatch-approved" ] && [ ! -e "$1/dispatch-refused" ]; do
          sleep 0.02
        done
        if [ -e "$1/dispatch-approved" ]; then
          printf sent
        else
          printf refused
        fi
        """#
        let result = try IOSLLDBProcess.run(
            executable: "/bin/sh", arguments: ["-c", child, "dispatch-probe", directory.path], timeout: 5,
            dispatchGate: IOSLLDBDispatchGate(directory: directory, verifyTarget: { isConnected })
        )
        XCTAssertEqual(result.status, 0)
        return String(decoding: result.stdout, as: UTF8.self)
    }
}
