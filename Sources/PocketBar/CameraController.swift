import Foundation
import PocketBarCore
import PocketKit

@MainActor
final class CameraController {
    private(set) var state = BarState() {
        didSet { if state != oldValue { onChange(state) } }
    }
    private let onChange: (BarState) -> Void
    private var camera: Pocket?
    private var failures = 0
    private var lastDatagrams = -1
    private var quietPolls = 0
    private var loop: Task<Void, Never>?
    private var generation = 0

    init(onChange: @escaping (BarState) -> Void) {
        self.onChange = onChange
    }

    func start() {
        loop?.cancel()
        generation += 1
        let gen = generation
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                await self.poll(gen)
                guard self.generation == gen else { return }
                let delay = PollSchedule.delay(
                    reachable: self.camera != nil, recording: self.state.isRecording, failures: self.failures)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func refresh() {
        guard state.busy == nil, !state.connecting else { return }
        failures = 0
        start()
    }

    func stop() {
        loop?.cancel()
        generation += 1
        camera?.close()
        camera = nil
    }

    func perform(_ action: BarAction) {
        guard let camera, state.busy == nil else { return }
        let label: String
        let wasRecording = state.isRecording
        switch action {
        case .toggleRecording: label = state.isRecording ? "Stopping..." : "Starting..."
        case .takePhoto: label = "Taking photo..."
        case .recenter: label = "Recentering..."
        case .videoMode, .photoMode: label = "Switching mode..."
        case .refresh, .quit: return
        }
        loop?.cancel()
        generation += 1
        let gen = generation
        state.busy = label
        state.actionError = nil
        Task { [weak self] in
            do {
                switch action {
                case .toggleRecording:
                    if wasRecording {
                        try await camera.stopRecording()
                    } else {
                        try await camera.startRecording()
                    }
                case .takePhoto: _ = try await camera.takePhoto()
                case .recenter: try await camera.recenter()
                case .videoMode: try await camera.setMode(.video)
                case .photoMode: try await camera.setMode(.photo)
                case .refresh, .quit: break
                }
            } catch {
                if let self, self.generation == gen { self.showActionError(plainMessage(for: error)) }
            }
            guard let self, self.generation == gen else { return }
            self.state.busy = nil
            self.state.snapshot = self.camera?.snapshot ?? self.state.snapshot
            self.start()
        }
    }

    private func showActionError(_ message: String) {
        state.actionError = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if self?.state.actionError == message { self?.state.actionError = nil }
        }
    }

    private func poll(_ gen: Int) async {
        if camera == nil {
            state.connecting = true
            defer { if generation == gen { state.connecting = false } }
            do {
                var options = Pocket.ConnectOptions()
                options.scanSeconds = 6
                let connected = try await Pocket.connect(options)
                guard generation == gen else {
                    connected.close()
                    return
                }
                camera = connected
                lastDatagrams = -1
                quietPolls = 0
            } catch is CancellationError {
                return
            } catch {
                if generation == gen { markUnreachable(plainMessage(for: error)) }
                return
            }
        }
        guard let camera, generation == gen else { return }
        let snapshot = await camera.status(timeout: 2)
        guard generation == gen else { return }
        let received = camera.datagramsReceived
        quietPolls = received == lastDatagrams ? quietPolls + 1 : 0
        lastDatagrams = received
        if quietPolls >= 3 || (snapshot.isRecording == nil && snapshot.batteryPercent == nil) {
            camera.close()
            self.camera = nil
            markUnreachable("Lost contact with the camera. It may have been switched off.")
            return
        }
        failures = 0
        state.error = nil
        state.snapshot = snapshot
    }

    private func markUnreachable(_ message: String) {
        failures += 1
        state.snapshot = nil
        state.error = message
    }
}
