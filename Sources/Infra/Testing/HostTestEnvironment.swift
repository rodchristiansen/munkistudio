import Foundation
import Synchronization
import Core

/// `TestEnvironment` for this Mac. Installs change the machine, so the
/// Testing pane confirms each run first. Privileged steps go through the
/// standard macOS administrator prompt: `sudo` has no terminal to ask on
/// inside an app.
public struct HostTestEnvironment: TestEnvironment {
    public init() {}

    public func copyFile(from localURL: URL, toPath path: String) async throws {
        let target = URL(fileURLWithPath: path)
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
        try fm.copyItem(at: localURL, to: target)
    }

    public func runCommand(_ command: String, arguments: [String]) async throws -> CommandResult {
        try await Self.run(command: command, arguments: arguments)
    }

    public func runAsAdministrator(_ script: String) async throws -> CommandResult {
        try await Self.run(command: "/usr/bin/osascript", arguments: Self.administratorArguments(for: script))
    }

    /// The script travels as an argument to `on run`, so it is never spliced
    /// into AppleScript source.
    static func administratorArguments(for script: String) -> [String] {
        [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with administrator privileges without altering line endings",
            "-e", "end run",
            script,
        ]
    }

    static func run(command: String, arguments: [String]) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CommandResult, any Error>) in
            // Off the caller's thread: a long install must
            // not freeze the UI or park a cooperative-pool thread.
            DispatchQueue.global().async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: command)
                task.arguments = arguments
                let outPipe = Pipe()
                let errPipe = Pipe()
                task.standardInput = FileHandle.nullDevice
                task.standardOutput = outPipe
                task.standardError = errPipe
                do {
                    try task.run()
                } catch {
                    continuation.resume(throwing: TestEnvironmentError("Failed to run \(command): \(error.localizedDescription)"))
                    return
                }
                // Drain both pipes while the child runs. Reading only after
                // exit deadlocks once a child fills the pipe buffer.
                let errData = Mutex(Data())
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errData.withLock { $0 = data }
                    group.leave()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                task.waitUntilExit()
                continuation.resume(
                    returning: CommandResult(
                        exitCode: task.terminationStatus,
                        stdout: String(decoding: outData, as: UTF8.self),
                        stderr: String(decoding: errData.withLock { $0 }, as: UTF8.self)
                    )
                )
            }
        }
    }
}
