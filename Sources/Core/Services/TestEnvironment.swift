import Foundation

/// Where the Testing pane installs a Munki package. The only shipping
/// implementation is this Mac; the protocol keeps the install steps testable
/// without changing the machine that runs the tests.
public protocol TestEnvironment: Sendable {
    /// Place a copy of `localURL` at `path` for the installer to read.
    func copyFile(from localURL: URL, toPath path: String) async throws

    /// Run a command as the current user. `arguments` are passed verbatim.
    func runCommand(_ command: String, arguments: [String]) async throws -> CommandResult

    /// Run a `/bin/sh` script as administrator. macOS asks the user to
    /// authenticate; cancelling the prompt returns a failed result.
    func runAsAdministrator(_ script: String) async throws -> CommandResult
}

public struct CommandResult: Sendable, Hashable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public var success: Bool { exitCode == 0 }

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public struct TestEnvironmentError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
