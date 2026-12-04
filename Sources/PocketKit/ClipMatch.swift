import Foundation
import OpenCineDJI

/// Resolves clip names against a fresh listing. A name must equal one file's name exactly, in
/// one store only; anything else is refused before the camera is asked to do anything.
enum ClipMatch {
    static func exact(_ names: [String], in files: [MediaFile]) throws -> [MediaFile] {
        var seen = Set<String>()
        let wanted = names.filter { seen.insert($0).inserted }
        guard !wanted.isEmpty else { throw PocketError.noClipNamed }
        return try wanted.map { name in
            let hits = files.filter {
                $0.filename == name && !name.hasPrefix(".") && Sanitize.text($0.filename) == $0.filename
            }
            guard !hits.isEmpty else { throw PocketError.clipNotFound(Sanitize.text(name)) }
            guard hits.count == 1 else { throw PocketError.clipAmbiguous(Sanitize.text(name)) }
            return hits[0]
        }
    }
}

/// OpenCine's delete rule (`DjiAppleMediaService.deleteAsset`): only a file whose handle the
/// manifest decoder vouched for, and that no other listed file shares.
enum DeleteGuard {
    static func resolve(_ names: [String], in files: [MediaFile]) throws -> [MediaFile] {
        let targets = try ClipMatch.exact(names, in: files)
        for file in targets {
            let name = Sanitize.text(file.filename)
            guard file.isDeletable else { throw PocketError.clipNotDeletable(name) }
            guard files.filter({ $0.handle == file.handle }).count == 1 else {
                throw PocketError.clipNotDeletable(name)
            }
        }
        return targets
    }
}
