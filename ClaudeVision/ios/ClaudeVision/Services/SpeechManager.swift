import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    /// Pass keepMicOn while listening: switching to playback only would cut off the microphone.
    func play(data: Data, keepMicOn: Bool, completion: @escaping () -> Void) {
        self.completion = completion

        do {
            if !keepMicOn {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try session.setActive(true)
            }

            player = try AVAudioPlayer(data: data)
            player?.delegate = self
            player?.play()
        } catch {
            print("[AudioPlayer] Error: \(error)")
            completion()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        completion?()
        completion = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.completion?()
            self.completion = nil
        }
    }
}

// MARK: - Interruption Filter

/// Picks out the user's words from what the microphone hears while Claude is busy. The mic can pick
/// up Claude's own voice, so words that match the reply being read aloud are ignored.
enum InterruptionFilter {
    private static let stopWords: Set<String> = ["stop", "wait", "pause", "قف", "توقف", "وقف", "انتظر", "لحظة"]

    private static func normalize(_ word: String) -> String {
        String(word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && !CharacterSet.nonBaseCharacters.contains($0) })
    }

    private static func words(in text: String) -> [(original: String, key: String)] {
        text.split(whereSeparator: \.isWhitespace)
            .map { (String($0), normalize(String($0))) }
            .filter { !$0.1.isEmpty }
    }

    /// The user's words, or nil if there aren't enough to be sure they're talking.
    static func userSpeech(in heard: String, whileSaying spoken: String) -> String? {
        let heard = words(in: heard)
        let reply = words(in: spoken).map(\.key)
        let replyWords = Set(reply)
        let replyPairs = Set(zip(reply, reply.dropFirst()).map { "\($0) \($1)" })

        func isNew(_ i: Int) -> Bool { !replyWords.contains(heard[i].key) }
        func isPair(_ i: Int) -> Bool {
            i >= 0 && i + 1 < heard.count && replyPairs.contains("\(heard[i].key) \(heard[i + 1].key)")
        }

        for i in heard.indices where isNew(i) {
            let newNearby = (i..<min(i + 4, heard.count)).filter(isNew).count
            guard newNearby >= 2 || stopWords.contains(heard[i].key) else { continue }
            // Include common words just before, such as "is the", unless they came from the reply.
            var start = i
            while start > 0, !isPair(start - 1), !isPair(start - 2) { start -= 1 }
            return heard[start...].map(\.original).joined(separator: " ")
        }
        return nil
    }

    /// True for "stop" or "wait" alone: the user wants quiet, not an answer.
    static func isOnlyStop(_ text: String) -> Bool {
        let keys = words(in: text).map(\.key)
        return !keys.isEmpty && keys.allSatisfy(stopWords.contains)
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false

    // STT
    private var speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: SpeechLanguage.english.localeIdentifier))
    private(set) var language: SpeechLanguage = .english
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()
    private var appleUtterance: (utterance: ObjectIdentifier, speechID: Int)?

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?

    // Talking over Claude
    /// The user started talking while Claude was thinking or speaking.
    var onInterruption: (() -> Void)?
    /// Listening ended by itself, for example after a long silence.
    var onListeningEnded: (() -> Void)?
    /// True while listening for an interruption, rather than for the user's turn.
    private(set) var isWaitingForInterruption = false
    private var replyBeingSpoken = ""
    /// Change with each start, so that late callbacks from an earlier one are ignored.
    private var listeningID = 0
    private var speechID = 0

    /// The user is partway through saying something.
    var isUserTalking: Bool { isListening && !transcribedText.isEmpty }

    override init() {
        super.init()
        appleSynthesizer.delegate = self

        // The engine stops by itself when the audio route changes, such as when Bluetooth connects.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, !self.audioEngine.isRunning else { return }
                self.stopListening()
                self.onListeningEnded?()
            }
        }
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    /// Sets the language to listen for, and stops listening if it changed: call startListening() to
    /// carry on in the new one. Replies are read in whatever language they're written in.
    func setLanguage(_ newLanguage: SpeechLanguage) {
        guard newLanguage != language else { return }
        if isListening { stopListening() }
        language = newLanguage
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: newLanguage.localeIdentifier))
        print("[Speech] Language: \(newLanguage.localeIdentifier)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    func requestMicrophone() async {
        _ = await AVAudioApplication.requestRecordPermission()
    }

    /// Without the microphone permission, the mic seems to work but hears only silence.
    var isAllowed: Bool {
        AVAudioApplication.shared.recordPermission != .denied && SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    /// Pass forInterruption to listen without stopping Claude's speech: only clear speech from the
    /// user then counts.
    func startListening(forInterruption: Bool = false) throws {
        // Stop any current speech first, then wait for audio session to settle
        if isSpeaking && !forInterruption {
            stopSpeaking()
            // Give audio session time to transition before reconfiguring
            Thread.sleep(forTimeInterval: 0.15)
        }
        stopListening()
        isWaitingForInterruption = forInterruption
        if !isSpeaking { replyBeingSpoken = "" }

        // Reconfigure audio session for recording
        try? AudioSessionManager.shared.configureForVoiceChat()

        // Reset audio engine to pick up current route (iPhone mic vs Bluetooth)
        audioEngine.reset()

        guard let speechRecognizer, speechRecognizer.isAvailable else {
            throw NSError(domain: "SpeechManager", code: -2,
                         userInfo: [NSLocalizedDescriptionKey: "\(language.displayName) speech recognition isn't available right now. Check your internet connection."])
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        if speechRecognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        // Use the node's ACTUAL output format — this adapts to whatever
        // audio route is active (iPhone mic = 48kHz, Bluetooth HFP = 16kHz)
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        // Guard against zero-channel format (happens during route transitions)
        guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
            throw NSError(domain: "SpeechManager", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again"])
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()

        let id = listeningID
        recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, id == self.listeningID else { return }
                if let result {
                    self.handleHeard(result.bestTranscription.formattedString)
                    if result.isFinal { self.handleFinalResult() }
                }
                // Handling a final result may have stopped listening already.
                if error != nil, id == self.listeningID {
                    self.stopListening()
                    self.onListeningEnded?()
                }
            }
        }

        isListening = true
        transcribedText = ""
    }

    private func handleHeard(_ heard: String) {
        if isWaitingForInterruption {
            guard let speech = InterruptionFilter.userSpeech(in: heard, whileSaying: replyBeingSpoken) else { return }
            isWaitingForInterruption = false
            transcribedText = speech
            onInterruption?()
        } else if replyBeingSpoken.isEmpty {
            transcribedText = heard
        } else {
            // Carrying on after an interruption: what was heard still starts with Claude's voice.
            transcribedText = InterruptionFilter.userSpeech(in: heard, whileSaying: replyBeingSpoken) ?? transcribedText
        }
        resetSilenceTimer()
    }

    func stopListening() {
        listeningID += 1
        isWaitingForInterruption = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleSpeechPause() }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        stopListening()
        if text.isEmpty {
            onListeningEnded?()
        } else {
            onSpeechPause?(text)
        }
    }

    // MARK: - TTS

    /// Marks the start of a new reply, replacing any still being read.
    private func beginSpeaking(_ text: String) -> Int {
        speechID += 1
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        replyBeingSpoken = text
        isSpeaking = true
        return speechID
    }

    private func finishSpeaking(_ id: Int) {
        guard id == speechID else { return }
        isSpeaking = false
        onSpeechFinished?()
    }

    func speak(_ text: String) {
        let id = beginSpeaking(text)

        if let client = elevenLabsClient {
            speakWithElevenLabs(client, text: text, id: id)
        } else {
            speakWithApple(text, id: id)
        }
    }

    func stopSpeaking() {
        speechID += 1
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS)
    func playRemoteAudio(url: URL, text: String, completion: @escaping () -> Void) {
        let id = beginSpeaking(text)
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard id == self.speechID else { return }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    self.isSpeaking = false
                    completion()
                    return
                }
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data, keepMicOn: self.isListening) { [weak self] in
                    Task { @MainActor in
                        guard let self, id == self.speechID else { return }
                        self.isSpeaking = false
                        print("[Speech] Remote audio playback finished")
                        completion()
                    }
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                guard id == self.speechID else { return }
                self.isSpeaking = false
                completion()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String, id: Int) {
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                guard id == speechID else { return }
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData, keepMicOn: isListening) { [weak self] in
                    Task { @MainActor in
                        self?.finishSpeaking(id)
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                guard id == speechID else { return }
                print("[Speech] Falling back to Apple TTS...")
                speakWithApple(text, id: id)
            }
        }
    }

    private func speakWithApple(_ text: String, id: Int) {
        let utterance = AVSpeechUtterance(string: text)
        appleUtterance = (ObjectIdentifier(utterance), id)
        utterance.voice = appleVoice(for: SpeechLanguage.dominant(in: text))
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        appleSynthesizer.speak(utterance)
    }

    private func appleVoice(for language: SpeechLanguage) -> AVSpeechSynthesisVoice? {
        let installed = AVSpeechSynthesisVoice.speechVoices()
        switch language {
        case .english:
            // Downloaded voices are enhanced or premium. Otherwise use the system default.
            let best = installed
                .filter { $0.language == "en-US" && $0.quality != .default }
                .max { $0.quality.rawValue < $1.quality.rawValue }
            return best ?? AVSpeechSynthesisVoice(language: "en-US")
        case .arabic:
            // Apple's Arabic voice is "ar-001" or "ar-SA" depending on the iOS version.
            let best = installed
                .filter { $0.language == "ar" || $0.language.hasPrefix("ar-") }
                .max { $0.quality.rawValue < $1.quality.rawValue }
            return best ?? AVSpeechSynthesisVoice(language: language.localeIdentifier)
        }
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        endUtterance(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        endUtterance(ObjectIdentifier(utterance))
    }

    private nonisolated func endUtterance(_ utterance: ObjectIdentifier) {
        Task { @MainActor in
            guard let current = self.appleUtterance, current.utterance == utterance else { return }
            self.finishSpeaking(current.speechID)
        }
    }
}
