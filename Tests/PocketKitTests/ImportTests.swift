import Foundation
import Testing
@testable import PocketKit

private func makeTemp() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-import-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func tree(_ url: URL) -> [String] {
    let walker = FileManager.default.enumerator(atPath: url.path)
    return (walker?.allObjects as? [String] ?? []).sorted()
}

private func expectOverlapRefusal(_ body: () throws -> Void) {
    do {
        try body()
        Issue.record("expected the overlap refusal, but the call succeeded")
    } catch PocketError.notReady(let message) {
        #expect(message.contains("overlap"))
    } catch {
        Issue.record("expected the overlap refusal, got \(error)")
    }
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
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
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
        _ = try CameraImport.importClips(from: f.camera, to: f.dest)
        let again = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(again.copied == 0 && again.skipped == 1 && again.failed == 0)
    }

    @Test func sameNameDifferentContentIsImportedUnderADistinctName() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "camera version")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent("DJI_20261205125911_0003_D.MP4")
        try Data("other file!!!".utf8).write(to: existing)
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.copied == 1 && report.failed == 0)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "other file!!!")
        let renamed = try #require(report.files[0].destination)
        #expect(renamed != existing.path && renamed.hasSuffix(".MP4") && renamed.contains("DJI_20261205125911_0003_D-"))
        #expect(try String(contentsOfFile: renamed, encoding: .utf8) == "camera version")
        let again = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(again.skipped == 1 && again.copied == 0 && again.failed == 0)
    }

    @Test func sameSizeDifferentContentIsACollisionToo() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "aaaa")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent("DJI_20261205125911_0003_D.MP4")
        try Data("bbbb".utf8).write(to: existing)
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.copied == 1 && report.failed == 0)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "bbbb")
        let landed = try #require(report.files[0].destination)
        #expect(landed != existing.path)
        #expect(URL(fileURLWithPath: landed).lastPathComponent.hasPrefix("DJI_20261205125911_0003_D-"))
        #expect(try String(contentsOfFile: landed, encoding: .utf8) == "aaaa")
        #expect(Set(tree(folder)) == [existing.lastPathComponent, URL(fileURLWithPath: landed).lastPathComponent])
    }

    @Test func failedCopyLeavesNoPartFile() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "payload")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: src.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: src.path) }
        let result = CameraImport.importOne(src, root: f.dest)
        #expect(result.status == .failed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}

@Suite struct ImportClearTests {
    @Test func clearRemovesOnlyVerifiedSources() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let good = try f.add("DJI_20261205125911_0003_D.MP4", "good")
        let skipped = try f.add("DJI_20261205125912_0004_D.MP4", "dup")
        let clash = try f.add("DJI_20261205125913_0005_D\u{1B}.MP4", "camera")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("dup".utf8).write(to: folder.appendingPathComponent("DJI_20261205125912_0004_D.MP4"))
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.copied == 1 && report.skipped == 1 && report.failed == 1)
        let cleared = CameraImport.clear(report)
        #expect(cleared.cleared.sorted() == [good.lastPathComponent, skipped.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: good.path))
        #expect(!FileManager.default.fileExists(atPath: skipped.path))
        #expect(FileManager.default.fileExists(atPath: clash.path))
    }

    @Test func clearingMediaTakesItsSidecarsButNotOthers() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let media = try f.add("DJI_20261205125911_0003_D.MP4", "video")
        let lrf = try f.add("DJI_20261205125911_0003_D.LRF", "proxy")
        let thm = try f.add("DJI_20261205125911_0003_D.THM", "thumb")
        let other = try f.add("DJI_20261205125912_0004_D.LRF", "other proxy")
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        let cleared = CameraImport.clear(report)
        #expect(cleared.clearFailed.isEmpty)
        #expect(cleared.cleared.sorted() == [lrf, media, thm].map(\.lastPathComponent).sorted())
        #expect(!FileManager.default.fileExists(atPath: lrf.path) && !FileManager.default.fileExists(atPath: thm.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func clearWithAllDoesNotReportSidecarsAsFailed() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "video")
        try f.add("DJI_20261205125911_0003_D.LRF", "proxy")
        try f.add("DJI_20261205125911_0003_D.THM", "thumb")
        let cleared = CameraImport.clear(try CameraImport.importClips(from: f.camera, to: f.dest, all: true))
        #expect(cleared.cleared.count == 3 && cleared.clearFailed.isEmpty)
    }

    @Test func aSidecarThatFailedToImportIsKept() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let media = try f.add("DJI_20261205125911_0003_D.MP4", "video")
        let lrf = try f.add("DJI_20261205125911_0003_D.LRF", "proxy")
        let results = [
            ImportResult(file: media.lastPathComponent, source: media.path, status: .copied, sizeBytes: 5, destination: nil, error: nil),
            ImportResult(file: lrf.lastPathComponent, source: lrf.path, status: .failed, sizeBytes: 5, destination: nil, error: "e"),
        ]
        _ = CameraImport.clear(ImportReport(volume: f.camera.path, destination: f.dest.path, files: results))
        #expect(!FileManager.default.fileExists(atPath: media.path))
        #expect(FileManager.default.fileExists(atPath: lrf.path))
    }

    @Test func sourceThatChangedAfterVerifyIsKept() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "short")
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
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

