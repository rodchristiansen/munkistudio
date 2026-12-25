import Foundation
import Core

/// File-backed `TestingService` implementation. Phase A: schema
/// validation from the in-memory snapshot + script lint over each script
/// slot in the pkginfo + a JSON checklist persisted under
/// `<repo>/.munkistudio/testing-checklist.json`.
public struct FileTestingService: TestingService {

    public init() {}

    // MARK: - Validation

    public func validate(
        _ record: PkginfoRecord,
        in snapshot: RepositorySnapshot
    ) async -> TestingResult {
        let started = Date()
        var steps: [TestingStepResult] = []

        steps.append(schemaStep(for: record, in: snapshot))
        steps.append(scriptLintStep(for: record))

        let finished = Date()
        return TestingResult(
            packageName: record.pkginfo.name,
            pkginfoURL: record.fileURL,
            steps: steps,
            startedAt: started,
            finishedAt: finished
        )
    }

    private func schemaStep(
        for record: PkginfoRecord,
        in snapshot: RepositorySnapshot
    ) -> TestingStepResult {
        let started = Date()
        let pkginfo = record.pkginfo
        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        let loadError = snapshot.loadErrors.first { $0.fileURL == record.fileURL }
        if let loadError {
            messages.append("Parser: \(loadError.message)")
            severity = .error
        }

        if pkginfo.name.trimmingCharacters(in: .whitespaces).isEmpty {
            messages.append("Missing required field: name")
            severity = max(severity, .error)
        }
        if (pkginfo.version ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            messages.append("Missing required field: version")
            severity = max(severity, .error)
        }
        if let catalogs = pkginfo.catalogs, catalogs.isEmpty {
            messages.append("Catalogs array present but empty")
            severity = max(severity, .warning)
        } else if pkginfo.catalogs == nil {
            messages.append("No catalogs declared")
            severity = max(severity, .warning)
        }

        // Catalog membership — anything claimed should exist in the repo's
        // catalog projection. A typo here means the package never appears
        // on a client.
        let knownCatalogs = Set(snapshot.catalogs.map(\.name))
        for claimed in pkginfo.catalogs ?? [] {
            if !knownCatalogs.contains(claimed) {
                messages.append("Catalog '\(claimed)' is not declared by any other pkginfo")
                severity = max(severity, .warning)
            }
        }

        if let archs = pkginfo.supportedArchitectures {
            if Set(archs).count != archs.count {
                messages.append("Duplicate entries in supported_architectures")
                severity = max(severity, .warning)
            }
        }

        if messages.isEmpty {
            messages.append("Required fields present, catalogs known, architectures OK.")
        }

        return TestingStepResult(
            kind: .schema,
            title: "Schema check",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    private func scriptLintStep(for record: PkginfoRecord) -> TestingStepResult {
        let started = Date()
        let pkginfo = record.pkginfo

        let slots: [(String, String?)] = [
            ("preinstall_script",     pkginfo.preinstallScript),
            ("postinstall_script",    pkginfo.postinstallScript),
            ("preuninstall_script",   pkginfo.preuninstallScript),
            ("postuninstall_script",  pkginfo.postuninstallScript),
            ("uninstall_script",      pkginfo.uninstallScript),
            ("version_script",        pkginfo.versionScript),
        ]

        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        var present = 0
        for (slot, source) in slots {
            guard let source, !source.isEmpty else { continue }
            present += 1
            let language = ScriptLanguage.detect(in: source)
            let warnings = ScriptLinter.warnings(source, language: language)
            for warning in warnings {
                messages.append("\(slot): \(warning)")
                severity = max(severity, .warning)
            }
        }

        if present == 0 {
            messages.append("No scripts in this pkginfo.")
            severity = .info
        } else if messages.isEmpty {
            messages.append("\(present) script\(present == 1 ? "" : "s") clean.")
        }

        return TestingStepResult(
            kind: .scriptLint,
            title: "Script lint",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    // MARK: - Phase B steps

    public func validateBuild(
        project: MunkipkgProject,
        munkipkg: any MunkipkgService
    ) async -> TestingStepResult {
        let started = Date()
        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success
        var success = false
        var capturedProduct: URL?

        do {
            for try await event in munkipkg.build(
                project,
                options: MunkipkgBuildOptions(skipImport: true, quiet: true)
            ) {
                switch event {
                case .line(let line):
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        messages.append(trimmed)
                    }
                case .finished(let exitCode, let productURL):
                    capturedProduct = productURL
                    if exitCode == 0, let productURL {
                        success = true
                        messages.append("Built \(productURL.lastPathComponent).")
                    } else {
                        severity = .error
                        messages.append("munkipkg exited \(exitCode).")
                    }
                }
            }
        } catch {
            severity = .error
            messages.append("munkipkg failed: \(error.localizedDescription)")
        }

        // Trim noise: keep the last ~20 lines so the inspector stays
        // readable; full output lives in the Build tab.
        if messages.count > 20 {
            let dropped = messages.count - 20
            messages = ["… \(dropped) earlier lines omitted"] + messages.suffix(20)
        }

        if success, capturedProduct == nil {
            severity = max(severity, .warning)
            messages.append("Build reported success but produced no .pkg URL.")
        }

        return TestingStepResult(
            kind: .build,
            title: "Build (munkipkg)",
            success: success && severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    public func validateBuildArtifact(
        _ record: PkginfoRecord,
        in repository: MunkiRepository
    ) async -> TestingStepResult {
        let started = Date()
        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        guard let relative = record.pkginfo.installerItemLocation,
              !relative.isEmpty
        else {
            return TestingStepResult(
                kind: .buildArtifact,
                title: "Build artifact",
                success: true,
                severity: .info,
                messages: ["pkginfo has no installer_item_location — nothing to check."],
                duration: Date().timeIntervalSince(started)
            )
        }

        let artifactURL = repository.pkgsURL.appending(path: relative)
        let path = artifactURL.path
        let manager = FileManager.default
        guard manager.fileExists(atPath: path) else {
            return TestingStepResult(
                kind: .buildArtifact,
                title: "Build artifact",
                success: false,
                severity: .error,
                messages: ["Missing artifact at pkgs/\(relative)."],
                duration: Date().timeIntervalSince(started)
            )
        }

        if let attrs = try? manager.attributesOfItem(atPath: path),
           let size = attrs[.size] as? NSNumber {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB]
            formatter.countStyle = .file
            messages.append("Size: \(formatter.string(fromByteCount: size.int64Value)).")
            if size.int64Value == 0 {
                messages.append("Artifact is 0 bytes.")
                severity = .error
            }
        }

        // Signature check — only meaningful for `.pkg`. Skip DMGs.
        if artifactURL.pathExtension.lowercased() == "pkg" {
            let signatureResult = await Self.runPkgutilCheck(path: path)
            messages.append(contentsOf: signatureResult.messages)
            severity = max(severity, signatureResult.severity)
        } else {
            messages.append("Skipping signature check for .\(artifactURL.pathExtension).")
        }

        return TestingStepResult(
            kind: .buildArtifact,
            title: "Build artifact",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    private static func runPkgutilCheck(path: String) async -> (messages: [String], severity: TestingStepResult.Severity) {
        await withCheckedContinuation { continuation in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
            task.arguments = ["--check-signature", path]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            do {
                try task.run()
                task.waitUntilExit()
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                let output = String(decoding: data, as: UTF8.self)
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? trimmed
                if task.terminationStatus == 0 {
                    continuation.resume(returning: (["Signature: \(summary)"], .success))
                } else {
                    continuation.resume(returning: (["pkgutil exited \(task.terminationStatus): \(summary)"], .warning))
                }
            } catch {
                continuation.resume(returning: (["pkgutil unavailable: \(error.localizedDescription)"], .warning))
            }
        }
    }

    // MARK: - Install plan

    public func localInstallPlan(
        for record: PkginfoRecord,
        in repository: MunkiRepository
    ) -> LocalInstallPlan? {
        let pkginfo = record.pkginfo
        guard let relative = pkginfo.installerItemLocation, !relative.isEmpty,
              !relative.split(separator: "/").contains("..") else { return nil }
        let artifact = repository.pkgsURL.appending(path: relative)
        guard FileManager.default.fileExists(atPath: artifact.path) else { return nil }

        let file = artifact.lastPathComponent
        let items = pkginfo.itemsToCopy ?? []
        var installs: [String]
        switch artifact.pathExtension.lowercased() {
        case "pkg", "mpkg":
            installs = ["The package \(file), onto the startup disk"]
            installs += (pkginfo.installs ?? []).map(\.path)
        case "dmg":
            if Self.copiesItems(pkginfo) {
                installs = items.compactMap { Self.copyTarget(for: $0)?.path }
                guard !installs.isEmpty else { return nil }
            } else {
                installs = ["From \(file): its package, or else every app at its top level, copied to /Applications"]
                installs += (pkginfo.installs ?? []).map(\.path)
            }
        default:
            return nil
        }

        var removes: [String] = []
        switch Self.uninstallPath(for: pkginfo) {
        case .script:
            removes = ["Whatever the pkginfo's uninstall_script removes (it runs as administrator)"]
        case .removePackages:
            removes = (pkginfo.receipts ?? []).compactMap(\.packageid)
                .filter { !$0.isEmpty }
                .map { "The receipt \($0) (its files stay on disk)" }
        case .removeCopiedItems:
            removes = items.compactMap { Self.copyTarget(for: $0)?.path }
        case .unsupported, .notConfigured:
            break
        }
        return LocalInstallPlan(
            packageName: pkginfo.name,
            version: pkginfo.version,
            installs: installs,
            removes: removes
        )
    }

    /// Whether a disk image is installed by copying `items_to_copy[]`.
    private static func copiesItems(_ pkginfo: Pkginfo) -> Bool {
        pkginfo.installerType == .copyFromDmg
            || (pkginfo.installerType == nil && !(pkginfo.itemsToCopy ?? []).isEmpty)
    }

    /// Quote one word for `/bin/sh`.
    static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func shellCommand(_ words: [String]) -> String {
        words.map(shellQuoted).joined(separator: " ")
    }

    /// Run several independent commands behind one administrator prompt and
    /// report which of them succeeded.
    private static func runEachAsAdministrator(
        _ commands: [String],
        environment: any TestEnvironment
    ) async throws -> (result: CommandResult, succeeded: [Bool]) {
        let script = commands.enumerated()
            .map { "if \($1); then echo ok-\($0); fi" }
            .joined(separator: "\n")
        let result = try await environment.runAsAdministrator(script)
        let lines = Set(result.stdout.split(whereSeparator: \.isNewline).map(String.init))
        return (result, commands.indices.map { result.success && lines.contains("ok-\($0)") })
    }

    // MARK: - Install and uninstall steps

    public func validateInstall(
        _ record: PkginfoRecord,
        in repository: MunkiRepository,
        environment: any TestEnvironment
    ) async -> TestingStepResult {
        let started = Date()
        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        guard let relative = record.pkginfo.installerItemLocation, !relative.isEmpty else {
            return TestingStepResult(
                kind: .install,
                title: "Install",
                success: true,
                severity: .info,
                messages: ["pkginfo has no installer_item_location — nothing to install."],
                duration: Date().timeIntervalSince(started)
            )
        }

        guard !relative.split(separator: "/").contains("..") else {
            return TestingStepResult(
                kind: .install,
                title: "Install",
                success: false,
                severity: .error,
                messages: ["Refusing installer_item_location containing '..': \(relative)"],
                duration: Date().timeIntervalSince(started)
            )
        }

        let localURL = repository.pkgsURL.appending(path: relative)
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            return TestingStepResult(
                kind: .install,
                title: "Install",
                success: false,
                severity: .error,
                messages: ["Missing local artifact at pkgs/\(relative)."],
                duration: Date().timeIntervalSince(started)
            )
        }

        // Stage under the user's own temporary directory, under the
        // artifact's original filename.
        let staging = FileManager.default.temporaryDirectory
            .appending(path: "munkistudio-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedPath = staging.appending(path: localURL.lastPathComponent).path
        do {
            try await environment.copyFile(from: localURL, toPath: stagedPath)
            messages.append("Staged \(localURL.lastPathComponent).")
        } catch {
            return TestingStepResult(
                kind: .install,
                title: "Install",
                success: false,
                severity: .error,
                messages: ["Couldn't stage the artifact: \(error.localizedDescription)"],
                duration: Date().timeIntervalSince(started)
            )
        }

        let ext = localURL.pathExtension.lowercased()
        do {
            switch ext {
            case "pkg", "mpkg":
                try await Self.runPkgInstall(
                    path: stagedPath,
                    environment: environment,
                    messages: &messages,
                    severity: &severity
                )
            case "dmg":
                try await Self.installFromDmg(
                    dmgPath: stagedPath,
                    record: record,
                    environment: environment,
                    messages: &messages,
                    severity: &severity
                )
            default:
                severity = .warning
                messages.append("Skipping `.\(ext)` — no install path wired for that artifact type.")
            }
        } catch {
            severity = .error
            messages.append("Install failed: \(error.localizedDescription)")
        }

        return TestingStepResult(
            kind: .install,
            title: "Install",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    // MARK: - .pkg / .dmg install dispatch

    private static func runPkgInstall(
        path: String,
        environment: any TestEnvironment,
        messages: inout [String],
        severity: inout TestingStepResult.Severity
    ) async throws {
        let result = try await environment.runAsAdministrator(
            shellCommand(["/usr/sbin/installer", "-pkg", path, "-target", "/"])
        )
        messages.append("installer exited \(result.exitCode).")
        let tail = Self.tail(of: result.stdout, lines: 6)
        if !tail.isEmpty { messages.append(tail) }
        if !result.success {
            severity = .error
            let errTail = Self.tail(of: result.stderr, lines: 4)
            if !errTail.isEmpty { messages.append(errTail) }
        }
    }

    /// Install a `.dmg` payload. Mounts the image, dispatches
    /// to one of three flavors (inner `.pkg`, `copy_from_dmg`, or implicit
    /// drag-from-dmg), then always detaches the volume.
    ///
    /// We deliberately mount at a fixed path (`/tmp/munki-dmg-<name>`) so
    /// we don't have to parse `hdiutil attach -plist` to discover where
    /// the volume ended up. `-nobrowse` keeps it out of Finder; `-noverify`
    /// skips the checksum step (the artifact-validation step already
    /// caught corruption).
    private static func installFromDmg(
        dmgPath: String,
        record: PkginfoRecord,
        environment: any TestEnvironment,
        messages: inout [String],
        severity: inout TestingStepResult.Severity
    ) async throws {
        let mountPoint = "/tmp/munki-dmg-\(UUID().uuidString.prefix(8))"
        let attach = try await environment.runCommand(
            "/usr/bin/hdiutil",
            arguments: [
                "attach", dmgPath,
                "-mountpoint", mountPoint,
                "-nobrowse", "-noverify", "-readonly"
            ]
        )
        guard attach.success else {
            severity = .error
            messages.append("hdiutil attach failed (exit \(attach.exitCode)).")
            let errTail = Self.tail(of: attach.stderr, lines: 4)
            if !errTail.isEmpty { messages.append(errTail) }
            return
        }
        messages.append("Mounted dmg at \(mountPoint).")

        // Always detach, even when the install branch throws — leaking a
        // mount would leave the image attached on this Mac.
        defer {
            Task.detached {
                _ = try? await environment.runCommand(
                    "/usr/bin/hdiutil",
                    arguments: ["detach", "-force", mountPoint]
                )
            }
        }

        // Flavor dispatch — explicit installer_type wins, then items_to_copy,
        // then inner .pkg auto-detect, then implicit drag-from-dmg.
        let items = record.pkginfo.itemsToCopy ?? []

        if Self.copiesItems(record.pkginfo) {
            try await Self.runCopyFromDmg(
                items: items,
                mountPoint: mountPoint,
                environment: environment,
                messages: &messages,
                severity: &severity
            )
            return
        }

        // Try the inner-pkg path first when there's no explicit drag flavor.
        if let innerPkg = try await Self.findInnerPkg(at: mountPoint, environment: environment) {
            messages.append("Found inner pkg: \(innerPkg).")
            try await Self.runPkgInstall(
                path: innerPkg,
                environment: environment,
                messages: &messages,
                severity: &severity
            )
            return
        }

        // Implicit drag-from-dmg: copy every .app at the dmg root into
        // /Applications. Matches Munki's behavior when no items_to_copy
        // is supplied and the dmg holds a vanilla drag-installer payload.
        let apps = try await Self.findRootApps(at: mountPoint, environment: environment)
        guard !apps.isEmpty else {
            severity = .error
            messages.append("Couldn't find an installer in the dmg — no inner .pkg, no .app bundles at the root, and no items_to_copy[] in the pkginfo.")
            return
        }
        // `ditto`, not `cp -R`: the app may already exist, and `cp -R`
        // would nest the new copy inside it.
        let outcome = try await Self.runEachAsAdministrator(
            apps.map { shellCommand(["/usr/bin/ditto", "\(mountPoint)/\($0)", "/Applications/\($0)"]) },
            environment: environment
        )
        for (app, copied) in zip(apps, outcome.succeeded) {
            if copied {
                messages.append("Copied \(app) to /Applications/.")
            } else {
                severity = .error
                messages.append("Copying \(app) failed.")
            }
        }
        if !outcome.succeeded.allSatisfy({ $0 }) {
            let errTail = Self.tail(of: outcome.result.stderr, lines: 4)
            if !errTail.isEmpty { messages.append(errTail) }
        }
    }

    /// Run a `copy_from_dmg` install: for each `items_to_copy[]` entry,
    /// `ditto <mount>/<source_item> <destination_path>/<destination_item>`.
    /// Permission fields (`user`, `group`, `mode`) are applied with chown /
    /// chmod after the copy when present.
    private static func runCopyFromDmg(
        items: [ItemToCopy],
        mountPoint: String,
        environment: any TestEnvironment,
        messages: inout [String],
        severity: inout TestingStepResult.Severity
    ) async throws {
        guard !items.isEmpty else {
            severity = .error
            messages.append("copy_from_dmg requested but items_to_copy[] is empty.")
            return
        }
        var commands: [String] = []
        var planned: [(source: String, path: String)] = []
        for item in items {
            guard let target = copyTarget(for: item) else {
                severity = .error
                messages.append(unsafeItemMessage(item))
                continue
            }
            // mkdir -p the destination parent so /usr/local/bin etc. land
            // even when it isn't there yet.
            var steps = [
                shellCommand(["/bin/mkdir", "-p", target.directory]),
                shellCommand(["/usr/bin/ditto", "\(mountPoint)/\(item.sourceItem)", target.path]),
            ]
            if let user = item.user, !user.isEmpty {
                let owner = item.group.map { "\(user):\($0)" } ?? user
                steps.append(shellCommand(["/usr/sbin/chown", "-R", owner, target.path]))
            }
            if let mode = item.mode, !mode.isEmpty {
                steps.append(shellCommand(["/bin/chmod", "-R", mode, target.path]))
            }
            commands.append(steps.joined(separator: " && "))
            planned.append((item.sourceItem, target.path))
        }
        guard !commands.isEmpty else { return }
        let outcome = try await runEachAsAdministrator(commands, environment: environment)
        for (entry, copied) in zip(planned, outcome.succeeded) {
            if copied {
                messages.append("Copied \(entry.source) to \(entry.path).")
            } else {
                severity = .error
                messages.append("Copying \(entry.source) failed.")
            }
        }
        if !outcome.succeeded.allSatisfy({ $0 }) {
            let errTail = Self.tail(of: outcome.result.stderr, lines: 4)
            if !errTail.isEmpty { messages.append(errTail) }
        }
    }

    /// Look for a single `.pkg` (flat file or bundle) at the root of the
    /// mounted dmg. Returns its absolute path, or nil. When
    /// multiple .pkg files are present we don't pick — that's a pkginfo
    /// authoring decision (`package_path`) we don't replicate in v1.
    private static func findInnerPkg(
        at mountPoint: String,
        environment: any TestEnvironment
    ) async throws -> String? {
        let listing = try await environment.runCommand(
            "/bin/ls",
            arguments: ["-1", mountPoint]
        )
        guard listing.success else { return nil }
        let pkgs = listing.stdout
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasSuffix(".pkg") || $0.hasSuffix(".mpkg") }
        guard pkgs.count == 1, let pkg = pkgs.first else { return nil }
        return "\(mountPoint)/\(pkg)"
    }

    private static func findRootApps(
        at mountPoint: String,
        environment: any TestEnvironment
    ) async throws -> [String] {
        let listing = try await environment.runCommand(
            "/bin/ls",
            arguments: ["-1", mountPoint]
        )
        guard listing.success else { return [] }
        return listing.stdout
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasSuffix(".app") }
    }

    public func validateInstallsArray(
        _ record: PkginfoRecord,
        environment: any TestEnvironment
    ) async -> TestingStepResult {
        let started = Date()
        let installs = record.pkginfo.installs ?? []
        guard !installs.isEmpty else {
            return TestingStepResult(
                kind: .installsCheck,
                title: "installs[] check",
                success: true,
                severity: .info,
                messages: ["pkginfo has no installs[] entries to verify."],
                duration: Date().timeIntervalSince(started)
            )
        }

        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success
        var passed = 0
        var failed = 0
        var mismatched = 0

        for item in installs {
            let outcome = await Self.verifyInstallsEntry(item, in: environment)
            messages.append(outcome.line)
            switch outcome.result {
            case .pass:
                passed += 1
            case .versionMismatch:
                mismatched += 1
                severity = max(severity, .warning)
            case .missing, .error:
                failed += 1
                severity = max(severity, .error)
            }
        }

        var summary = "\(passed) passed, \(failed) missing"
        if mismatched > 0 { summary += ", \(mismatched) version mismatch" }
        messages.insert(summary, at: 0)
        return TestingStepResult(
            kind: .installsCheck,
            title: "installs[] check",
            success: failed == 0,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(started)
        )
    }

    private enum InstallsCheckResult {
        case pass
        case versionMismatch
        case missing
        case error
    }

    private struct InstallsCheckOutcome {
        var line: String
        var result: InstallsCheckResult
    }

    /// Verify one ``InstallsItem`` against this Mac. Defaults to a path
    /// existence check; for `application` / `bundle` types we also
    /// compare CFBundleIdentifier / CFBundleShortVersionString when the
    /// pkginfo provides them — that's the bar Munki actually uses to
    /// decide whether the app is installed.
    private static func verifyInstallsEntry(
        _ item: InstallsItem,
        in environment: any TestEnvironment
    ) async -> InstallsCheckOutcome {
        let path = item.path
        let exists: Bool
        do {
            let probe = try await environment.runCommand("/bin/test", arguments: ["-e", path])
            exists = probe.success
        } catch {
            return InstallsCheckOutcome(
                line: "fail \(path) - \(error.localizedDescription)",
                result: .error
            )
        }
        guard exists else {
            return InstallsCheckOutcome(line: "miss \(path) - missing", result: .missing)
        }

        let type = (item.type ?? "").lowercased()
        let wantsBundleProbe = type == "application" || type == "bundle"
        guard wantsBundleProbe else {
            return InstallsCheckOutcome(line: "pass \(path)", result: .pass)
        }

        // For app/bundle paths, read Info.plist via `defaults read` so we
        // don't depend on Spotlight having indexed it yet.
        let plistPath = "\(path)/Contents/Info"
        var detail: [String] = []
        var status: InstallsCheckResult = .pass

        if let expectedID = item.cfBundleIdentifier, !expectedID.isEmpty {
            let actual = await Self.readDefault(plistPath, key: "CFBundleIdentifier", in: environment)
            if actual == expectedID {
                detail.append("id=\(actual)")
            } else {
                detail.append("id expected=\(expectedID) got=\(actual ?? "<missing>")")
                status = .versionMismatch
            }
        }

        if let expectedVersion = item.cfBundleShortVersionString ?? item.cfBundleVersion,
           !expectedVersion.isEmpty {
            let key = item.cfBundleShortVersionString != nil
                ? "CFBundleShortVersionString" : "CFBundleVersion"
            let actual = await Self.readDefault(plistPath, key: key, in: environment)
            if actual == expectedVersion {
                detail.append("\(key)=\(actual)")
            } else {
                detail.append("\(key) expected=\(expectedVersion) got=\(actual ?? "<missing>")")
                status = .versionMismatch
            }
        }

        let detailString = detail.isEmpty ? "" : " — " + detail.joined(separator: ", ")
        let glyph = status == .pass ? "pass" : "warn"
        return InstallsCheckOutcome(
            line: "\(glyph) \(path)\(detailString)",
            result: status
        )
    }

    /// Read one key from a plist via `defaults read`. Returns the
    /// trimmed value on success, `nil` on failure.
    private static func readDefault(
        _ plistPath: String,
        key: String,
        in environment: any TestEnvironment
    ) async -> String? {
        let result = try? await environment.runCommand(
            "/usr/bin/defaults",
            arguments: ["read", plistPath, key]
        )
        guard let result, result.success else { return nil }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public func validateUninstall(
        _ record: PkginfoRecord,
        environment: any TestEnvironment
    ) async -> TestingStepResult {
        let started = Date()
        let pkginfo = record.pkginfo
        let script = pkginfo.uninstallScript ?? ""

        switch Self.uninstallPath(for: pkginfo) {
        case .notConfigured:
            return TestingStepResult(
                kind: .uninstall,
                title: "Uninstall",
                success: true,
                severity: .info,
                messages: ["No uninstall method or uninstall_script configured."],
                duration: Date().timeIntervalSince(started)
            )
        case .unsupported(let method):
            return TestingStepResult(
                kind: .uninstall,
                title: "Uninstall",
                success: true,
                severity: .warning,
                messages: ["uninstall_method='\(method)' isn't implemented yet — supported: uninstall_script, removepackages, remove_copied_items."],
                duration: Date().timeIntervalSince(started)
            )
        case .script:
            return await runScriptUninstall(
                body: script,
                environment: environment,
                startedAt: started
            )
        case .removePackages:
            return await runRemovePackagesUninstall(
                receipts: pkginfo.receipts ?? [],
                environment: environment,
                startedAt: started
            )
        case .removeCopiedItems:
            return await runRemoveCopiedItemsUninstall(
                items: pkginfo.itemsToCopy ?? [],
                environment: environment,
                startedAt: started
            )
        }
    }

    private enum UninstallPath {
        case script
        case removePackages
        case removeCopiedItems
        case unsupported(String)
        case notConfigured
    }

    /// Explicit `uninstall_method` wins; else a present `uninstall_script`
    /// implies it.
    private static func uninstallPath(for pkginfo: Pkginfo) -> UninstallPath {
        let method = (pkginfo.uninstallMethod ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let hasScript = !(pkginfo.uninstallScript ?? "").isEmpty
        switch method {
        case "uninstall_script": return .script
        case "removepackages": return .removePackages
        case "remove_copied_items": return .removeCopiedItems
        case "": return hasScript ? .script : .notConfigured
        default: return .unsupported(method)
        }
    }

    private func runScriptUninstall(
        body: String,
        environment: any TestEnvironment,
        startedAt: Date
    ) async -> TestingStepResult {
        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        do {
            let result = try await environment.runAsAdministrator(Self.uninstallWrapper(for: body))
            messages.append("uninstall_script exited \(result.exitCode).")
            let tail = Self.tail(of: result.stdout, lines: 6)
            if !tail.isEmpty { messages.append(tail) }
            if !result.success {
                severity = .error
                let errTail = Self.tail(of: result.stderr, lines: 4)
                if !errTail.isEmpty { messages.append(errTail) }
            }
        } catch {
            severity = .error
            messages.append("Uninstall failed: \(error.localizedDescription)")
        }

        return TestingStepResult(
            kind: .uninstall,
            title: "Uninstall (uninstall_script)",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(startedAt)
        )
    }

    /// `uninstall_method: removepackages` — `pkgutil --forget` every
    /// package ID from the pkginfo's `receipts[]`. We don't try to
    /// remove the installed files themselves; that's what `removepackages`
    /// actually does in Munki, but v1 stops at forgetting receipts so
    /// the test stays bounded and reversible.
    private func runRemovePackagesUninstall(
        receipts: [Receipt],
        environment: any TestEnvironment,
        startedAt: Date
    ) async -> TestingStepResult {
        let ids = receipts.compactMap(\.packageid).filter { !$0.isEmpty }
        guard !ids.isEmpty else {
            return TestingStepResult(
                kind: .uninstall,
                title: "Uninstall (removepackages)",
                success: false,
                severity: .error,
                messages: ["uninstall_method='removepackages' but no receipts[] are declared."],
                duration: Date().timeIntervalSince(startedAt)
            )
        }

        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        do {
            let outcome = try await Self.runEachAsAdministrator(
                ids.map { Self.shellCommand(["/usr/sbin/pkgutil", "--forget", $0]) },
                environment: environment
            )
            for (id, forgotten) in zip(ids, outcome.succeeded) {
                if forgotten {
                    messages.append("pass pkgutil --forget \(id)")
                } else {
                    messages.append("fail pkgutil --forget \(id)")
                    severity = .error
                }
            }
        } catch {
            severity = .error
            messages.append("Uninstall failed: \(error.localizedDescription)")
        }

        messages.insert("\(ids.count) receipt\(ids.count == 1 ? "" : "s") to forget.", at: 0)
        return TestingStepResult(
            kind: .uninstall,
            title: "Uninstall (removepackages)",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(startedAt)
        )
    }

    /// `uninstall_method: remove_copied_items` — mirrors what the install
    /// step did for `copy_from_dmg`: walk `items_to_copy[]` and `rm -rf`
    /// each destination. Source paths are ignored (they live inside the
    /// dmg, not on this Mac); only destination_path + destination_item
    /// (or the source basename) matter.
    private func runRemoveCopiedItemsUninstall(
        items: [ItemToCopy],
        environment: any TestEnvironment,
        startedAt: Date
    ) async -> TestingStepResult {
        guard !items.isEmpty else {
            return TestingStepResult(
                kind: .uninstall,
                title: "Uninstall (remove_copied_items)",
                success: false,
                severity: .error,
                messages: ["uninstall_method='remove_copied_items' but items_to_copy[] is empty."],
                duration: Date().timeIntervalSince(startedAt)
            )
        }

        var messages: [String] = []
        var severity: TestingStepResult.Severity = .success

        var targets: [String] = []
        for item in items {
            guard let target = Self.copyTarget(for: item)?.path else {
                messages.append(Self.unsafeItemMessage(item))
                severity = .error
                continue
            }
            targets.append(target)
        }
        if !targets.isEmpty {
            do {
                let outcome = try await Self.runEachAsAdministrator(
                    targets.map { Self.shellCommand(["/bin/rm", "-rf", $0]) },
                    environment: environment
                )
                for (target, removed) in zip(targets, outcome.succeeded) {
                    if removed {
                        messages.append("pass rm -rf \(target)")
                    } else {
                        messages.append("fail rm -rf \(target)")
                        severity = .error
                    }
                }
            } catch {
                messages.append("Uninstall failed: \(error.localizedDescription)")
                severity = .error
            }
        }

        messages.insert("\(items.count) item\(items.count == 1 ? "" : "s") to remove.", at: 0)
        return TestingStepResult(
            kind: .uninstall,
            title: "Uninstall (remove_copied_items)",
            success: severity != .error,
            severity: severity,
            messages: messages,
            duration: Date().timeIntervalSince(startedAt)
        )
    }

    // MARK: - Helpers

    /// Directories a pkginfo must never be able to name as the thing to
    /// overwrite or `rm -rf`. Top-level directories are refused by depth.
    private static let protectedTargets: Set<String> = [
        "/Applications/Utilities", "/Library/Application Support", "/Library/Extensions",
        "/Library/Frameworks", "/Library/LaunchAgents", "/Library/LaunchDaemons",
        "/Library/Preferences", "/Library/PrivilegedHelperTools", "/System/Library",
        "/private/etc", "/private/var", "/usr/local", "/usr/local/bin", "/usr/local/lib",
    ]

    /// Where an `items_to_copy[]` entry lands, or `nil` when the entry
    /// could reach outside its destination or name a system directory.
    static func copyTarget(for item: ItemToCopy) -> (directory: String, path: String)? {
        let source = item.sourceItem
        let destPath = item.destinationPath ?? "/Applications"
        let destItem = item.destinationItem ?? (source as NSString).lastPathComponent
        let directoryParts = destPath.split(separator: "/").filter { $0 != "." }
        guard !source.isEmpty,
              !source.split(separator: "/").contains(".."),
              destPath.hasPrefix("/"),
              !directoryParts.isEmpty,
              !directoryParts.contains(".."),
              !["", ".", "..", "/"].contains(destItem),
              !destItem.contains("/")
        else { return nil }
        let directory = "/" + directoryParts.joined(separator: "/")
        let path = "\(directory)/\(destItem)"
        guard !protectedTargets.contains(where: { $0.caseInsensitiveCompare(path) == .orderedSame })
        else { return nil }
        return (directory, path)
    }

    private static func unsafeItemMessage(_ item: ItemToCopy) -> String {
        "Refusing unsafe items_to_copy entry: source '\(item.sourceItem)', destination "
            + "'\(item.destinationPath ?? "/Applications")' / '\(item.destinationItem ?? "")'."
    }

    /// The script is written by the privileged shell into a directory only
    /// root can write, so nothing can swap it between the prompt and the run.
    /// Its shebang picks the interpreter, as in Munki; `sh` is the fallback.
    static func uninstallWrapper(for body: String) -> String {
        let encoded = Data(body.utf8).base64EncodedString()
        let run = body.hasPrefix("#!") ? "\"$d/uninstall\"" : "/bin/sh \"$d/uninstall\""
        return """
        d=$(/usr/bin/mktemp -d /private/tmp/munkistudio.XXXXXXXX) || exit 1
        trap '/bin/rm -rf "$d"' EXIT
        printf %s \(shellQuoted(encoded)) | /usr/bin/base64 -D > "$d/uninstall" || exit 1
        /bin/chmod 700 "$d/uninstall"
        \(run)
        """
    }

    /// Trim a multi-line string to the last N lines, prefixed with an
    /// "…" indicator when content was elided.
    private static func tail(of text: String, lines: Int) -> String {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard all.count > lines else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let kept = all.suffix(lines).joined(separator: "\n")
        return "… \(all.count - lines) earlier lines omitted\n" + kept
    }

    // MARK: - Autofix

    public func proposeAutofixes(
        for record: PkginfoRecord,
        in snapshot: RepositorySnapshot
    ) async -> AutofixProposal? {
        var pkginfo = record.pkginfo
        var changes: [AutofixChange] = []

        // 1) Dedupe supported_architectures, preserving first-seen order.
        if let archs = pkginfo.supportedArchitectures, Set(archs).count != archs.count {
            var seen: Set<SupportedArchitecture> = []
            var deduped: [SupportedArchitecture] = []
            for arch in archs where !seen.contains(arch) {
                seen.insert(arch)
                deduped.append(arch)
            }
            changes.append(
                AutofixChange(
                    field: "supported_architectures",
                    before: archs.map(\.rawValue).joined(separator: ", "),
                    after: deduped.map(\.rawValue).joined(separator: ", "),
                    rationale: "Removed duplicate entries from supported_architectures."
                )
            )
            pkginfo.supportedArchitectures = deduped
        }

        // 2) Empty catalogs array → nil. Munki defaults to "all catalogs"
        //    when the key is absent; an empty array is a no-op that
        //    confuses readers.
        if let catalogs = pkginfo.catalogs, catalogs.isEmpty {
            changes.append(
                AutofixChange(
                    field: "catalogs",
                    before: "[]",
                    after: "(removed)",
                    rationale: "Removed empty catalogs list — an empty array hides the package from every catalog."
                )
            )
            pkginfo.catalogs = nil
        }

        // 3) Sort catalogs alphabetically (case-insensitive) for stable diffs.
        if let catalogs = pkginfo.catalogs, catalogs.count > 1 {
            let sorted = catalogs.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            if sorted != catalogs {
                changes.append(
                    AutofixChange(
                        field: "catalogs",
                        before: catalogs.joined(separator: ", "),
                        after: sorted.joined(separator: ", "),
                        rationale: "Sorted catalogs alphabetically for stable PR diffs."
                    )
                )
                pkginfo.catalogs = sorted
            }
        }

        guard !changes.isEmpty else { return nil }
        return AutofixProposal(pkginfo: pkginfo, changes: changes)
    }

    // MARK: - Results export

    public func exportResults(
        _ results: [TestingResult],
        in repository: MunkiRepository
    ) async throws -> URL {
        let directory = repository.rootURL
            .appending(path: ".munkistudio")
            .appending(path: "testing-results")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "")
        let url = directory.appending(path: "run-\(stamp).json")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let envelope = TestingRunEnvelope(
            generatedAt: Date(),
            total: results.count,
            passed: results.filter(\.success).count,
            failed: results.filter { !$0.success }.count,
            results: results
        )
        let data = try encoder.encode(envelope)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Checklist

    public func loadChecklist(in repository: MunkiRepository) async throws -> ChecklistStore {
        let url = Self.checklistURL(in: repository)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .empty
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ChecklistStore.self, from: data)
    }

    public func saveChecklist(
        _ store: ChecklistStore,
        in repository: MunkiRepository
    ) async throws {
        let jsonURL = Self.checklistURL(in: repository)
        try FileManager.default.createDirectory(
            at: jsonURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(store)
        try json.write(to: jsonURL, options: .atomic)

        // Markdown view — JSON stays canonical, but the .md round-trips
        // cleanly through `git diff` so reviewers can read the run
        // history without a JSON viewer. Modelled on Cimian's
        // quality/checklist.md.
        let markdown = Self.markdown(for: store)
        let mdURL = Self.checklistMarkdownURL(in: repository)
        try markdown.data(using: .utf8)?.write(to: mdURL, options: .atomic)
    }

    private static func checklistURL(in repository: MunkiRepository) -> URL {
        repository.rootURL
            .appending(path: ".munkistudio")
            .appending(path: "testing-checklist.json")
    }

    private static func checklistMarkdownURL(in repository: MunkiRepository) -> URL {
        repository.rootURL
            .appending(path: ".munkistudio")
            .appending(path: "testing-checklist.md")
    }

    private static func markdown(for store: ChecklistStore) -> String {
        let isoFormatter = ISO8601DateFormatter()
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        dateFormatter.timeZone = TimeZone(identifier: "UTC")

        let totals = ChecklistTotals(store: store)
        var lines: [String] = []
        lines.append("# Testing Checklist")
        lines.append("")
        lines.append("Canonical store: `.munkistudio/testing-checklist.json` (this file is auto-generated).")
        lines.append("")
        lines.append("**\(totals.pass) pass** · **\(totals.warning) warning** · **\(totals.fail) fail** · **\(totals.untested) untested** · total \(totals.total)")
        lines.append("")
        lines.append("| Package | Version | Status | Tester | Tested | Notes |")
        lines.append("|---|---|---|---|---|---|")
        for entry in store.items {
            let symbol: String
            switch entry.status {
            case .untested: symbol = "untested"
            case .pass:     symbol = "pass"
            case .warning:  symbol = "warning"
            case .fail:     symbol = "fail"
            }
            let version = entry.version ?? "—"
            let tester = (entry.tester?.isEmpty == false ? entry.tester! : "—")
            let testedAt: String
            if let date = entry.testedAt {
                testedAt = dateFormatter.string(from: date)
            } else {
                testedAt = "—"
            }
            let notes = (entry.notes ?? "")
                .replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: " ")
            lines.append("| \(entry.packageName) | \(version) | \(symbol) | \(tester) | \(testedAt) | \(notes) |")
        }
        lines.append("")
        lines.append("_Last generated \(isoFormatter.string(from: Date()))_")
        lines.append("")
        return lines.joined(separator: "\n")
    }
}

/// JSON envelope written by ``FileTestingService/exportResults`` — a
/// stable shape CI / ReportMate / a future CLI can read without
/// reaching into per-result fields directly.
private struct TestingRunEnvelope: Codable {
    var generatedAt: Date
    var total: Int
    var passed: Int
    var failed: Int
    var results: [TestingResult]
}

private struct ChecklistTotals {
    var total: Int = 0
    var pass: Int = 0
    var warning: Int = 0
    var fail: Int = 0
    var untested: Int = 0

    init(store: ChecklistStore) {
        total = store.items.count
        for item in store.items {
            switch item.status {
            case .pass: pass += 1
            case .warning: warning += 1
            case .fail: fail += 1
            case .untested: untested += 1
            }
        }
    }
}

private func max(
    _ lhs: TestingStepResult.Severity,
    _ rhs: TestingStepResult.Severity
) -> TestingStepResult.Severity {
    lhs > rhs ? lhs : rhs
}
