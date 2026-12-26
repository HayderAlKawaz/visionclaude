import Foundation
import AVFoundation
import CoreMotion
import UIKit
import Vision

// MARK: - Detected Code Model

struct DetectedCode: Equatable {
    let type: String
    let value: String
    let timestamp: Date

    static func == (lhs: DetectedCode, rhs: DetectedCode) -> Bool {
        lhs.type == rhs.type && lhs.value == rhs.value
    }
}

// MARK: - Shot Judge

/// What the camera should wait for before taking a photo by itself.
struct ShotRequest: Equatable {
    enum Text { case plate, vin }
    var text: Text?
    /// Off for glass, where the light only adds glare.
    var allowsLight = true
}

struct ShotSample {
    /// Average brightness of each part of the picture, 0 to 1.
    var grid: [Float]
    /// Share of the middle of the picture that is blown out to white.
    var glare: Float
    /// How fast the phone is turning, in radians per second.
    var rotation: Double
    var isFocusing: Bool

    var brightness: Float { grid.isEmpty ? 0 : grid.reduce(0, +) / Float(grid.count) }

    func difference(from other: [Float]) -> Float {
        guard !grid.isEmpty, grid.count == other.count else { return 1 }
        return zip(grid, other).reduce(0) { $0 + abs($1.0 - $1.1) } / Float(grid.count)
    }
}

enum ShotAdvice: Equatable {
    case moveToNext, holdStill, findText, glare, dark, take
}

/// Decides when the picture is good enough to take.
struct ShotJudge {
    static let glareLimit: Float = 0.03
    static let darkLimit: Float = 0.12
    private static let steadyTime = 1.0
    /// A sky or a white car can always look like glare, so don't wait for a perfect shot forever.
    private static let patience = 4.0

    private var reference: [Float]?
    private var previous: [Float]?
    private var hasMoved: Bool
    private var steadySince: Double?

    /// After a photo, the phone has to move before the next one, or it would take the same picture again.
    init(mustMoveFirst: Bool) {
        hasMoved = !mustMoveFirst
    }

    /// `hasText` is only asked for once the phone is steady, because reading text is slow.
    mutating func judge(_ sample: ShotSample, at time: Double, hasText: () -> Bool) -> ShotAdvice {
        defer { previous = sample.grid }
        if reference == nil { reference = sample.grid }
        if !hasMoved, sample.rotation > 0.7 || sample.difference(from: reference ?? []) > 0.1 { hasMoved = true }
        guard hasMoved else { return .moveToNext }

        guard sample.rotation < 0.15, let previous, sample.difference(from: previous) < 0.03 else {
            steadySince = nil
            return .holdStill
        }
        let since = steadySince ?? time
        steadySince = since
        let wait = time - since
        guard wait >= Self.steadyTime / 2 else { return .holdStill }
        guard hasText() else { return .findText }
        if wait < Self.patience {
            if sample.glare > Self.glareLimit { return .glare }
            if sample.brightness < Self.darkLimit { return .dark }
            if sample.isFocusing { return .holdStill }
        }
        return wait >= Self.steadyTime ? .take : .holdStill
    }
}

/// The search for the next photo. Used only on the camera's processing queue.
private final class ShotSearch: @unchecked Sendable {
    var request: ShotRequest?
    var judge = ShotJudge(mustMoveFirst: false)
    var lastSampleTime = 0.0
    var lastTextTime = 0.0
    var sawText = false
}

// MARK: - Camera Manager

class CameraManager: NSObject, ObservableObject, FrameSource {
    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0
    @Published var lastDetectedCode: DetectedCode?
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var isLightOn = false
    /// What to do for a good photo, while the camera is waiting for one.
    @Published private(set) var shotAdvice: ShotAdvice?
    var onBestShot: (@MainActor () -> Void)?

    let sourceType: FrameSourceType = .iPhone

    let captureSession = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private var camera: AVCaptureDevice?
    /// The zoom factor that looks like "1x". It's 2 on iPhones that start from the ultra-wide lens.
    private var normalZoom: CGFloat = 1
    private var photoDelegate: PhotoCaptureDelegate?
    private let motion = CMMotionManager()
    private var isLightAutomatic = false
    private var exposureBias: Float = 0

    private let search = ShotSearch()
    private let imageContext = CIContext()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let processingQueue = DispatchQueue(label: "camera.processing")
    private let metadataQueue = DispatchQueue(label: "camera.metadata")
    private var lastCaptureTime: Date = .distantPast
    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var isConfigured = false

    // QR/Barcode debounce
    private var lastCodeValue: String?
    private var lastCodeTime: Date = .distantPast
    private let codeDebounceInterval: TimeInterval = 3.0

