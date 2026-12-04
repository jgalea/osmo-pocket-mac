import Foundation

struct Candidate: Equatable {
    let id: UUID
    let name: String
    let verified: Bool
}

enum CameraPin {
    struct Choice: Equatable {
        let id: UUID
        let needsPin: Bool
    }

    /// Picks the only camera credentials may go to: the pinned one, or, when nothing is pinned, the
    /// single verified DJI camera matching `nameFilter` (which then needs the user's confirmation).
    static func choose(_ candidates: [Candidate], pinned: UUID?, nameFilter: String) throws -> Choice {
        let verified = candidates.filter(\.verified)
        if let pinned {
            if verified.contains(where: { $0.id == pinned }) { return Choice(id: pinned, needsPin: false) }
            throw verified.isEmpty ? PocketError.notFound : PocketError.pinnedCameraAbsent
        }
        let needle = nameFilter.lowercased()
        let matching = verified.filter { $0.name.lowercased().contains(needle) }
        switch matching.count {
        case 0: throw PocketError.notFound
        case 1: return Choice(id: matching[0].id, needsPin: true)
        default: throw PocketError.ambiguousCamera(matching.map(\.name))
        }
    }
}
