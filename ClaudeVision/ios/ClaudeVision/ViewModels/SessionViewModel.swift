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
            let wasListening = speechManager.isListening
            speechManager.setLanguage(config.speechLanguage)
            if wasListening && !speechManager.isListening { startListening() }
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // A photo from the library, sent with the next question in place of the camera view
    @Published private(set) var attachedPhoto: UIImage?
    /// The size measured in the attached photo, if it came from the Measure tool.
    @Published private(set) var attachedMeasurement: String?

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
    private var micRetryTask: Task<Void, Never>?
    /// The mic failed to start, and should be tried again when the app is next on screen.
    private var micNeedsRestart = false
    private var listeningStartedAt = Date.distantPast
    private var quickStops = 0
    private var resumeID: UUID?

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        setupAutoPhoto()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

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

                // Don't talk over the user: they can read this reply, and their next words are sent.
                if self.speechManager.isUserTalking {
                    self.state = .listening
                    return
                }
                if !self.speechManager.isWaitingForInterruption { self.listenForInterruption() }

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url, text: text) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.startListening()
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
                if status.hasPrefix("retake:") {
                    self.retake(area: String(status.dropFirst("retake:".count)))
                } else if status == "listening" {
                    // Claude has nothing to say, so stop waiting for a reply.
                    self.isProcessing = false
                    guard self.state == .thinking else { return }
                    if self.speechManager.isUserTalking {
                        self.state = .listening
                    } else {
                        self.startListening()
                    }
                } else if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    self.startActiveFrameSource()
                    if !self.isMicOff { self.startListening() }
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
        micRetryTask?.cancel()
        speechManager.stopListening()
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
        cameraManager.stop()
        rayBanManager.stop()
        AudioSessionManager.shared.usesGlasses = activeFrameSource == .rayBan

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
            if isConnected && !isMicOff && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startListening()
                }
            }
        } else if isConnected, !isMicOff, state == .listening || state == .idle {
            startListening() // on the iPhone's mic
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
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

    /// The user turned the mic off, so don't turn it on again by itself.
    private var isMicOff = false

    func toggleListening() {
        micRetryTask?.cancel()
        isMicOff = state != .thinking && speechManager.isListening
        if state == .thinking {
            // Stop waiting for the reply and take a new question.
            isProcessing = false
            startListening()
        } else if speechManager.isListening {
            speechManager.stopListening()
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening() {
        micRetryTask?.cancel()
        micRetryTask = nil
        guard speechManager.isAllowed else {
            speechManager.stopListening()
            state = .idle
            errorMessage = "The mic isn't allowed. On your iPhone, open Settings, then VisionClaude, and turn on Microphone and Speech Recognition."
            return
        }
        guard let error = tryStartListening() else { return }

        // iOS won't start the mic while another app is on screen, and it can fail for a moment while
        // the glasses' Bluetooth audio changes over. Try again before reporting it.
        state = .idle
        micNeedsRestart = true
        print("[Session] Mic failed to start, retrying: \(error.localizedDescription)")
        micRetryTask = Task { @MainActor [weak self] in
            var lastError = error
            for delay in [0.5, 1.0, 2.0] {
                try? await Task.sleep(for: .seconds(delay))
                // Leave it if something else has started meanwhile.
                guard let self, !Task.isCancelled, self.isConnected, self.state == .idle else { return }
                guard let retryError = self.tryStartListening() else { return }
                lastError = retryError
            }
            self?.speechManager.stopListening()
            self?.errorMessage = "The microphone couldn't start. Keep VisionClaude on screen, end any calls, then tap the mic. (\((lastError as NSError).code))"
        }
    }

    /// Keeps the mic on while Claude thinks and speaks, so the user can cut in. Claude carries on if
    /// the mic can't start.
    private func listenForInterruption() {
        guard bridge.mode == .channel else { return }
        do {
            try speechManager.startListening(forInterruption: true)
            listeningStartedAt = Date()
        } catch {
            speechManager.stopListening()
            print("[Session] Can't listen for interruptions: \(error.localizedDescription)")
        }
    }

    /// Speech recognition stops by itself after a silence. Start it again, unless it keeps failing.
    private func resumeListening() {
        quickStops = Date().timeIntervalSince(listeningStartedAt) < 3 ? quickStops + 1 : 0
        guard quickStops < 4 else {
            quickStops = 0
            if state == .listening { state = .idle }
            return
        }
        let id = UUID()
        resumeID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.resumeID == id, self.isConnected, !self.speechManager.isListening else { return }
            switch self.state {
            case .listening: self.startListening()
            case .thinking, .speaking: self.listenForInterruption()
            case .idle, .disconnected: break
            }
        }
    }

    /// Returns the error if the microphone couldn't start.
    private func tryStartListening() -> Error? {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            listeningStartedAt = Date()
            micNeedsRestart = false
            state = .listening
            errorMessage = nil
            return nil
        } catch {
            return error
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleUserSpeech(text)
            }
        }

        speechManager.onInterruption = { [weak self] in
            guard let self, self.state == .speaking else { return }
            print("[Session] User cut in")
            self.state = .listening
            self.speechManager.stopSpeaking()
        }
        speechManager.onListeningEnded = { [weak self] in self?.resumeListening() }

        speechManager.setPauseThreshold(config.speechPauseThreshold)
        speechManager.setLanguage(config.speechLanguage)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, self.micNeedsRestart, self.isConnected, self.state == .idle else { return }
                self.startListening()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.micRetryTask?.cancel()
                self?.speechManager.stopListening()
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

    private func handleUserSpeech(_ text: String, photo: Data? = nil) async {
        // Claude Code takes follow-ups while it's thinking. The gateway answers one at a time.
        guard !isProcessing || bridge.mode == .channel else { return }
        if state == .listening, InterruptionFilter.isOnlyStop(text) {
            startListening()
            return
        }
        if photo == nil, InspectionCommand.isStart(text) {
            // Back to the license plate, which opens a new folder.
            inspectionStep = 0
            modeManager.setActiveMode(.carInspection)
        }
        speechManager.stopSpeaking()
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = [modeManager.activeMode.systemPrompt, config.speechLanguage.replyInstruction]
            .compactMap { $0 }
            .joined(separator: " ")
        var fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Use the attached photo if there is one, otherwise the latest frame
        var image: Data?
        let source: String
        if let photo {
            image = photo
            source = "iphone"
        } else if let photo = attachedPhoto {
            attachedPhoto = nil
            image = photo.jpegData(compressionQuality: 0.85)
            source = "iphone"
            if let measurement = attachedMeasurement {
                fullText = "[The image is from the phone's measuring tool. The distance between the two orange dots is about \(measurement).]\n" + fullText
            } else {
                fullText = "[The image is a photo the user picked from their photo library, not the live camera view.]\n" + fullText
            }
            attachedMeasurement = nil
        } else {
            switch activeFrameSource {
            case .iPhone:
                // Inspection photos are kept as a record, so send them in better quality.
                image = isInspectingCar
                    ? cameraManager.latestImage?.jpegData(compressionQuality: 0.9)
                    : cameraManager.consumeFrame()
                source = "iphone"
            case .rayBan:
                image = isInspectingCar
                    ? rayBanManager.latestImage?.jpegData(compressionQuality: 0.9)
                    : rayBanManager.consumeFrame()
                source = "rayban"
            }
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
            if isProcessing { listenForInterruption() }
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

    var isInspectingCar: Bool { modeManager.activeMode == .carInspection }

    // MARK: - Car Inspection

    /// The next photo to take. Past the last step, the walk around the car is done.
    @Published var inspectionStep = UserDefaults.standard.integer(forKey: "VisionClaude_InspectionStep") {
        didSet {
            // Keeps the place if the app closes halfway around the car.
            UserDefaults.standard.set(inspectionStep, forKey: "VisionClaude_InspectionStep")
            if inspectionStep != oldValue { cameraManager.setZoom(currentInspectionStep?.zoom ?? 1) }
            updateAutoPhoto()
        }
    }
    /// Takes each photo by itself when the picture is steady, sharp and well lit.
    @Published var isAutoPhotoOn = true {
        didSet { updateAutoPhoto() }
    }
    /// Set while something covers the camera.
    var isAutoPhotoPaused = false {
        didSet { if isAutoPhotoPaused != oldValue { updateAutoPhoto() } }
    }
    @Published private(set) var isTakingPhoto = false

    var currentInspectionStep: InspectionStep? {
        InspectionStep.all.indices.contains(inspectionStep) ? InspectionStep.all[inspectionStep] : nil
    }

    private func setupAutoPhoto() {
        cameraManager.onBestShot = { [weak self] in
            guard let self, self.isConnected, !self.isTakingPhoto, self.attachedPhoto == nil else {
                self?.updateAutoPhoto()
                return
            }
            self.takeInspectionPhoto()
        }
        modeManager.$activeMode
            .map { $0 == .carInspection }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] inspecting in
                guard let self else { return }
                self.cameraManager.setZoom(inspecting ? self.currentInspectionStep?.zoom ?? 1 : 1)
                self.updateAutoPhoto()
            }
            .store(in: &cancellables)
    }

    private func updateAutoPhoto() {
        let step = isAutoPhotoOn && !isAutoPhotoPaused && isInspectingCar ? currentInspectionStep : nil
        cameraManager.waitForShot(step?.shot, mustMoveFirst: inspectionStep > 0)
    }

    /// Claude looked at a photo and it isn't good enough.
    private func retake(area: String) {
        guard isInspectingCar, let index = InspectionStep.all.firstIndex(where: { $0.area == area }) else { return }
        inspectionStep = index
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private var hasPhotoToSend: Bool {
        if attachedPhoto != nil { return true }
        return activeFrameSource == .iPhone ? cameraManager.latestImage != nil : rayBanManager.latestImage != nil
    }

    /// The server reads these messages, so keep their wording the same as in server.ts.
    func takeInspectionPhoto() {
        guard let step = currentInspectionStep else { return }
        sendInspectionPhoto("Inspection photo: \(step.area).") { [weak self] in self?.inspectionStep += 1 }
    }

    func takeDamagePhoto() {
        // The step moves on after its photo, so damage is usually on the one just taken.
        let area = InspectionStep.all[min(max(inspectionStep - 1, 0), InspectionStep.all.count - 1)].area
        sendInspectionPhoto("Damage photo: near the \(area). Record it with an approximate cost.")
    }

    private func sendInspectionPhoto(_ message: String, onTaken: @escaping () -> Void = {}) {
        guard !isTakingPhoto, checkReadyForPhoto() else { return }
        isTakingPhoto = true
        Task {
            // The glasses and photos already attached go through as they are.
            var photo: Data?
            if attachedPhoto == nil, activeFrameSource == .iPhone { photo = await cameraManager.takePhoto() }
            isTakingPhoto = false
            onTaken()
            updateAutoPhoto()
            await handleUserSpeech(message, photo: photo)
        }
    }

    func finishInspection() {
        inspectionStep = 0
        Task { await sendText("Finish the inspection and make the claim package.") }
    }

    private func checkReadyForPhoto() -> Bool {
        guard isConnected, hasPhotoToSend else {
            errorMessage = isConnected ? "No picture from the camera yet. Wait a moment and try again." : "Not connected to the Mac."
            return false
        }
        return true
    }

    // MARK: - Attached Photo

    /// Attaches a library photo to the next question, scaled down to a size Claude can use in full.
    func attachPhoto(_ data: Data?) {
        guard let data, let photo = UIImage(data: data), photo.size.width > 0, photo.size.height > 0 else {
            errorMessage = "Couldn't open that photo. Try another one."
            return
        }
        attach(photo, measurement: nil)
    }

    func attach(_ photo: UIImage, measurement: String?) {
        let maxSide: CGFloat = 2000
        let pixels = CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale)
        let ratio = min(1, maxSide / max(pixels.width, pixels.height))
        let size = CGSize(width: (pixels.width * ratio).rounded(), height: (pixels.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        attachedPhoto = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            photo.draw(in: CGRect(origin: .zero, size: size))
        }
        attachedMeasurement = measurement
    }

    func removeAttachedPhoto() {
        attachedPhoto = nil
        attachedMeasurement = nil
    }

    // MARK: - Measure Tool

    /// The Measure tool needs the iPhone camera to itself.
    func beginMeasuring() {
        cameraManager.stop()
    }

    func endMeasuring() {
        if activeFrameSource == .iPhone { switchFrameSource() }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                self.startListening()
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
        isProcessing = false
        if state == .thinking || state == .speaking { startListening() }
    }
}
