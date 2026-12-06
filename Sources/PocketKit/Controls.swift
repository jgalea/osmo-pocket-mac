import Foundation
import OpenCineDJI

/// A capture mode from OpenCine's shooting-mode table (`0x02/0xE1`).
public enum PocketMode: String, CaseIterable, Codable, Sendable {
    case video, photo, slowmo, timelapse, hyperlapse, supernight, livephoto

    var wire: ShootingMode {
        switch self {
        case .video: .video
        case .photo: .photo
        case .slowmo: .slowMo
        case .timelapse: .timeLapse
        case .hyperlapse: .hyperLapse
        case .supernight: .superNight
        case .livephoto: .livePhoto
        }
    }

    init?(_ mode: ShootingMode) {
        guard let match = Self.allCases.first(where: { $0.wire == mode }) else { return nil }
        self = match
    }

    public var label: String { wire.label }
    public var isPhoto: Bool { wire.isPhoto }

    /// Modes a switch may ask for, as OpenCine's mode picker offers them: Live Photo only shows
    /// when the camera is already in it, and is never sent as a new mode.
    public static func offered(current: PocketMode?) -> [PocketMode] {
        allCases.filter { $0 != .livephoto || current == .livephoto }
    }
}

/// A gimbal mode from OpenCine's gimbal vocabulary (`0x04/0x4C`, tilt lock `0x04/0x50`).
public enum PocketGimbalMode: String, CaseIterable, Codable, Sendable {
    case follow
    case tiltLocked = "tilt-locked"
    case fpv
    case directionLock = "direction-lock"

    var wire: GimbalMode {
        switch self {
        case .follow: .follow
        case .tiltLocked: .tiltLocked
        case .fpv: .fpv
        case .directionLock: .directionLock
        }
    }

    init(_ mode: GimbalMode) {
        switch mode {
        case .follow: self = .follow
        case .tiltLocked: self = .tiltLocked
        case .fpv: self = .fpv
        case .directionLock: self = .directionLock
        }
    }

    public var label: String { wire.label }
}

public struct ModeReport: Codable, Equatable, Sendable {
    public let mode: PocketMode?
    public let label: String?
    public let available: [PocketMode]
}

public struct PhotoResult: Codable, Equatable, Sendable {
    /// New stills in the camera's listing after the shot; empty when the listing failed.
    public let stills: [Clip]
    public let modeBefore: PocketMode?
    /// The mode the camera reports afterwards. A shot whose mode restore failed still returns,
    /// with this left at Photo, so a retry never takes a second still.
    public let modeAfter: PocketMode?
}

public enum ToggleResult: String, Codable, Sendable {
    case started, stopped, photo
}

extension Pocket {
    // MARK: - capture mode

    /// The camera's capture mode, or nil before its first status push.
    public var mode: PocketMode? { ShootingMode.fromStatus(status.shootingMode).flatMap(PocketMode.init) }

    public func modeReport(timeout: TimeInterval = 4) async -> ModeReport {
        await awaitStatus(timeout)
        let current = mode
        let label = status.shootingMode >= 0 ? Sanitize.text(status.shootingModeLabel) : nil
        return ModeReport(mode: current, label: label, available: PocketMode.offered(current: current))
    }

    /// Switches the capture mode and waits for the camera to report it. Refuses while recording.
    public func setMode(_ target: PocketMode) async throws {
        await awaitStatus(4)
        guard status.recordingReported else {
            throw PocketError.notReady("camera state unknown; not changing the mode")
        }
        guard !status.isRecording else {
            throw PocketError.notReady("camera is recording; stop it before changing the mode")
        }
        if mode == target { return }
        guard PocketMode.offered(current: mode).contains(target) else {
            throw PocketError.notReady("\(target.label) is only reported, never set")
        }
        // The camera sometimes acknowledges a mode change and stays put, so it's sent again
        // every couple of seconds until the status push shows the new mode.
        let frame = Commands.setShootingMode(target.wire, model: model)
        let deadline = Date().addingTimeInterval(modeTimeout)
        repeat {
            let reply = try? await link.request(frame, timeout: ackTimeout, label: "mode ack")
            if let reply, !CameraReply.parse(reply.payload).isSuccess {
                throw PocketError.notConfirmed("mode change refused: \(CameraReply.parse(reply.payload).message)")
            }
            if await wait(min(2.5, modeTimeout), until: { ShootingMode.fromStatus($0.shootingMode) == target.wire }) {
                return
            }
        } while Date() < deadline
        throw PocketError.notConfirmed("camera did not report \(target.label) after the mode change")
    }

    // MARK: - photo

