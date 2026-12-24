import Foundation
import Testing
import Core
import Infra
@testable import App

@MainActor
@Suite("TestingStore checklist safety")
struct TestingStoreTests {
    private func repository() throws -> MunkiRepository {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "TestingStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appending(path: ".munkistudio"),
            withIntermediateDirectories: true
        )
        return MunkiRepository(rootURL: root)
    }

    @Test("an unreadable checklist is never overwritten")
    func unreadableChecklistSurvivesSave() async throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo.rootURL) }
        let url = repo.rootURL.appending(path: ".munkistudio/testing-checklist.json")
        let broken = "<<<<<<< conflict"
        try broken.write(to: url, atomically: true, encoding: .utf8)

        let store = TestingStore()
        await store.load(repository: repo, service: FileTestingService())
        await store.save(repository: repo, service: FileTestingService())

        #expect(try String(contentsOf: url, encoding: .utf8) == broken)
        #expect(store.errorMessage != nil)
    }

    @Test("reloading the same repository keeps unsaved edits")
    func reloadKeepsUnsavedEdits() async throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo.rootURL) }
        let store = TestingStore()
        await store.load(repository: repo, service: FileTestingService())
        let entry = ChecklistEntry(packageName: "Widget", status: .untested)
        store.checklist = ChecklistStore(items: [entry])
        store.setStatus(.pass, for: entry.id, tester: "")

        await store.load(repository: repo, service: FileTestingService())

        #expect(store.checklist.items.first?.status == .pass)
    }

    @Test("the removed-package marker is added once")
    func removedMarkerIsNotRepeated() {
        let store = TestingStore()
        store.checklist = ChecklistStore(items: [ChecklistEntry(packageName: "Gone", status: .pass)])
        store.reconcile(with: RepositorySnapshot())
        store.reconcile(with: RepositorySnapshot())
        #expect(store.checklist.items.first?.notes == " [package no longer in repo]")
    }
}