    // Supported barcode types
    private let supportedCodeTypes: [AVMetadataObject.ObjectType] = [
        .qr,
        .ean13,
        .ean8,
        .code128,
        .code39,
        .upce,
        .pdf417,
        .aztec,
        .dataMatrix
    ]

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    func start() throws {
        guard !isRunning else { return }

        if !isConfigured {
            captureSession.beginConfiguration()
            // Use 1080p for sharp preview
            captureSession.sessionPreset = .hd1920x1080

            // Clear any existing inputs/outputs
            for input in captureSession.inputs {
                captureSession.removeInput(input)
            }
            for output in captureSession.outputs {
                captureSession.removeOutput(output)
            }

            // The multi-lens cameras come first: they switch to the macro lens by themselves up close.
            let lenses: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera]
            guard let camera = lenses.lazy.compactMap({ AVCaptureDevice.default($0, for: .video, position: .back) }).first,
                  let input = try? AVCaptureDeviceInput(device: camera) else {
                captureSession.commitConfiguration()
                throw CameraError.noCameraAvailable
            }

            // Set 30fps on the camera device
            do {
                try camera.lockForConfiguration()
                camera.activeVideoMinFrameDuration = CMTimeMake(value: 1, timescale: 30)
                camera.activeVideoMaxFrameDuration = CMTimeMake(value: 1, timescale: 30)
                // Enable auto-focus for clarity
                if camera.isFocusModeSupported(.continuousAutoFocus) {
                    camera.focusMode = .continuousAutoFocus
                }
                // Enable auto-exposure
                if camera.isExposureModeSupported(.continuousAutoExposure) {
                    camera.exposureMode = .continuousAutoExposure
                }
                camera.unlockForConfiguration()
            } catch {
                print("[Camera] Could not configure device: \(error)")
            }

            if captureSession.canAddInput(input) {
                captureSession.addInput(input)
            }

            // Video output for frame capture
            videoOutput.setSampleBufferDelegate(self, queue: processingQueue)
            videoOutput.alwaysDiscardsLateVideoFrames = true
            // Request high-quality pixel format
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]

