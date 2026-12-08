import Foundation

@MainActor
@Observable
final class SimulatorStreamManager {
    let captureService = SimulatorCaptureService()
    var renderer: MetalRenderer?
    var isCapturing = false
    var errorMessage: String?
    /// The error is missing screen recording access (the view offers System Settings).
    var errorNeedsScreenRecording = false
    var statusMessage: String?
    /// True when the stream was paused by a tab switch (not manually stopped)
    var isPaused = false

    private var rendererInitialized = false

    func ensureRenderer() {
        guard !rendererInitialized else { return }
        rendererInitialized = true
        do {
            renderer = try MetalRenderer()
        } catch {
            errorMessage = "Metal init failed: \(error.localizedDescription)"
        }
    }

    /// Full start: ensure renderer, open the Simulator app, connect SCStream.
    /// The live view captures the Simulator app's window; Xcode 27 has no
    /// Simulator app, so the view says so instead of asking for permissions.
    func startStreaming(bootedDeviceId: String?) async {
        guard !isCapturing else { return }
        guard bootedDeviceId != nil else {
            statusMessage = "No simulator booted"
            return
        }

        errorMessage = nil
        errorNeedsScreenRecording = false
        isPaused = false
        ensureRenderer()

        statusMessage = "Opening Simulator..."
        guard await SimulatorService.simulatorAppURL() != nil else {
            show(SimulatorCaptureService.CaptureError.simulatorAppMissing)
            statusMessage = nil
            return
        }
        await SimulatorService().openSimulatorApp()

        statusMessage = "Connecting to simulator..."
        do {
            try await captureService.startCapture(retryForWindow: true)
        } catch {
            show(error)
            statusMessage = nil
            return
        }

        if captureService.isCapturing {
            isCapturing = true
            statusMessage = nil
        }
    }

    /// Full stop: stop SCStream, clear state.
    func stopStreaming() async {
        await captureService.stopCapture()
        isCapturing = false
        isPaused = false
    }

    /// Pause: stop SCStream but keep simulator booted. Lightweight for tab switches.
    func pauseStream() async {
        guard isCapturing else { return }
        isPaused = true
        await captureService.stopCapture()
        isCapturing = false
    }

    /// Resume: restart SCStream after a pause. No window retry needed since sim is already running.
    func resumeStream() async {
        guard isPaused else { return }
        isPaused = false
        ensureRenderer()

        do {
            try await captureService.startCapture(retryForWindow: false)
            if captureService.isCapturing {
                isCapturing = true
            }
        } catch {
            show(error)
        }
    }

    private func show(_ error: Error) {
        errorMessage = error.localizedDescription
        errorNeedsScreenRecording = (error as? SimulatorCaptureService.CaptureError)?.isPermissionProblem ?? false
    }
}