    /// Takes a still. Switches to Photo first when the camera is in another mode, then switches
    /// back unless `keepMode` is set. The previous mode is restored even when the shot fails.
    public func takePhoto(keepMode: Bool = false) async throws -> PhotoResult {
        await awaitStatus(4)
        guard status.recordingReported, !status.isRecording else {
            throw PocketError.notReady("camera is recording or its state is unknown; not taking a photo")
        }
        let before = mode
        let listed = try? await listMedia()
        let switched = before?.isPhoto != true
        if switched {
            do {
                try await setMode(.photo)
            } catch {
                if let before { try? await setMode(before) }
                throw error
            }
        }

        var shotError: Error?
        do {
            try await shutter()
        } catch {
            shotError = error
        }
        var stills: [Clip] = []
        if shotError == nil, let listed {
            stills = await newStills(since: listed)
        } else if shotError == nil {
            try? await Task.sleep(for: .seconds(2))
        }
        if switched, !keepMode, let before {
            if shotError == nil {
                try? await setMode(before)
            } else {
                try await setMode(before)
            }
        }
        if let shotError { throw shotError }
        return PhotoResult(stills: stills, modeBefore: before, modeAfter: mode)
    }

    /// `0x02/0x01 [01]`, OpenCine's photo shutter. Throws unless the camera answers `00`.
    func shutter() async throws {
        guard let reply = try? await link.request(Commands.shootPhoto(), timeout: ackTimeout, label: "shutter ack")
        else { throw PocketError.notConfirmed("camera did not answer the shutter") }
        let result = CameraReply.parse(reply.payload)
        guard result.isSuccess else { throw PocketError.notConfirmed("shutter refused: \(result.message)") }
    }

    private func newStills(since listed: [MediaFile]) async -> [Clip] {
        let old = Set(listed.map { Clip($0).key })
        let deadline = Date().addingTimeInterval(stillTimeout)
        repeat {
            try? await Task.sleep(for: .seconds(1))
            if let now = try? await listMedia() {
                let fresh = now.map(Clip.init).filter { !$0.isVideo && !old.contains($0.key) }
                if !fresh.isEmpty { return fresh }
            }
        } while Date() < deadline
        return []
    }

    func listMedia() async throws -> [MediaFile] {
        if let mediaStub { return try await mediaStub() }
        return try await MediaList.newest(link)
    }

    // MARK: - toggle

    /// One-button capture, as OpenCine's shutter: stops a recording, takes a still in a photo
    /// mode, otherwise starts recording. Decided from a fresh status push, never blind.
    public func toggle() async throws -> ToggleResult {
        await awaitStatus(4)
        guard status.recordingReported else {
            throw PocketError.notReady("camera state unknown; not toggling")
        }
        if status.isRecording {
            try await stopRecording()
            return .stopped
        }
        if status.isPhoto {
            try await shutter()
            return .photo
        }
        try await startRecording()
        return .started
    }

    // MARK: - gimbal

    /// `0x04/0x4C FE 08`, the official app's recenter button. Throws unless the gimbal answers `00`.
    public func recenter() async throws {
        let reply = try await link.request(Commands.gimbalRecenter(), timeout: ackTimeout, label: "recenter ack")
        guard reply.payload.first == 0 else {
            throw PocketError.notConfirmed("gimbal refused recenter (\(Duml.hex(reply.payload, limit: 8)))")
        }
    }

    /// The gimbal mode from the attitude push's mode family plus a tilt-lock read, as OpenCine
    /// reconciles them. Nil when the camera sent neither in time.
    public func gimbalMode(timeout: TimeInterval = 3) async -> PocketGimbalMode? {
        status.gimbalParams = nil
        link.send(Commands.gimbalParamsGet())
        _ = await wait(timeout) { $0.gimbalModeFamily != nil && $0.gimbalParams != nil }
        return currentGimbalMode
    }

    var currentGimbalMode: PocketGimbalMode? {
        guard let family = status.gimbalModeFamily else { return nil }
        let tilt: GimbalMode = status.gimbalParams?.tiltLock == .locked ? .tiltLocked : .follow
        if family == .follow, status.gimbalParams == nil { return nil }
        return PocketGimbalMode(GimbalControl.modeFromFamily(family, current: tilt))
    }

    /// Sends OpenCine's frames for `target` and waits for the camera to report it.
    public func setGimbalMode(_ target: PocketGimbalMode) async throws {
        for frame in GimbalControl.setModeFrames(target.wire) {
            let reply = try await link.request(frame, timeout: ackTimeout, label: "gimbal mode ack")
            guard reply.payload.first == 0 else {
                throw PocketError.notConfirmed("gimbal refused \(target.label) (\(Duml.hex(reply.payload, limit: 8)))")
            }
        }
        let deadline = Date().addingTimeInterval(modeTimeout)
        while Date() < deadline {
            status.gimbalModeFamily = nil
            if await gimbalMode(timeout: 1) == target { return }
        }
        throw PocketError.notConfirmed("gimbal did not report \(target.label)")
    }
}
