import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@Suite struct DeleteGuardTests {
    let a = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120000_0001_D.MP4", thumbPath: "", handle: 0x101, storage: 1)
    let b = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120100_0002_D.MP4", thumbPath: "", handle: 0x102, storage: 1)

    @Test func exactNameResolvesThatClip() throws {
        let hit = try DeleteGuard.resolve(["DJI_20260101120100_0002_D.MP4"], in: [a, b])
        #expect(hit == [b])
    }

    @Test func nearMissNamesAreRefused() {
        for name in ["dji_20260101120100_0002_d.mp4", "DJI_20260101120100_0002_D", " DJI_20260101120100_0002_D.MP4",
                     "DJI_20260101120100_0002_D.MP4 ", "/DCIM/DJI_001/DJI_20260101120100_0002_D.MP4", "*.MP4", ""] {
            #expect(throws: PocketError.self) { try DeleteGuard.resolve([name], in: [a, b]) }
        }
    }

    @Test func zeroHandleIsRefused() {
        var unvouched = b
        unvouched.handle = 0
        unvouched.handleCandidate = 0x102
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [a, unvouched]) }
    }

    @Test func handleTheDecoderFlaggedSharedIsRefused() {
        var shared = b
        shared.handleShared = true
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [a, shared]) }
    }

    @Test func handleCollidingWithAnotherListedFileIsRefused() {
        var twin = a
        twin.handle = b.handle
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [twin, b]) }
    }

    @Test func sameNameOnBothStoragesIsRefused() {
        var onSD = b
        onSD.storage = 0
        onSD.handle = 0x202
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [b, onSD]) }
    }

    @Test func oneBadNameRefusesTheWholeBatch() {
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([a.filename, "DJI_missing.MP4"], in: [a, b]) }
    }

    @Test func emptyRequestIsRefused() {
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([], in: [a, b]) }
    }

    @Test func nonPrintableCameraNameCannotBeMatched() {
        let hostile = MediaFile(path: "/DCIM/x\u{1B}[2J.MP4", thumbPath: "", handle: 0x103, storage: 1)
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([hostile.filename], in: [a, hostile]) }
    }

    @Test func deleteFrameCarriesTheGuardedHandle() throws {
        let file = try #require(try DeleteGuard.resolve([a.filename], in: [a, b]).first)
        let frame = Commands.deleteMedia(handle: file.handle, counter: 1)
        #expect(frame.cmdSet == 0x00 && frame.cmdId == 0x28)
        #expect(Array(frame.payload[1...4]) == [0x01, 0x01, 0x00, 0x00])
    }
}