            if captureSession.canAddOutput(videoOutput) {
                captureSession.addOutput(videoOutput)
                // Frames otherwise arrive sideways when the phone is held upright.
                if let connection = videoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                if let connection = videoOutput.connection(with: .video), connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .standard
                }
            }

            if captureSession.canAddOutput(photoOutput) {
                captureSession.addOutput(photoOutput)
                // Combines several exposures, which keeps detail in glare and shadows and steadies the photo.
                photoOutput.maxPhotoQualityPrioritization = .quality
            }

            // Metadata output for QR/barcode detection
            if captureSession.canAddOutput(metadataOutput) {
                captureSession.addOutput(metadataOutput)
                metadataOutput.setMetadataObjectsDelegate(self, queue: metadataQueue)
                // Only set types that the output actually supports
                let available = metadataOutput.availableMetadataObjectTypes
                let desired = supportedCodeTypes.filter { available.contains($0) }
                metadataOutput.metadataObjectTypes = desired
                print("[Camera] QR/Barcode detection enabled for: \(desired.map { $0.rawValue })")
            }

            captureSession.commitConfiguration()
            self.camera = camera
            setUpPhotos(camera)
            isConfigured = true
        }

        connectionStatus = .connecting
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.captureSession.startRunning()
            DispatchQueue.main.async {
                self?.isRunning = true
                self?.connectionStatus = .connected
                print("[Camera] Started — capturing frames every \(self?.frameInterval ?? 1)s")
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isLightOn = false // iOS turns it off with the camera
        captureSession.stopRunning()
        isRunning = false
        connectionStatus = .disconnected
    }

    // MARK: - Photos

    private func setUpPhotos(_ camera: AVCaptureDevice) {
        // About 12 megapixels: enough for a chip in the glass, and quick to send. Only sizes the
        // camera lists are allowed, and any other crashes.
        let sizes = camera.activeFormat.supportedMaxPhotoDimensions.sorted { $0.pixels < $1.pixels }
        if let size = sizes.last(where: { $0.pixels <= 13_000_000 }) ?? sizes.first {
            photoOutput.maxPhotoDimensions = size
            print("[Camera] Photos are \(size.width)x\(size.height)")
        }
        if camera.deviceType != .builtInWideAngleCamera, let wide = camera.virtualDeviceSwitchOverVideoZoomFactors.first {
            normalZoom = CGFloat(truncating: wide)
        }
        setZoom(zoom)
    }

    /// Takes a full-resolution photo, upright, as JPEG. Returns nil if the camera isn't ready.
    @MainActor
    func takePhoto() async -> Data? {
        guard captureSession.isRunning, photoDelegate == nil,
              let connection = photoOutput.connection(with: .video), connection.isActive else { return nil }

        // Give autofocus a moment, or close-ups come out soft.
        for _ in 0..<10 where camera?.isAdjustingFocus == true {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard photoDelegate == nil, captureSession.isRunning, connection.isActive else { return nil }

        let angle: CGFloat
        switch UIDevice.current.orientation {
        case .landscapeLeft: angle = 0
        case .landscapeRight: angle = 180
        default: angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }

        let settings = AVCapturePhotoSettings()
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        settings.photoQualityPrioritization = .quality
        let data: Data? = await withCheckedContinuation { continuation in
            let delegate = PhotoCaptureDelegate { continuation.resume(returning: $0) }
            photoDelegate = delegate
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
        photoDelegate = nil

        guard let data else { return nil }
        // Turn the pixels themselves, because the report and the zoom tool ignore the rotation tag.
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let photo = UIImage(data: data) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let size = CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale)
            return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { _ in
                photo.draw(in: CGRect(origin: .zero, size: size))
            }
        }.value
    }

    /// 1 is the normal view, 2 is twice as close.
    func setZoom(_ value: CGFloat) {
        zoom = min(max(value, 1), 8)
        withCamera { camera in
            camera.videoZoomFactor = min(max(zoom * normalZoom, camera.minAvailableVideoZoomFactor), camera.maxAvailableVideoZoomFactor)
        }
    }

    func toggleLight() {
        isLightAutomatic = false
        setLight(!isLightOn)
    }

    private func setLight(_ on: Bool) {
        withCamera { camera in
            guard on != isLightOn, camera.hasTorch, camera.isTorchAvailable, camera.isTorchModeSupported(.on) else { return }
            camera.torchMode = on ? .on : .off
            isLightOn = on
        }
    }

    // MARK: - Automatic Photos

    /// Waits for a good picture, then calls onBestShot once. Pass nil to stop.
    @MainActor
    func waitForShot(_ request: ShotRequest?, mustMoveFirst: Bool) {
        shotAdvice = nil
        if request == nil {
            motion.stopDeviceMotionUpdates()
            setExposureBias(0)
        } else if motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 0.05
            motion.startDeviceMotionUpdates()
        }
        if isLightAutomatic, request?.allowsLight != true {
            isLightAutomatic = false
            setLight(false)
        }
        processingQueue.async { [search] in
            search.request = request
            search.judge = ShotJudge(mustMoveFirst: mustMoveFirst)
            search.sawText = false
        }
    }

    /// Runs on processingQueue.
    private func lookForShot(in pixels: CVPixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let request = search.request, now - search.lastSampleTime >= 0.12, let picture = Self.measure(pixels) else { return }
        search.lastSampleTime = now

        let rate = motion.deviceMotion?.rotationRate
        let sample = ShotSample(
            grid: picture.grid,
            glare: picture.glare,
            rotation: rate.map { ($0.x * $0.x + $0.y * $0.y + $0.z * $0.z).squareRoot() } ?? 0,
            isFocusing: camera?.isAdjustingFocus == true
        )
        let advice = search.judge.judge(sample, at: now) {
            guard let text = request.text else { return true }
            if now - search.lastTextTime >= 0.5 {
                search.lastTextTime = now
                search.sawText = Self.hasText(text, in: pixels)
            }
            return search.sawText
        }
        if advice == .take { search.request = nil }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.motion.isDeviceMotionActive || !self.motion.isDeviceMotionAvailable else { return }
            if self.shotAdvice != advice { self.shotAdvice = advice }
            self.fixLight(sample, allowsLight: request.allowsLight)
            if advice == .take { self.onBestShot?() }
        }
    }

    /// Darkens the picture a little at a time while part of it is blown out, and lights up a dark one.
    private func fixLight(_ sample: ShotSample, allowsLight: Bool) {
        if sample.glare > ShotJudge.glareLimit, exposureBias > -1.5 {
            setExposureBias(exposureBias - 0.1)
        } else if exposureBias < 0, sample.glare < ShotJudge.glareLimit / 6 {
            setExposureBias(min(0, exposureBias + 0.05))
        }
        if allowsLight, !isLightOn, exposureBias == 0, sample.brightness < ShotJudge.darkLimit {
            setLight(true)
            isLightAutomatic = isLightOn
        }
    }

    private func setExposureBias(_ bias: Float) {
        guard bias != exposureBias else { return }
        withCamera { camera in
            camera.setExposureTargetBias(min(max(bias, camera.minExposureTargetBias), camera.maxExposureTargetBias))
            exposureBias = bias
        }
    }

    /// Brightness in a 16 by 16 grid, and how much of the middle is pure white.
    private nonisolated static func measure(_ pixels: CVPixelBuffer) -> (grid: [Float], glare: Float)? {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), row = CVPixelBufferGetBytesPerRow(pixels)
        let cells = 16, perCell = 8, side = cells * perCell
        var grid = [Float](repeating: 0, count: cells * cells)
        var white = 0, middle = 0
        for y in 0..<side {
            for x in 0..<side {
                let pixel = bytes + (y * height / side) * row + (x * width / side) * 4 // blue, green, red
                grid[(y / perCell) * cells + x / perCell] += Float(pixel[1])
                if x >= side / 5, x < side * 4 / 5, y >= side / 5, y < side * 4 / 5 {
                    middle += 1
                    if min(pixel[0], pixel[1], pixel[2]) >= 250 { white += 1 }
                }
            }
        }
        return (grid.map { $0 / Float(perCell * perCell * 255) }, Float(white) / Float(middle))
    }

    private nonisolated static func hasText(_ text: ShotRequest.Text, in pixels: CVPixelBuffer) -> Bool {
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        return (request.results ?? []).contains { line in
            let read = (line.topCandidates(1).first?.string ?? "").uppercased().filter { $0.isLetter || $0.isNumber }
            guard read.contains(where: \.isNumber) else { return false }
            return text == .vin ? read.count >= 17 : (5...8).contains(read.count)
        }
    }

    /// Focuses on a point of the preview. Without this, the camera often focuses through a windshield.
    func focus(at point: CGPoint) {
        withCamera { camera in
            if camera.isFocusPointOfInterestSupported, camera.isFocusModeSupported(.continuousAutoFocus) {
                camera.focusPointOfInterest = point
                camera.focusMode = .continuousAutoFocus
            }
            if camera.isExposurePointOfInterestSupported, camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposurePointOfInterest = point
                camera.exposureMode = .continuousAutoExposure
            }
        }
    }

    private func withCamera(_ change: (AVCaptureDevice) -> Void) {
        guard let camera else { return }
        do {
            try camera.lockForConfiguration()
            change(camera)
            camera.unlockForConfiguration()
        } catch {
            print("[Camera] Could not change the camera: \(error)")
        }
    }

    func consumeFrame() -> Data? {
        // Return latest frame but DON'T nil it — keep it available
        // until a new frame replaces it
        let frame = latestFrame
        if frame != nil {
            print("[Camera] Consuming frame (\(frame!.count) bytes)")
        } else {
            print("[Camera] No frame available to consume")
        }
        return frame
    }
}

