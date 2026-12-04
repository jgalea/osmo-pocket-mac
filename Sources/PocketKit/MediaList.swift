import Foundation
import OpenCineDJI

/// The newest page of each store's media list over the datalink, the same request sequence as
/// OpenCine's `DjiAppleMediaService` first page: SD query, trigger, internal-storage query.
/// The newest page needs no playback mode.
@MainActor
public enum MediaList {
    public static func newest(_ link: Datalink) async throws -> [MediaFile] {
        var assembler = MediaChunkAssembler()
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
                let waited = Date().timeIntervalSince(started)
                if let counter, assembler.isClosed(counter: counter), waited >= 0.2 { return }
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
        guard assembler.hasResponse else { throw DatalinkError.timeout("media list") }
        return MediaManifest.decodeStores(assembler: assembler)
    }
}
