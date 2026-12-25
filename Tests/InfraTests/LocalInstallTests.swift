import Foundation
import Testing
@testable import Core
@testable import Infra

/// Records what would have asked for administrator rights and runs it as the
/// current user, so the composed shell is exercised for real. Only ever given
/// scripts that touch a temporary directory.
private actor UnprivilegedEnvironment: TestEnvironment {
    private(set) var scripts: [String] = []
    private let executes: Bool

    init(executes: Bool) { self.executes = executes }

    func copyFile(from localURL: URL, toPath path: String) async throws {}

    func runCommand(_ command: String, arguments: [String]) async throws -> CommandResult {
        try await HostTestEnvironment().runCommand(command, arguments: arguments)
    }

    func runAsAdministrator(_ script: String) async throws -> CommandResult {
        scripts.append(script)
        guard executes else { return CommandResult(exitCode: 1, stdout: "", stderr: "User canceled.") }
        return try await runCommand("/bin/sh", arguments: ["-c", script])
    }
}

@Suite("Install testing on this Mac")
struct LocalInstallTests {

    private func repository(artifact: String) throws -> MunkiRepository {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "LocalInstallTests-\(UUID().uuidString)")
        let repository = MunkiRepository(rootURL: root)
        try FileManager.default.createDirectory(at: repository.pkgsURL, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: repository.pkgsURL.appending(path: artifact))
        return repository
    }

    private func record(_ pkginfo: Pkginfo) -> PkginfoRecord {
        PkginfoRecord(pkginfo: pkginfo, fileURL: URL(fileURLWithPath: "/tmp/\(pkginfo.name).plist"), format: .plist)
    }

    @Test("the plan names the package and the receipts it forgets")
    func planForPackage() throws {
        let repo = try repository(artifact: "Example.pkg")
        var pkginfo = Pkginfo(name: "Example")
        pkginfo.version = "1.2"
        pkginfo.installerItemLocation = "Example.pkg"
        pkginfo.uninstallMethod = "removepackages"
        pkginfo.receipts = [Receipt(packageid: "com.example.app")]

        let plan = try #require(FileTestingService().localInstallPlan(for: record(pkginfo), in: repo))
        #expect(plan.title == "Example 1.2")
        #expect(plan.installs.first?.contains("Example.pkg") == true)
        #expect(plan.removes == ["The receipt com.example.app (its files stay on disk)"])
        #expect(plan.message.contains("com.example.app"))
    }

    @Test("the plan lists the paths a disk image copies and removes")
    func planForCopyFromDmg() throws {
        let repo = try repository(artifact: "Example.dmg")
        var pkginfo = Pkginfo(name: "Example")
        pkginfo.installerItemLocation = "Example.dmg"
        pkginfo.itemsToCopy = [ItemToCopy(sourceItem: "Example.app")]
        pkginfo.uninstallMethod = "remove_copied_items"

        let plan = try #require(FileTestingService().localInstallPlan(for: record(pkginfo), in: repo))
        #expect(plan.installs == ["/Applications/Example.app"])
        #expect(plan.removes == ["/Applications/Example.app"])
    }

    @Test("nothing to install means nothing to confirm")
    func noPlan() throws {
        let repo = try repository(artifact: "Example.zip")
        var pkginfo = Pkginfo(name: "Example")
        #expect(FileTestingService().localInstallPlan(for: record(pkginfo), in: repo) == nil)
        for location in ["Example.zip", "missing.pkg", "../Example.pkg"] {
            pkginfo.installerItemLocation = location
            #expect(FileTestingService().localInstallPlan(for: record(pkginfo), in: repo) == nil)
        }
    }

    @Test("copied items are removed behind one prompt, odd names intact")
    func removesCopiedItems() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "LocalInstallTests-\(UUID().uuidString)")
        let names = ["It's here.app", "two $(words).app"]
        for name in names {
            try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
        }
        var pkginfo = Pkginfo(name: "Example")
        pkginfo.uninstallMethod = "remove_copied_items"
        pkginfo.itemsToCopy = names.map { ItemToCopy(sourceItem: $0, destinationPath: root.path) }
        let environment = UnprivilegedEnvironment(executes: true)

        let step = await FileTestingService().validateUninstall(record(pkginfo), environment: environment)

        #expect(step.severity == .success)
        #expect(await environment.scripts.count == 1)
        for name in names {
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: name).path))
        }
    }

    @Test("a cancelled administrator prompt fails the step")
    func cancelledPrompt() async {
        var pkginfo = Pkginfo(name: "Example")
        pkginfo.uninstallMethod = "removepackages"
        pkginfo.receipts = [Receipt(packageid: "com.example.a"), Receipt(packageid: "com.example.b")]
        let environment = UnprivilegedEnvironment(executes: false)

        let step = await FileTestingService().validateUninstall(record(pkginfo), environment: environment)

        #expect(step.severity == .error)
        #expect(await environment.scripts.count == 1)
    }

    @Test("an uninstall script runs through its shebang and keeps its exit code")
    func uninstallScript() async throws {
        let wrapper = FileTestingService.uninstallWrapper(for: "#!/bin/bash\necho \"it's $((1 + 1))\"\nexit 3\n")
        let result = try await HostTestEnvironment().runCommand("/bin/sh", arguments: ["-c", wrapper])
        #expect(result.exitCode == 3)
        #expect(result.stdout == "it's 2\n")
    }

    @Test("the administrator script is passed as an argument, never spliced into AppleScript")
    func administratorArguments() {
        let script = "echo \"$HOME\" && true"
        let arguments = HostTestEnvironment.administratorArguments(for: script)
        #expect(arguments.last == script)
        #expect(!arguments.dropLast().contains { $0.contains("echo") })
    }
}
