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

    // DAT SDK
    // A DeviceSession is the connection to the glasses; a Camera is attached to it once it has
    // started, and the camera owns the video stream.
    private var deviceSelector: AutoDeviceSelector?
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var attachCameraTask: Task<Void, Never>?

    /// The user has selected the glasses as the frame source. Stays true through a dropped
    /// session so streaming resumes when the glasses come back.
    private var wantsStream = false
    /// `DeviceSession.stop()` was called and `.stopped` hasn't arrived yet.
    private var isSessionStopping = false
    /// `start()` was called while the old session was still shutting down.
    private var restartAfterStop = false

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
        startMonitoringDevices()
        registrationTask = Task { @MainActor [weak self] in
            for await state in wearables.registrationStateStream() {
                guard let self else { return }
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                    self.openSessionIfReady()
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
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
        }
    }

    /// Tracks which glasses are available. Creating a session throws `.noEligibleDevice` until the
    /// SDK has found a pair, so `start()` waits on this rather than failing right after launch.
    private func startMonitoringDevices() {
        let selector = AutoDeviceSelector(wearables: Wearables.shared)
        deviceSelector = selector
        deviceMonitorTask = Task { @MainActor [weak self] in
            for await deviceId in selector.activeDeviceStream() {
                guard let self else { return }
                let wasActive = self.hasActiveDevice
                self.hasActiveDevice = deviceId != nil
                if let deviceId {
                    self.glassesName = Wearables.shared.deviceForIdentifier(deviceId)?.nameOrId() ?? "Meta Glasses"
                    // Only on a new connection, so a failing session can't retry in a loop.
                    if !wasActive {
                        print("[RayBan] Device active")
                        self.openSessionIfReady()
                    }
                } else {
                    self.glassesName = "Not Connected"
                    print("[RayBan] No active device")
                }
            }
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
        wantsStream = true

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState.description)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            if currentState != .registering {
                Task { await register() }
            }
            return
        }

        if let session = deviceSession {
            // The SDK allows one session at a time: reopen once the old one has finished stopping.
            // Otherwise a session is already running or starting, so there is nothing to do.
            if isSessionStopping || session.state == .stopping || session.state == .stopped {
                restartAfterStop = true
                connectionStatus = .connecting
            }
            return
        }

        connectionStatus = .connecting
        openSessionIfReady()
    }

    func stop() {
        wantsStream = false
        restartAfterStop = false
        endSession()
        connectionStatus = .disconnected
    }

    // MARK: - Device Session

    private func openSessionIfReady() {
        guard wantsStream, isRegistered, deviceSession == nil, let selector = deviceSelector else { return }
        guard selector.activeDevice != nil else {
            print("[RayBan] Waiting for glasses...")
            connectionStatus = .connecting
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")
        do throws(DeviceSessionError) {
            let session = try Wearables.shared.createSession(deviceSelector: selector)
            deviceSession = session
            // Subscribe before start() so no transition is missed.
            observeSession(session)
            try session.start()
        } catch {
            print("[RayBan] Session failed to start: \(error.description)")
            releaseSession()
            connectionStatus = .error(message(for: error))
        }
    }

    private func observeSession(_ session: DeviceSession) {
        let id = ObjectIdentifier(session)
        session.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handleSessionState(state, sessionID: id) }
        }.store(in: sessionTokens)
        session.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in self?.handleSessionError(error, sessionID: id) }
        }.store(in: sessionTokens)
    }

    private func isCurrentSession(_ id: ObjectIdentifier) -> Bool {
        deviceSession.map { ObjectIdentifier($0) } == id
    }

    private func handleSessionState(_ state: DeviceSessionState, sessionID: ObjectIdentifier) {
        guard isCurrentSession(sessionID) else { return }
        print("[RayBan] Session: \(state.description)")
        switch state {
        case .started:
            attachCameraIfNeeded()
        case .stopped:
            sessionDidStop()
        case .idle, .starting, .paused, .stopping:
            break
        }
    }

    private func handleSessionError(_ error: DeviceSessionError, sessionID: ObjectIdentifier) {
        guard isCurrentSession(sessionID), !isSessionStopping else { return }
        print("[RayBan] Session error: \(error.description)")
        // A compatibility warning only; the session carries on.
        if error == .dwaOutOfStuRange { return }
        connectionStatus = .error(message(for: error))
    }

    /// Stops the stream and the session. Cleanup finishes when the SDK reports `.stopped`.
    private func endSession() {
        releaseCamera()
        guard let session = deviceSession, !isSessionStopping else { return }
        isSessionStopping = true
        session.stop()

        // Don't stay stuck if `.stopped` never arrives.
        let id = ObjectIdentifier(session)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.isCurrentSession(id), self.isSessionStopping else { return }
            print("[RayBan] Timed out waiting for the session to stop")
            self.sessionDidStop()
        }
    }

    private func sessionDidStop() {
        releaseCamera()
        releaseSession()

        if restartAfterStop {
            restartAfterStop = false
            openSessionIfReady()
        } else if case .error = connectionStatus {
            // Leave the reason on screen.
        } else {
            connectionStatus = .disconnected
        }
    }

    private func releaseSession() {
        sessionTokens.clear()
        deviceSession = nil
        isSessionStopping = false
    }

    // MARK: - Camera Stream

    /// Adds the camera to a started session, asking for camera permission first if needed.
    private func attachCameraIfNeeded() {
        guard let session = deviceSession, camera == nil, attachCameraTask == nil else { return }
        let id = ObjectIdentifier(session)

        attachCameraTask = Task { @MainActor [weak self] in
            var failure: String?
            do {
                let wearables = Wearables.shared
                var status = try await wearables.checkPermissionStatus(.camera)
                if status != .granted, !Task.isCancelled {
                    print("[RayBan] Requesting camera permission (will open Meta AI)...")
                    status = try await wearables.requestPermission(.camera)
                }
                if status != .granted {
                    failure = "Camera permission denied. Grant in Meta AI app."
                }
            } catch {
                failure = error.localizedDescription
            }

            // A cancelled task's session is gone, and a newer task may own `attachCameraTask`.
            guard let self, !Task.isCancelled, self.isCurrentSession(id) else { return }
            self.attachCameraTask = nil

            if let failure {
                print("[RayBan] Permission error: \(failure)")
                self.connectionStatus = .error(failure)
                self.endSession()
            } else if session.state == .started {
                self.startStream(on: session)
            }
            // Otherwise the session paused meanwhile; `.started` brings us back here.
        }
    }

    private func startStream(on session: DeviceSession) {
        // 504x896 @ 15fps. Video travels over Bluetooth Classic, and the SDK drops quality when
        // the link can't keep up, so a modest request gives Claude sharper frames.
        let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
        do throws(DeviceSessionError) {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Couldn't open the glasses camera. Try again.")
                endSession()
                return
            }
            camera = newCamera
            // Subscribe before start() so no transition is missed.
            observeStream(newCamera.stream, cameraID: ObjectIdentifier(newCamera))
            newCamera.stream.start()
        } catch {
            print("[RayBan] Couldn't add camera: \(error.description)")
            connectionStatus = .error(message(for: error))
            endSession()
        }
    }

    private func observeStream(_ stream: MWDATCamera.Stream, cameraID: ObjectIdentifier) {
        stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in self?.handleStreamState(state, cameraID: cameraID) }
        }.store(in: streamTokens)

        stream.videoFramePublisher.listen { [weak self] frame in
            guard let image = frame.makeUIImage() else { return }
            Task { @MainActor [weak self] in self?.handleFrame(image, cameraID: cameraID) }
        }.store(in: streamTokens)

        stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in self?.handleStreamError(error, cameraID: cameraID) }
        }.store(in: streamTokens)
    }

    private func isCurrentCamera(_ id: ObjectIdentifier) -> Bool {
        camera.map { ObjectIdentifier($0) } == id
    }

    private func handleStreamState(_ state: StreamState, cameraID: ObjectIdentifier) {
        guard isCurrentCamera(cameraID) else { return }
        print("[RayBan] Stream: \(state)")
        switch state {
        case .streaming:
            isRunning = true
            connectionStatus = .connected
        case .waitingForDevice, .starting, .paused:
            connectionStatus = .connecting
            // Don't let Claude answer from a picture taken before the pause.
            latestFrame = nil
        case .stopping:
            break
        case .stopped:
            // The stream ended by itself. Close the session too, so the next start() is clean.
            endSession()
        }
    }

    private func handleFrame(_ image: UIImage, cameraID: ObjectIdentifier) {
        guard isCurrentCamera(cameraID) else { return }

        // Always update preview
        latestImage = image
        frameCount += 1

        // Throttle JPEG for Claude
        let now = Date()
        if now.timeIntervalSince(lastCaptureTime) >= frameInterval {
            lastCaptureTime = now
            if let jpegData = image.jpegData(compressionQuality: jpegQuality) {
                latestFrame = jpegData
                print("[RayBan] Captured JPEG frame (\(jpegData.count) bytes)")
            }
        }
    }

    private func handleStreamError(_ error: StreamError, cameraID: ObjectIdentifier) {
        guard isCurrentCamera(cameraID) else { return }
        print("[RayBan] Stream error: \(error.description)")
        connectionStatus = .error(message(for: error))
    }

    private func releaseCamera() {
        attachCameraTask?.cancel()
        attachCameraTask = nil
        streamTokens.clear()
        camera?.stop() // also stops its stream
        camera = nil
        isRunning = false
        latestFrame = nil
        latestImage = nil
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
    }

    // MARK: - Error Formatting

    private func message(for error: DeviceSessionError) -> String {
        switch error {
        case .noEligibleDevice: return "Glasses not found. Power on and open hinges."
        case .notRegistered: return "Tap 'Connect Glasses' in Settings to register with Meta AI first"
        case .deviceNotWorn: return "Put your glasses on to start streaming."
        case .datAppOnTheGlassesUpdateRequired: return "Your glasses need an update. Open the Meta AI app to install it."
        default: return error.localizedDescription
        }
    }

    private func message(for error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        default: return error.localizedDescription
        }
    }
}
