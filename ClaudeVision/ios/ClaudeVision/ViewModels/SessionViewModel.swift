import Foundation
import Combine
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    /// Camera is off until he says "Walt, camera on" (or picks a source in Settings).
    /// Off = no frames captured or sent, and the glasses battery is spared.
    @Published var cameraOn = false
    /// Mic died while backgrounded; restart it as soon as the app is opened.
    private var micNeedsForeground = false
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()
    /// Until this time, speech goes to Claude without "Hey Walt" (follow-ups).
    private var awakeUntil: Date = .distantPast

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.config.wakeWordEnabled, self.isConnected,
                      self.micNeedsForeground || !self.speechManager.isMicRunning else { return }
                print("[Session] App opened with the mic down; restarting it")
                self.micNeedsForeground = false
                self.speechManager.stopMic()
                self.startListening()
            }
        }

        // Glasses ended the session on their own: say so, so the camera never looks on when it isn't
        rayBanManager.onSessionEnded = { [weak self] reason in
            guard let self, self.cameraOn else { return }
            print("[Session] Camera off: \(reason)")
            self.cameraOn = false
            self.confirm(reason)
        }

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.listenForFollowUp()
                        }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    // Only on a fresh start: redoing this on a reconnect (network blip while the
                    // phone is locked) cut the running mic, and iOS won't restart it in background.
                    if !self.speechManager.isMicRunning {
                        try? AudioSessionManager.shared.configureForVoiceChat()
                    }
                    self.startActiveFrameSource()
                    // Hands-free: with the wake word on, listen from the moment we connect
                    if self.config.wakeWordEnabled {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self, self.state == .idle, !self.speechManager.isListening else { return }
                            self.startListening()
                        }
                    }
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        speechManager.stopMic()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraOn = true
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
            if isConnected && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startListening()
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        guard cameraOn else {
            cameraManager.stop()
            rayBanManager.stop()
            frameSourceStatus = .disconnected
            return
        }
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening {
            speechManager.stopMic()
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening(attempt: Int = 1) {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            state = .listening
            errorMessage = nil
            if attempt > 1 { print("[Session] Mic back after \(attempt) attempts") }
        } catch {
            errorMessage = "Mic: \(error.localizedDescription)"
            if attempt <= 4 || attempt % 10 == 0 { print("[Session] Mic: \(error) (attempt \(attempt))") }
            // Route changes settle in a second or two. On screen, keep trying every 3 s:
            // another app (a call, Meta AI) can hold the mic, and Walt should come back
            // by itself when it lets go.
            let onScreen = UIApplication.shared.applicationState == .active
            if config.wakeWordEnabled, isConnected, attempt < 4 || onScreen {
                DispatchQueue.main.asyncAfter(deadline: .now() + (attempt < 4 ? 1.0 : 3.0)) { [weak self] in
                    guard let self, !self.speechManager.isListening else { return }
                    self.startListening(attempt: attempt + 1)
                }
            } else if config.wakeWordEnabled, UIApplication.shared.applicationState != .active {
                // Out of retries in background: the mic can only come back once the app is opened.
                // Speaking still works, so say it instead of going silently deaf.
                micNeedsForeground = true
                speechManager.speak("My mic stopped. Unlock your phone and open Walt.")
            }
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleSpokenUtterance(text)
            }
        }

        // Keep the wake word alive if recognition dies on its own
        speechManager.onListeningEnded = { [weak self] in
            Task { @MainActor in
                guard let self, self.isConnected, self.state == .listening else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
                if self.state == .listening, !self.speechManager.isListening { self.startListening() }
            }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.stopMic()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Spoken input passes the "Hey Walt" gate first. Typed input skips it (sendText).
    private func handleSpokenUtterance(_ text: String) async {
        guard config.wakeWordEnabled, Date() >= awakeUntil else {
            // One request per bare "Walt"; the window closes once it is used
            awakeUntil = .distantPast
            if handleLocalCommand(text) { return }
            await handleUserSpeech(text)
            return
        }
        switch WakeWord.match(text) {
        case .none:
            print("[Wake] Ignored (no wake word): \"\(text)\"")
            currentTranscription = ""
            startListening()
        case .wakeOnly:
            awakeUntil = Date().addingTimeInterval(min(config.wakeWordWindow, 8))
            transcript.append(TranscriptMessage(role: .assistant, text: "Yeah?"))
            state = .speaking
            speechManager.speak("Yeah?")
            observeSpeechCompletion()
        case .command(let command):
            if handleLocalCommand(command) { return }
            await handleUserSpeech(command)
        }
    }

    /// "Walter, camera on/off" is handled on the phone: instant, and never sent to Claude.
    private func handleLocalCommand(_ command: String) -> Bool {
        guard let cmd = CameraCommand.parse(command) else { return false }
        let turnOn: Bool
        switch cmd {
        case .on: turnOn = true
        case .off: turnOn = false
        case .toggle: turnOn = !cameraOn
        }

        currentTranscription = ""
        if turnOn {
            print("[Session] Voice command: camera on (\"\(command)\")")
            if activeFrameSource == .rayBan {
                cameraOn = true
                // Not streaming = whatever session exists is dead or stuck: start clean
                if !rayBanManager.isRunning { rayBanManager.stop() }
                startActiveFrameSource()
            } else {
                activeFrameSource = .rayBan   // didSet turns the camera on and starts it
            }
            confirm("Camera on")
        } else {
            print("[Session] Voice command: camera off (\"\(command)\")")
            cameraOn = false
            startActiveFrameSource()          // with cameraOn false this stops everything
            confirm("Camera off")
        }
        return true
    }

    private func confirm(_ phrase: String) {
        transcript.append(TranscriptMessage(role: .assistant, text: phrase))
        state = .speaking
        speechManager.speak(phrase)
        observeSpeechCompletion()
    }

    /// Strict mode: after Walt answers, the next request still needs "Walt".
    /// (Only a bare "Walt" opens a short window, so "Walt." ... "what is this" works.)
    private func listenForFollowUp() {
        startListening()
    }

    private func handleUserSpeech(_ text: String) async {
        guard !isProcessing else { return }
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraOn ? cameraManager.consumeFrame() : nil
            source = "iphone"
        case .rayBan:
            image = cameraOn ? rayBanManager.consumeFrame() : nil
            source = "rayban"
        }

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                self.listenForFollowUp()
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
