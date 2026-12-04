import Foundation
import OpenCineDJI

/// The newest page of each store's media list over the datalink, the same request sequence as
/// OpenCine's `DjiAppleMediaService` first page: SD query, trigger, internal-storage query.
/// The newest page needs no playback mode.
struct BoundedAssembler {
    static let defaultLimit = 8 * 1_048_576

    var assembler = MediaChunkAssembler()
    let limit: Int
    private(set) var total = 0
    private(set) var exceeded = false

    init(limit: Int = defaultLimit) { self.limit = limit }

    @discardableResult
    mutating func ingest(_ f: Duml.Frame) -> Bool {
        guard !exceeded else { return false }
        if f.cmdSet == 0x00, f.cmdId == 0x27, f.payload.count > 10, f.payload[0] == 0x4A, f.payload[1] == 0x01 {
            let size = f.payload.count - 10
            if total + size > limit { exceeded = true; return false }
            total += size
        }
        return assembler.ingest(f)
    }
}

@MainActor
public enum MediaList {
    public static func newest(_ link: Datalink) async throws -> [MediaFile] {
        var assembler = BoundedAssembler()
        var lastChunk = Date()
        let previous = link.onFrame
        link.onFrame = { f in
            previous?(f)
            if assembler.ingest(f) { lastChunk = Date() }
        }
        defer { link.onFrame = previous }

        func collect(counter: UInt8?, floor: TimeInterval, idle: TimeInterval, deadline: Date) async throws {
            let started = Date()
            while Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
                if assembler.exceeded { throw PocketError.mediaListTooLarge }
                let waited = Date().timeIntervalSince(started)
                if let counter, assembler.assembler.isClosed(counter: counter), waited >= 0.2 { return }
                if waited >= floor, Date().timeIntervalSince(lastChunk) >= idle { return }
            }
        }

        let deadline = Date().addingTimeInterval(12)
        link.send(Commands.mediaList(counter: MediaListCommand.sdCounter, cursor: MediaListCommand.newestSD))
        try await collect(counter: MediaListCommand.sdCounter, floor: 0.8, idle: 1, deadline: deadline)
        link.send(Commands.mediaListTrigger())
        try await collect(counter: nil, floor: 0.4, idle: 0.2, deadline: deadline)
        link.send(Commands.mediaList(
            counter: MediaListCommand.internalCounter, cursor: MediaListCommand.newestInternal))
        try await collect(counter: MediaListCommand.internalCounter, floor: 0.8, idle: 1, deadline: deadline)
        if assembler.exceeded { throw PocketError.mediaListTooLarge }
        guard assembler.assembler.hasResponse else { throw DatalinkError.timeout("media list") }
        return MediaManifest.decodeStores(assembler: assembler.assembler)
    }
}