// MARK: - Photo Capture

private extension CMVideoDimensions {
    var pixels: Int { Int(width) * Int(height) }
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Data?) -> Void
    private var data: Data?

    init(completion: @escaping (Data?) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { print("[Camera] Photo failed: \(error)") }
        data = error == nil ? photo.fileDataRepresentation() : nil
    }

    // Always called last, exactly once.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        completion(data)
    }
}

// MARK: - Video Frame Capture

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lookForShot(in: imageBuffer)

        let now = Date()
        guard now.timeIntervalSince(lastCaptureTime) >= frameInterval else { return }
        lastCaptureTime = now

        let ciImage = CIImage(cvPixelBuffer: imageBuffer)
        guard let cgImage = imageContext.createCGImage(ciImage, from: ciImage.extent) else { return }

        let uiImage = UIImage(cgImage: cgImage)
        guard let jpegData = uiImage.jpegData(compressionQuality: jpegQuality) else { return }

        DispatchQueue.main.async { [weak self] in
            self?.latestFrame = jpegData
            self?.latestImage = uiImage
            self?.frameCount += 1
        }
    }
}

// MARK: - QR/Barcode Metadata Detection

extension CameraManager: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let metadataObject = metadataObjects.first,
              let readableObject = metadataObject as? AVMetadataMachineReadableCodeObject,
              let stringValue = readableObject.stringValue else { return }

        let now = Date()
        let codeType = readableObject.type.rawValue

        // Debounce: skip if same code detected within the debounce window
        if stringValue == lastCodeValue && now.timeIntervalSince(lastCodeTime) < codeDebounceInterval {
            return
        }

        lastCodeValue = stringValue
        lastCodeTime = now

        let detected = DetectedCode(
            type: codeType,
            value: stringValue,
            timestamp: now
        )

        print("[Camera] Detected \(codeType): \(stringValue.prefix(100))")

        DispatchQueue.main.async { [weak self] in
            self?.lastDetectedCode = detected
            // Haptic feedback on detection
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }
}

// MARK: - Camera Error

enum CameraError: LocalizedError {
    case noCameraAvailable

    var errorDescription: String? {
        switch self {
        case .noCameraAvailable:
            return "No camera available on this device"
        }
    }
}