@Suite struct ImportSafetyTests {
    @Test func destinationInsideTheVolumeIsRefused() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "only copy")
        let before = tree(f.camera)
        expectOverlapRefusal { _ = try CameraImport.importClips(from: f.camera, to: f.camera.appendingPathComponent("DCIM/100MEDIA")) }
        expectOverlapRefusal { _ = try CameraImport.importClips(from: f.camera, to: f.camera) }
        #expect(tree(f.camera) == before)
        #expect(try String(contentsOf: src, encoding: .utf8) == "only copy")
    }

    @Test func refusedImportCreatesNoFoldersOnTheCamera() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "x")
        let inside = f.camera.appendingPathComponent("NEWDIR/deeper")
        #expect(throws: PocketError.self) { try CameraImport.importClips(from: f.camera, to: inside) }
        #expect(!FileManager.default.fileExists(atPath: f.camera.appendingPathComponent("NEWDIR").path))
    }

    @Test func overlapCheckIgnoresCase() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "x")
        let shouted = f.volumes.appendingPathComponent("card/DCIM/new")
        #expect(throws: PocketError.self) { try CameraImport.importClips(from: f.camera, to: shouted) }
        #expect(!FileManager.default.fileExists(atPath: f.camera.appendingPathComponent("DCIM/new").path))
    }

    @Test func volumeInsideTheDestinationIsRefused() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "x")
        let before = tree(f.camera), rootBefore = tree(f.root)
        expectOverlapRefusal { _ = try CameraImport.importClips(from: f.camera, to: f.root) }
        #expect(tree(f.camera) == before && tree(f.root) == rootBefore)
        #expect(try String(contentsOf: src, encoding: .utf8) == "x")
    }

    @Test func symlinkedDestinationIntoTheVolumeIsRefusedAndClearKeepsTheFile() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "only copy")
        let link = f.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.camera.appendingPathComponent("DCIM"))
        let before = tree(f.camera.appendingPathComponent("DCIM"))
        expectOverlapRefusal { _ = try CameraImport.importClips(from: f.camera, to: link) }
        #expect(tree(f.camera.appendingPathComponent("DCIM")) == before)
        #expect(try String(contentsOf: src, encoding: .utf8) == "only copy")
    }

    @Test func symlinkedDCIMIsRefused() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let real = f.root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("100MEDIA"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: real.appendingPathComponent("100MEDIA/DJI_20261205125911_0003_D.MP4"))
        let vol = f.volumes.appendingPathComponent("LINKED")
        try FileManager.default.createDirectory(at: vol, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: vol.appendingPathComponent("DCIM"), withDestinationURL: real)
        #expect(!CameraImport.isCameraVolume(vol))
        #expect(throws: PocketError.self) { try CameraImport.importClips(from: vol, to: f.dest) }
    }

    @Test func symlinkedSubdirectoryIsNotWalked() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.add("DJI_20261205125911_0003_D.MP4", "a")
        let outside = f.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: outside.appendingPathComponent("DJI_20261205125912_0004_D.MP4"))
        try FileManager.default.createSymbolicLink(
            at: f.camera.appendingPathComponent("DCIM/200MEDIA"), withDestinationURL: outside)
        let found = CameraImport.clips(on: f.camera, all: false)
        #expect(found.count == 1)
        #expect(found.first?.lastPathComponent == "DJI_20261205125911_0003_D.MP4")
        #expect(found.first.map { CameraImport.resolved($0).hasPrefix(CameraImport.resolved(f.camera)) } == true)
        #expect(found.allSatisfy { !$0.path.contains("200MEDIA") && !$0.path.contains("outside") })
    }

    @Test func sourceAndDestinationSameInodeFailsAndSurvivesClear() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D.MP4", "only copy")
        let folder = f.dest.appendingPathComponent("2026-12-05")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: src, to: folder.appendingPathComponent(src.lastPathComponent))
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.failed == 1 && report.skipped == 0)
        #expect(CameraImport.clear(report).cleared.isEmpty)
        #expect(try String(contentsOf: src, encoding: .utf8) == "only copy")
        #expect(try String(contentsOf: folder.appendingPathComponent(src.lastPathComponent), encoding: .utf8) == "only copy")
    }

    @Test func clearRefusesASourceOutsideTheVolume() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let stray = f.root.appendingPathComponent("stray.MP4")
        try Data("keep".utf8).write(to: stray)
        let forged = ImportResult(file: "stray.MP4", source: stray.path, status: .copied, sizeBytes: 4,
                                  destination: nil, error: nil)
        let cleared = CameraImport.clear(ImportReport(volume: f.camera.path, destination: f.dest.path, files: [forged]))
        #expect(cleared.cleared.isEmpty && cleared.clearFailed == ["stray.MP4"])
        #expect(FileManager.default.fileExists(atPath: stray.path))
    }

    @Test func namesWithControlCharactersAreRejectedAndNeverCleared() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let src = try f.add("DJI_20261205125911_0003_D\u{1B}[31m.MP4", "x")
        let report = try CameraImport.importClips(from: f.camera, to: f.dest)
        #expect(report.failed == 1 && report.copied == 0)
        #expect(!report.files[0].file.contains("\u{1B}") && !report.files[0].source.contains("\u{1B}"))
        #expect(CameraImport.clear(report).cleared.isEmpty)
        #expect(FileManager.default.fileExists(atPath: src.path))
    }
}
