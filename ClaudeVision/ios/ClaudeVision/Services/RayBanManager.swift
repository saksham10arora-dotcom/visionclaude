import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK 1.1: DeviceSession -> Camera -> Stream
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var sessionTask: Task<Void, Never>?
    private var openedGlassesAppUpdate = false
    /// Try full resolution first (sharper text for Claude); drop to Meta's default if the glasses refuse it.
    private var useHighRes = true
    /// Set once a high-res stream has actually run, so a later drop (e.g. app backgrounded)
    /// restarts at high res instead of being mistaken for the glasses refusing it.
    private var highResWorked = false
    private var streamRestarts = 0
    private var registrationTask: Task<Void, Never>?
    /// Called when the glasses end a session we didn't stop (taken off, Bluetooth drop).
    var onSessionEnded: ((String) -> Void)?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning, deviceSession == nil else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)), starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                print("[RayBan] Active device: \(device != nil ? "yes" : "none"). \(self.deviceReport())")
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? "Ray-Ban Meta" : "No Device"
            }
        }

        // Lifecycle (DAT 1.x): permission -> session.start() -> wait for .started -> addCamera -> stream.start()
        sessionTask = Task { @MainActor in
            do {
                // Right after a drop the glasses take a few seconds to reappear; asking for
                // permission before that fails with noDevice.
                guard await self.waitForDevice(selector, seconds: 10) else {
                    print("[RayBan] No glasses after 10 s. \(self.deviceReport())")
                    let reason = "The glasses aren't connected. Open the Meta AI app, then say Walter, camera on."
                    self.stop()
                    self.connectionStatus = .error(reason)
                    self.onSessionEnded?(reason)
                    return
                }
                let status = try await wearables.checkPermissionStatus(.camera)
                if status != .granted {
                    print("[RayBan] Requesting camera permission (opens Meta AI)...")
                    let result = try await wearables.requestPermission(.camera)
                    guard result == .granted else {
                        self.connectionStatus = .error("Camera permission denied. Grant it in the Meta AI app.")
                        return
                    }
                }

                let session = try wearables.createSession(deviceSelector: selector)
                self.deviceSession = session
                // The SDK reports why a session ends here; without this it stops silently
                Task { @MainActor in
                    for await err in session.errorStream() {
                        print("[RayBan] Session error: \(err)")
                        // An old session reporting after we replaced it: ignore
                        guard session === self.deviceSession else { continue }
                        // The session is dead: tear it down so "camera on" can start a fresh one,
                        // and drop the last frame so Claude isn't sent a stale picture.
                        let wasRunning = self.isRunning
                        self.stop()
                        self.connectionStatus = .error(self.describe(err))
                        if wasRunning { self.onSessionEnded?("Camera dropped. Say Walter, camera on to restart it.") }
                        // Separate from firmware: the DAT app on the glasses itself needs updating.
                        // Meta AI has a dedicated screen for it; open it once per launch.
                        if err == .datAppOnTheGlassesUpdateRequired, !self.openedGlassesAppUpdate {
                            self.openedGlassesAppUpdate = true
                            do {
                                try await wearables.openDATGlassesAppUpdate()
                                print("[RayBan] Opened Meta AI glasses-app update screen")
                            } catch {
                                print("[RayBan] Could not open glasses-app update: \(error)")
                            }
                        }
                    }
                }
                print("[RayBan] Session created, state: \(session.state); starting")
                try session.start()

                if session.state == .started {
                    try self.attachCamera(to: session)
                    return
                }
                for await state in session.stateStream() {
                    print("[RayBan] Session: \(state)")
                    if state == .started {
                        try self.attachCamera(to: session)
                        break
                    }
                    if state == .stopped {
                        self.connectionStatus = .disconnected
                        return
                    }
                }
            } catch {
                let reason = self.describe(error)
                print("[RayBan] Start failed: \(error) -> \(reason)")
                self.stop()
                self.connectionStatus = .error(reason)
                self.onSessionEnded?(reason)
            }
        }
    }

    private func attachCamera(to session: DeviceSession) throws {
        // 720p raw @30fps failed with videoStreamingError on Gen 2; Meta's default (medium) works.
        // Claude samples ~1 frame/s, so ask for full resolution at a lower frame rate first.
        let config = useHighRes
            ? StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 15)
            : StreamConfiguration()
        print("[RayBan] Stream config: \(config.videoCodec) \(config.resolution) \(config.frameRate)fps")
        guard let camera = try session.addCamera(config: config) else {
            connectionStatus = .error("Glasses camera unavailable.")
            return
        }
        self.camera = camera
        let stream = camera.stream

        stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Stream state: \(state)")
                switch state {
                case .streaming:
                    if self.useHighRes { self.highResWorked = true }
                    self.streamRestarts = 0
                    self.isRunning = true
                    self.connectionStatus = .connected
                case .stopped:
                    self.isRunning = false
                    self.connectionStatus = .disconnected
                case .waitingForDevice, .starting, .stopping, .paused:
                    self.connectionStatus = .connecting
                }
            }
        }

        frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
            guard let uiImage = videoFrame.makeUIImage() else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestImage = uiImage
                self.frameCount += 1
                let now = Date()
                if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                    self.lastCaptureTime = now
                    self.latestFrame = uiImage.jpegData(compressionQuality: self.jpegQuality)
                }
            }
        }

        errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let msg = self.formatError(error)
                print("[RayBan] Stream error: \(error) -> \(msg)")
                if error == .videoStreamingError, self.streamRestarts < 3 {
                    self.streamRestarts += 1
                    if self.useHighRes, !self.highResWorked {
                        print("[RayBan] High-res refused; restarting at Meta's default resolution")
                        self.useHighRes = false
                    } else {
                        print("[RayBan] Stream dropped; restarting (attempt \(self.streamRestarts))")
                    }
                    self.stop()
                    try? self.start()
                    return
                }
                self.connectionStatus = .error(msg)
            }
        }

        stream.start()
    }

    func stop() {
        sessionTask?.cancel()
        sessionTask = nil
        camera?.stop()           // cascades to camera.stream
        deviceSession?.stop()
        camera = nil
        deviceSession = nil
        stateToken = nil
        frameToken = nil
        errorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalHot: return "Glasses are hot. Streaming paused."
        case .batteryLow: return "Glasses battery low."
        case .peakPowerLimit: return "Glasses hit their power limit. Try again shortly."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError, .audioStreamingError: return "Stream failed. Restart the app."
        case .photoCaptureFailed: return "Photo capture failed."
        case .internalError: return "Internal SDK error. Restart the app."
        @unknown default: return "Unknown glasses error."
        }
    }

    /// What Meta's SDK knows about each paired pair of glasses, for the log.
    private func deviceReport() -> String {
        let ids = Wearables.shared.devices
        if ids.isEmpty { return "SDK knows no glasses at all" }
        return ids.map { id in
            guard let d = Wearables.shared.deviceForIdentifier(id) else { return "\(id): no info" }
            return "\(d.nameOrId()): link=\(d.linkState) worn=\(d.donState) hinge=\(d.hingeState) compat=\(d.compatibility())"
        }.joined(separator: "; ")
    }

    private func waitForDevice(_ selector: AutoDeviceSelector, seconds: Double) async -> Bool {
        if hasActiveDevice { return true }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if hasActiveDevice { return true }   // set by the device monitor task
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return false }
        }
        return hasActiveDevice
    }

    private func describe(_ error: Error) -> String {
        if let e = error as? PermissionError {
            switch e {
            case .noDevice, .noDeviceWithConnection, .connectionError:
                return "The glasses aren't connected. Open the Meta AI app, then say Walter, camera on."
            case .metaAINotInstalled: return "The Meta AI app is missing."
            default: return "Camera permission check failed: \(e.description)"
            }
        }
        if let e = error as? DeviceSessionError {
            switch e {
            case .notRegistered: return "Not registered with Meta AI. Tap 'Connect Glasses'."
            case .noEligibleDevice: return "No glasses found. Turn them on and open the hinges."
            case .datAppOnTheGlassesUpdateRequired: return "Update the glasses in the Meta AI app."
            case .insufficientSDKVersion: return "This app's glasses SDK is too old."
            default: return "Glasses session error: \(e.description)"
            }
        }
        return error.localizedDescription
    }
}
