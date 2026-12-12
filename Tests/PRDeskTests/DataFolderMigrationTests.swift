import Foundation
import Testing
@testable import PRDesk

struct DataFolderMigrationTests {
    let home: URL
    var legacy: URL { home.appendingPathComponent(".prdesk") }
    var root: URL { home.appendingPathComponent(".lgtm") }

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func write(_ text: String, to relative: String, in folder: URL) throws {
        let file = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func read(_ relative: String, in folder: URL) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(relative), encoding: .utf8)
    }

    @Test func movesTheOldFolderAndLeavesALink() throws {
        try write("{}", to: "trials/a.json", in: legacy)
        #expect(DataFolderMigration.migrate(from: legacy, to: root) == .moved)
        #expect(read("trials/a.json", in: root) == "{}")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: legacy.path) == root.path)

        // Writes through the old path, as a session with the old skill would do, land in the new folder.
        try write("late", to: "trials/b.json", in: legacy)
        #expect(read("trials/b.json", in: root) == "late")
        #expect(DataFolderMigration.migrate(from: legacy, to: root) == .alreadyMigrated)
    }

    @Test func doesNothingOnAFreshInstall() {
        #expect(DataFolderMigration.migrate(from: legacy, to: root) == .nothingToMigrate)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func neverMergesTwoRealFolders() throws {
        try write("old", to: "handled.json", in: legacy)
        try write("new", to: "handled.json", in: root)
        #expect(DataFolderMigration.migrate(from: legacy, to: root) == .bothExist)
        #expect(read("handled.json", in: legacy) == "old")
        #expect(read("handled.json", in: root) == "new")
    }
}
