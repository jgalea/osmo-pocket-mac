import Foundation
import Testing
@testable import PocketKit

private func makeTemp() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-import-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct Fixture {
    let root: URL
    let volumes: URL
    let camera: URL
    let dest: URL

    init() throws {
        root = try makeTemp()
        volumes = root.appendingPathComponent("Volumes")
        camera = volumes.appendingPathComponent("CARD")
        dest = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(
            at: camera.appendingPathComponent("DCIM/100MEDIA"), withIntermediateDirectories: true)
    }

    @discardableResult
    func add(_ name: String, _ text: String) throws -> URL {
        let url = camera.appendingPathComponent("DCIM/100MEDIA/\(name)")
        try Data(text.utf8).write(to: url)
        return url
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct ImportVolumeTests {
    @Test func findsCameraByContentsNotName() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "a")
        let other = f.volumes.appendingPathComponent("Backup/DCIM/100MEDIA")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: other.appendingPathComponent("IMG_0001.JPG"))
        try FileManager.default.createDirectory(
            at: f.volumes.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        #expect(CameraImport.volumes(under: f.volumes).map(\.lastPathComponent) == ["CARD"])
    }

    @Test func noMatchAndSeveralMatches() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        #expect(CameraImport.volumes(under: f.volumes).isEmpty)
        try f.add("DJI_20261205125911_0003_D.MP4", "a")
        let second = f.volumes.appendingPathComponent("CARD2/DCIM/100MEDIA")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: second.appendingPathComponent("DJI_20261205130000_0004_D.JPG"))
        #expect(CameraImport.volumes(under: f.volumes).count == 2)
    }

    @Test func sidecarsOnlyWithAll() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "a")
        try f.add("DJI_20261205125911_0003_D.LRF", "b")
        try f.add("DJI_20261205125911_0003_D.THM", "c")
        try f.add("DJI_20261205125912_0004_D.DNG", "d")
        try f.add("NOTES.TXT", "e")
        #expect(CameraImport.clips(on: f.camera, all: false).map(\.lastPathComponent)
            == ["DJI_20261205125911_0003_D.MP4", "DJI_20261205125912_0004_D.DNG"])
        #expect(CameraImport.clips(on: f.camera, all: true).count == 4)
    }
}

@Suite struct ImportFolderTests {
    @Test func dateComesFromTheFileName() {
        let f = URL(fileURLWithPath: "/nowhere/DJI_20261205125911_0003_D.MP4")
        #expect(CameraImport.dateFolder(for: f) == "2026-12-05")
    }

    @Test func fallsBackToCreationDate() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let file = try f.add("DJI_20269999000000_0001_D.MP4", "a")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let created = try #require(try file.resourceValues(forKeys: [.creationDateKey]).creationDate)
        #expect(CameraImport.dateFolder(for: file) == formatter.string(from: created))
    }
}

@Suite struct ImportCopyTests {
    @Test func copiesIntoDatedFolderAndVerifies() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "video bytes")
        try f.add("DJI_20261206090000_0004_D.JPG", "still")
        let report = CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.copied == 2 && report.skipped == 0 && report.failed == 0)
        #expect(report.bytesCopied == 16)
        let copy = f.dest.appendingPathComponent("2026-12-05/DJI_20261205125911_0003_D.MP4")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "video bytes")
        #expect(report.folders.count == 2)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: f.dest.appendingPathComponent("2026-12-05").path)
        #expect(leftovers == ["DJI_20261205125911_0003_D.MP4"])
    }

    @Test func identicalCopyIsSkippedOnRerun() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "video bytes")
        _ = CameraImport.importClips(from: f.camera, to: f.dest)
        let again = CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(again.copied == 0 && again.skipped == 1 && again.failed == 0)
    }

    @Test func sameNameDifferentContentIsNeverOverwritten() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "camera version")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent("DJI_20261205125911_0003_D.MP4")
        try Data("other file!!!".utf8).write(to: existing)
        let report = CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.failed == 1 && report.copied == 0)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "other file!!!")
        #expect(report.files[0].error?.contains("not overwritten") == true)
    }

    @Test func sameSizeDifferentContentIsACollisionToo() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "aaaa")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("bbbb".utf8).write(to: folder.appendingPathComponent("DJI_20261205125911_0003_D.MP4"))
        #expect(CameraImport.importClips(from: f.camera, to: f.dest).failed == 1)
    }
}

@Suite struct ImportClearTests {
    @Test func clearRemovesOnlyVerifiedSources() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let good = try f.add("DJI_20261205125911_0003_D.MP4", "good")
        let skipped = try f.add("DJI_20261205125912_0004_D.MP4", "dup")
        let clash = try f.add("DJI_20261205125913_0005_D.MP4", "camera")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("dup".utf8).write(to: folder.appendingPathComponent("DJI_20261205125912_0004_D.MP4"))
        try Data("mac".utf8).write(to: folder.appendingPathComponent("DJI_20261205125913_0005_D.MP4"))
        let report = CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.copied == 1 && report.skipped == 1 && report.failed == 1)
        let cleared = CameraImport.clear(report)
        #expect(cleared.cleared.sorted() == [good.lastPathComponent, skipped.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: good.path))
        #expect(!FileManager.default.fileExists(atPath: skipped.path))
        #expect(FileManager.default.fileExists(atPath: clash.path))
    }

    @Test func sourceThatChangedAfterVerifyIsKept() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "short")
        let report = CameraImport.importClips(from: f.camera, to: f.dest)
        try Data("longer content now".utf8).write(to: src)
        let cleared = CameraImport.clear(report)
        #expect(cleared.cleared.isEmpty && cleared.clearFailed.count == 1)
        #expect(FileManager.default.fileExists(atPath: src.path))
    }

    @Test func failedResultIsNotVerified() {
        let bad = ImportResult(file: "a", source: "/x/a", status: .failed, sizeBytes: 1, destination: nil, error: "e")
        #expect(!bad.verified)
        #expect(CameraImport.clear(ImportReport(volume: "/x", destination: "/y", files: [bad])).cleared.isEmpty)
    }
}
