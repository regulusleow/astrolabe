//
//  IOSLLDBProcess.swift
//  astrolabe
//
//  Created by regulusleow on 2026/12/15.
//

import Foundation

enum IOSLLDBProcess {
    struct Result {
        /// Exit status of the local tool or its terminating signal.
        let status: Int32
        /// Standard output written by the local tool.
        let stdout: Data
    }

    static func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("astrolabe-lldb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    static func run(
        executable: String, arguments: [String], timeout: TimeInterval, cancelURL: URL? = nil
    ) throws -> Result {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stdoutURL = directory.appendingPathComponent("stdout")
        try Data().write(to: stdoutURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        defer { try? stdout.close() }

        let completed = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in completed.signal() }
        let interrupt = cancelURL.map { destination in
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            source.setEventHandler { try? Data().write(to: destination, options: .atomic) }
            return source
        }
        let previousSignal = interrupt == nil ? nil : signal(SIGINT, SIG_IGN)
        interrupt?.resume()
        defer {
            interrupt?.cancel()
            if interrupt != nil { signal(SIGINT, previousSignal) }
        }
        try process.run()
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            if let cancelURL { try? Data().write(to: cancelURL, options: .atomic) }
            if completed.wait(timeout: .now() + (cancelURL == nil ? 0 : 8)) == .timedOut {
                process.terminate()
                if completed.wait(timeout: .now() + 2) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = completed.wait(timeout: .now() + 2)
                }
            }
        }
        return Result(status: process.isRunning ? -1 : process.terminationStatus, stdout: try Data(contentsOf: stdoutURL))
    }
}
