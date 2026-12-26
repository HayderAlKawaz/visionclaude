import SwiftUI
import AVFoundation
import PhotosUI
import ARKit
import SceneKit

// MARK: - Anthropic Accent Color

extension Color {
    static let anthropicOrange = Color(red: 232/255, green: 123/255, blue: 53/255)
}

// MARK: - ContentView

struct ContentView: View {
    @StateObject private var viewModel = SessionViewModel()
    @State private var showSettings = false
    @State private var textInput = ""
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var confirmFinish = false
    @State private var showMeasure = false
    @State private var hasRequestedPermissions = false
    @State private var isTextFieldFocused = false
    @State private var showQuickActions = false
    @State private var quickActionsOpacity: Double = 0

    var body: some View {
        ZStack {
            // -- Camera Preview (edge-to-edge) --
            cameraLayer
                .ignoresSafeArea()

            // -- Subtle bottom gradient (replaces heavy overlay) --
            VStack {
                Spacer()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.6), .black.opacity(0.85)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: UIScreen.main.bounds.height * 0.55)
            }
            .ignoresSafeArea()

            // -- Top gradient for status bar legibility --
            VStack {
                LinearGradient(
                    colors: [.black.opacity(0.5), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 140)
                Spacer()
            }
            .ignoresSafeArea()

            // -- Content Layer --
            VStack(spacing: 0) {
                // -- Top Status Bar --
                topBar
                    .padding(.horizontal, 16)
                    .padding(.top, 4)

                // -- Mode Selector Bar --
                modeSelector
                    .padding(.top, 6)

                // -- Quick Actions (shown briefly on mode change) --
                if showQuickActions {
                    quickActionBar
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .opacity(quickActionsOpacity)
                        .transition(.opacity)
                }

                Spacer()

                // -- Transcript (slides up from bottom like iMessage) --
                if !viewModel.transcript.isEmpty {
                    TranscriptView(messages: viewModel.transcript)
                        .frame(maxHeight: UIScreen.main.bounds.height * 0.35)
                        .padding(.horizontal, 12)
                        .transition(.asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .opacity
                        ))
                }

                // -- Live Transcription --
                if !viewModel.currentTranscription.isEmpty {
                    liveTranscriptionBanner
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                // -- QR/Barcode Toast --
                if let toastMessage = viewModel.codeToastMessage,
                   let detectedCode = viewModel.codeToastDetectedCode {
                    codeToastBanner(message: toastMessage, code: detectedCode)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // -- Error Banner --
                if let error = viewModel.errorMessage {
                    errorBanner(error)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // -- Car Inspection --
                if viewModel.isInspectingCar {
                    inspectionBar
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                // -- Attached Photo --
                if let photo = viewModel.attachedPhoto {
                    attachedPhotoBanner(photo)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                }

                // -- Text Input --
                textInputBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                // -- Bottom Controls (frosted glass) --
                bottomControls
                    .padding(.top, 8)
                    .padding(.bottom, 8)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(
                config: $viewModel.config,
                activeFrameSource: $viewModel.activeFrameSource,
                isConnected: viewModel.isConnected,
                frameSourceStatus: viewModel.frameSourceStatus,
                rayBanManager: viewModel.rayBanManager,
                modeManager: viewModel.modeManager,
                onConnect: { Task { await viewModel.connect() } },
                onConnectGlasses: { Task { await viewModel.connectGlasses() } }
            )
        }
        .fullScreenCover(isPresented: $showMeasure, onDismiss: { viewModel.endMeasuring() }) {
            MeasureView { photo, measurement in
                viewModel.attach(photo, measurement: measurement)
            }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                viewModel.attachPhoto(data)
            }
        }
        .onTapGesture {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .animation(.easeInOut(duration: 0.25), value: viewModel.transcript.count)
        .animation(.easeInOut(duration: 0.2), value: viewModel.state)
        .animation(.easeInOut(duration: 0.2), value: viewModel.errorMessage != nil)
        .animation(.easeInOut(duration: 0.25), value: viewModel.codeToastMessage != nil)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .task {
            guard !hasRequestedPermissions else { return }
            hasRequestedPermissions = true
            // Connect even if the mic isn't allowed: typing and photos still work.
            _ = await viewModel.speechManager.requestAuthorization()
            await viewModel.speechManager.requestMicrophone()
            await viewModel.connect()
        }
    }

    // MARK: - Camera Layer

    @ViewBuilder
    private var cameraLayer: some View {
        if viewModel.activeFrameSource == .iPhone {
            CameraPreviewView(camera: viewModel.cameraManager)
        } else {
            ZStack {
                RayBanVideoView(rayBanManager: viewModel.rayBanManager)

                if viewModel.rayBanFrame == nil {
                    Color.black
                    VStack(spacing: 16) {
                        Image(systemName: "eyeglasses")
                            .font(.system(size: 52, weight: .thin))
                            .foregroundStyle(.linearGradient(
                                colors: [.anthropicOrange.opacity(0.6), .anthropicOrange.opacity(0.2)],
                                startPoint: .top, endPoint: .bottom
                            ))
                        if viewModel.frameSourceStatus.isConnected {
                            ProgressView()
                                .tint(.anthropicOrange)
                                .scaleEffect(1.1)
                            Text("Receiving stream...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(viewModel.frameSourceStatus.label)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Mode Selector

    private var modeSelector: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.modeManager.visibleModes) { mode in
                        modePill(mode)
                            .id(mode.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: viewModel.modeManager.activeMode.id) { _, newId in
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(newId, anchor: .center)
                }
                showQuickActionsTemporarily()
            }
        }
    }

    private func modePill(_ mode: VisionMode) -> some View {
        let isActive = viewModel.modeManager.activeMode.id == mode.id
        return Button {
            triggerHaptic(.light)
            viewModel.modeManager.setActiveMode(mode)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(mode.name)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(isActive ? .white : .white.opacity(0.75))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(isActive ? mode.swiftColor.opacity(0.85) : .white.opacity(0.1))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isActive ? mode.swiftColor : .clear,
                        lineWidth: isActive ? 1.5 : 0
                    )
            )
            .shadow(color: isActive ? mode.swiftColor.opacity(0.4) : .clear, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Quick Actions

    private var quickActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.modeManager.activeMode.quickActions, id: \.self) { action in
                    Button {
                        triggerHaptic(.light)
                        textInput = action
                        sendTextInput()
                    } label: {
                        Text(action)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                viewModel.modeManager.activeMode.swiftColor.opacity(0.3),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(.white.opacity(0.15), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func showQuickActionsTemporarily() {
        showQuickActions = true
        withAnimation(.easeIn(duration: 0.2)) {
            quickActionsOpacity = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            withAnimation(.easeOut(duration: 0.5)) {
                quickActionsOpacity = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                showQuickActions = false
            }
        }
    }

    // MARK: - Send

    private func sendTextInput() {
        let text = textInput
        textInput = ""
        triggerHaptic(.light)
        Task { await viewModel.sendText(text) }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            // Connection indicator
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.isConnected ? .green : .red)
                    .frame(width: 8, height: 8)
                    .shadow(color: viewModel.isConnected ? .green.opacity(0.5) : .red.opacity(0.5), radius: 4)

                Image(systemName: viewModel.connectionMode == .channel ? "bolt.fill" : "globe")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(viewModel.isConnected ? .white : .white.opacity(0.5))

                Image(systemName: viewModel.activeFrameSource.icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(frameSourceColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())

            // State pill
            HStack(spacing: 5) {
                stateIcon
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(stateColor)
                Text(viewModel.state.rawValue)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())

            if viewModel.isProcessing {
                ProgressView()
                    .tint(.anthropicOrange)
                    .scaleEffect(0.8)
            }

            Spacer()

            // Settings button
            Button {
                triggerHaptic(.light)
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
    }

    // MARK: - Live Transcription

    private var liveTranscriptionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color.anthropicOrange)
                .symbolEffect(.variableColor.iterative, isActive: true)

            Text(viewModel.currentTranscription)
                .font(.subheadline)
                .foregroundStyle(.white)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - QR/Barcode Toast

    private func codeToastBanner(message: String, code: DetectedCode) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "qrcode")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 2) {
                Text(code.type.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.green.opacity(0.8))
                Text(code.value)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }

            Spacer()

            // Copy button
            Button {
                triggerHaptic(.light)
                viewModel.copyCodeToClipboard(code)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.15), in: Circle())
            }

            // Send to Claude button
            Button {
                triggerHaptic(.medium)
                viewModel.sendCodeToChat(code)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(.green)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.green.opacity(0.3), lineWidth: 1)
                )
        )
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.white)

            Text(error)
                .font(.caption)
                .foregroundStyle(.white)
                .lineLimit(2)

            Spacer()

            Button {
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.2), in: Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Car Inspection

    private var inspectionBar: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    if let step = viewModel.currentInspectionStep {
                        Text("Step \(viewModel.inspectionStep + 1) of \(InspectionStep.all.count)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                        Text(step.title)
                            .font(.title3.weight(.bold))
                        Text(step.hint)
                            .font(.subheadline)
                    } else {
                        Text("All areas done")
                            .font(.title3.weight(.bold))
                        Text("Add any damage close-ups, then tap Finish.")
                            .font(.subheadline)
                    }
                }
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)

                Spacer(minLength: 8)

                Menu {
                    ForEach(InspectionStep.all.indices, id: \.self) { index in
                        Button("\(index + 1). \(InspectionStep.all[index].title)") {
                            viewModel.inspectionStep = index
                        }
                    }
                } label: {
                    Image(systemName: "list.number")
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Go to another step")
            }

            if viewModel.activeFrameSource == .iPhone {
                InspectionCameraControls(camera: viewModel.cameraManager, isAutoOn: $viewModel.isAutoPhotoOn)
            }

            HStack(spacing: 8) {
                if viewModel.currentInspectionStep != nil {
                    inspectionButton("Photo", icon: "camera.fill") { viewModel.takeInspectionPhoto() }
                    inspectionButton("Skip", icon: "forward.fill") { viewModel.inspectionStep += 1 }
                }
                inspectionButton("Damage", icon: "exclamationmark.triangle.fill") { viewModel.takeDamagePhoto() }
                inspectionButton("Finish", icon: "checkmark.circle.fill") { confirmFinish = true }
            }
            .disabled(viewModel.isTakingPhoto)
            .opacity(viewModel.isTakingPhoto ? 0.5 : 1)
        }
        .padding(12)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onChange(of: confirmFinish || showSettings) { _, isCovered in viewModel.isAutoPhotoPaused = isCovered }
        .confirmationDialog("Finish this inspection?", isPresented: $confirmFinish, titleVisibility: .visible) {
            Button("Finish and make the claim package") { viewModel.finishInspection() }
            Button("Keep going", role: .cancel) {}
        }
    }

    private func inspectionButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            triggerHaptic(.medium)
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(VisionMode.carInspection.swiftColor.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Attached Photo

    private func attachedPhotoBanner(_ photo: UIImage) -> some View {
        HStack(spacing: 10) {
            Image(uiImage: photo)
                .resizable()
                .scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(viewModel.attachedMeasurement.map { "Measured \($0). Ask your question." } ?? "Photo ready. Ask your question.")
                .font(.caption)
                .foregroundStyle(.white)

            Spacer()

            Button {
                viewModel.removeAttachedPhoto()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.2), in: Circle())
            }
            .accessibilityLabel("Remove photo")
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Text Input Bar

    private var textInputBar: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $pickedPhoto, matching: .images) {
                Image(systemName: "photo")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Choose a photo to ask about")

            if ARWorldTrackingConfiguration.isSupported {
                Button {
                    viewModel.beginMeasuring()
                    showMeasure = true
                } label: {
                    Image(systemName: "ruler")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Measure with the iPhone camera")
            }

            HStack(spacing: 8) {
                TextField("Message...", text: $textInput, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .tint(.anthropicOrange)
                    .onSubmit { sendTextInput() }

                if !textInput.isEmpty {
                    Button(action: sendTextInput) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundColor(Color.anthropicOrange)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .animation(.easeInOut(duration: 0.15), value: textInput.isEmpty)
    }

    // MARK: - Bottom Controls

    private var bottomControls: some View {
        HStack(spacing: 0) {
            // Reset button
            Button {
                triggerHaptic(.medium)
                Task { await viewModel.resetConversation() }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 18, weight: .medium))
                    Text("Reset")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.65))
                .frame(maxWidth: .infinity)
            }

            // Mic button (prominent center)
            Button {
                triggerHaptic(viewModel.state == .speaking ? .rigid : .medium)
                if viewModel.state == .speaking {
                    viewModel.interruptSpeaking()
                } else if viewModel.isConnected {
                    viewModel.toggleListening()
                } else {
                    Task { await viewModel.connect() }
                }
            } label: {
                ZStack {
                    // Outer pulse ring for listening state
                    if viewModel.state == .listening {
                        Circle()
                            .stroke(Color.red.opacity(0.3), lineWidth: 3)
                            .frame(width: 82, height: 82)
                            .scaleEffect(viewModel.state == .listening ? 1.15 : 1.0)
                            .opacity(viewModel.state == .listening ? 0 : 1)
                            .animation(
                                .easeOut(duration: 1.2).repeatForever(autoreverses: false),
                                value: viewModel.state
                            )
                    }

                    // Main button
                    Circle()
                        .fill(micButtonGradient)
                        .frame(width: 72, height: 72)
                        .shadow(color: micButtonColor.opacity(0.4), radius: 12, y: 4)

                    if viewModel.isProcessing {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.1)
                    } else {
                        Image(systemName: micButtonIcon)
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
            }
            .frame(maxWidth: .infinity)

            // Source toggle
            Button {
                triggerHaptic(.light)
                viewModel.activeFrameSource = viewModel.activeFrameSource == .iPhone ? .rayBan : .iPhone
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: viewModel.activeFrameSource.icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(frameSourceColor)
                        .contentTransition(.symbolEffect(.replace))
                    Text(viewModel.activeFrameSource == .iPhone ? "iPhone" : "Glasses")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(
            .ultraThinMaterial,
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .padding(.horizontal, 12)
    }

    // MARK: - Helpers

    @ViewBuilder
    private var stateIcon: some View {
        switch viewModel.state {
        case .disconnected: Image(systemName: "wifi.slash")
        case .idle: Image(systemName: "checkmark")
        case .listening: Image(systemName: "waveform")
        case .thinking: Image(systemName: "brain")
        case .speaking: Image(systemName: "speaker.wave.2.fill")
        }
    }

    private var stateColor: Color {
        switch viewModel.state {
        case .disconnected: return .red
        case .idle: return .green
        case .listening: return .anthropicOrange
        case .thinking: return .yellow
        case .speaking: return .blue
        }
    }

    private var micButtonColor: Color {
        switch viewModel.state {
        case .listening: return .red
        case .thinking: return .anthropicOrange
        case .speaking: return .blue
        default: return viewModel.isConnected ? .anthropicOrange : .gray
        }
    }

    private var micButtonGradient: LinearGradient {
        let base = micButtonColor
        return LinearGradient(
            colors: [base, base.opacity(0.8)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var micButtonIcon: String {
        switch viewModel.state {
        case .listening: return "mic.fill"
        case .thinking: return "ellipsis"
        case .speaking: return "stop.fill"
        case .disconnected: return "wifi.slash"
        default: return "mic"
        }
    }

    private var frameSourceColor: Color {
        switch viewModel.frameSourceStatus {
        case .connected: return .green
        case .connecting: return .yellow
        case .error: return .red
        default: return .white.opacity(0.5)
        }
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

// MARK: - Camera Preview (iPhone AVCaptureSession)

/// Zoom and light for close-ups. Tapping the picture focuses.
private struct InspectionCameraControls: View {
    @ObservedObject var camera: CameraManager
    @Binding var isAutoOn: Bool

    private var advice: String? {
        switch camera.shotAdvice {
        case .moveToNext: "Move to the area above. The photo is automatic."
        case .holdStill: "Hold still"
        case .findText: "Move closer until the letters are easy to read"
        case .glare: "Glare. Move a little to one side."
        case .dark: "Too dark. Turn on the light or move."
        case .take: "Got it"
        case nil: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let advice {
                Label(advice, systemImage: camera.shotAdvice == .take ? "checkmark.circle.fill" : "camera.viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.yellow)
            }
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            control(isOn: isAutoOn) { isAutoOn.toggle() } label: { Text("Auto") }
                .accessibilityLabel("Automatic photos")
            ForEach([1, 2, 4], id: \.self) { zoom in
                control(isOn: camera.zoom == CGFloat(zoom)) { camera.setZoom(CGFloat(zoom)) } label: {
                    Text("\(zoom)x")
                }
                .accessibilityLabel("Zoom \(zoom) times")
            }
            control(isOn: camera.isLightOn) { camera.toggleLight() } label: {
                Image(systemName: camera.isLightOn ? "flashlight.on.fill" : "flashlight.off.fill")
            }
            .accessibilityLabel("Light")
        }
    }

    private func control<Content: View>(isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) {
            label()
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isOn ? .black : .white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(isOn ? Color.yellow : Color.white.opacity(0.2), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let camera: CameraManager

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = camera.captureSession
        view.previewLayer.videoGravity = .resizeAspectFill
        view.camera = camera
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        uiView.previewLayer.session = camera.captureSession
    }

    class PreviewContainerView: UIView {
        let previewLayer = AVCaptureVideoPreviewLayer()
        weak var camera: CameraManager?
        private var zoomBeforePinch: CGFloat = 1

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.addSublayer(previewLayer)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.cancelsTouchesInView = false
            addGestureRecognizer(tap)
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched)))
        }

        @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
            if pinch.state == .began { zoomBeforePinch = camera?.zoom ?? 1 }
            camera?.setZoom(zoomBeforePinch * pinch.scale)
        }

        @objc private func tapped(_ tap: UITapGestureRecognizer) {
            let point = tap.location(in: self)
            camera?.focus(at: previewLayer.captureDevicePointConverted(fromLayerPoint: point))

            // Show where it focused.
            let mark = UIView(frame: CGRect(x: point.x - 36, y: point.y - 36, width: 72, height: 72))
            mark.layer.borderColor = UIColor.systemYellow.cgColor
            mark.layer.borderWidth = 2
            mark.layer.cornerRadius = 8
            mark.isUserInteractionEnabled = false
            addSubview(mark)
            UIView.animate(withDuration: 0.3, delay: 0.7, animations: { mark.alpha = 0 }) { _ in mark.removeFromSuperview() }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            previewLayer.frame = bounds
        }
    }
}

// MARK: - Ray-Ban Video Feed (high-performance UIImageView renderer)

struct RayBanVideoView: UIViewRepresentable {
    let rayBanManager: RayBanManager

    func makeUIView(context: Context) -> RayBanVideoUIView {
        let view = RayBanVideoUIView()
        view.manager = rayBanManager
        return view
    }

    func updateUIView(_ uiView: RayBanVideoUIView, context: Context) {
        // Manager reference stays the same — frames push via observation
    }

    class RayBanVideoUIView: UIView {
        private let imageView = UIImageView()
        private var displayLink: CADisplayLink?
        weak var manager: RayBanManager? {
            didSet { startDisplayLink() }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            addSubview(imageView)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            imageView.frame = bounds
        }

        private func startDisplayLink() {
            displayLink?.invalidate()
            displayLink = CADisplayLink(target: self, selector: #selector(updateFrame))
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
            displayLink?.add(to: .main, forMode: .common)
        }

        @objc private func updateFrame() {
            guard let manager else { return }
            // Read latestImage directly — UIKit image view swap is near-zero cost
            Task { @MainActor in
                if let image = manager.latestImage {
                    self.imageView.image = image
                }
            }
        }

        override func removeFromSuperview() {
            displayLink?.invalidate()
            displayLink = nil
            super.removeFromSuperview()
        }
    }
}

// MARK: - Measure Tool

/// Measures between two tapped points with the iPhone camera. The glasses can't do this: they send
/// video without depth.
struct MeasureView: View {
    let onUse: (UIImage, String) -> Void

    @StateObject private var measurer = Measurer()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            MeasureCameraView(measurer: measurer)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack {
                    Button("Close") { dismiss() }
                    Spacer()
                    Button("Clear") { measurer.clear() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.black.opacity(0.6))

                Text(measurer.message)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))

                Spacer()

                if let measurement = measurer.measurement {
                    Button("Ask Claude about this") {
                        onUse(measurer.sceneView.snapshot(), measurement)
                        dismiss()
                    }
                    .font(.headline)
                    .buttonStyle(.borderedProminent)
                    .tint(.anthropicOrange)
                    .controlSize(.large)
                }
            }
            .padding()
        }
        .onAppear { measurer.start() }
        .onDisappear { measurer.stop() }
    }
}

private struct MeasureCameraView: UIViewRepresentable {
    let measurer: Measurer

    func makeUIView(context: Context) -> ARSCNView { measurer.sceneView }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

@MainActor
final class Measurer: NSObject, ObservableObject {
    private static let startMessage = "Move the phone slowly over the surface, then tap one end."

    let sceneView = ARSCNView(frame: .zero)
    @Published private(set) var measurement: String?
    @Published private(set) var message = Measurer.startMessage

    private var points: [SCNVector3] = []
    private var nodes: [SCNNode] = []

    override init() {
        super.init()
        sceneView.automaticallyUpdatesLighting = true
        sceneView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTap(_:))))
    }

    func start() {
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        // Phones with LiDAR measure curved surfaces, such as car panels, far better.
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            configuration.sceneReconstruction = .mesh
        }
        sceneView.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        sceneView.session.pause()
    }

    func clear() {
        nodes.forEach { $0.removeFromParentNode() }
        nodes = []
        points = []
        measurement = nil
        message = Self.startMessage
    }

    @objc private func didTap(_ gesture: UITapGestureRecognizer) {
        if points.count == 2 { clear() }

        let location = gesture.location(in: sceneView)
        guard let query = sceneView.raycastQuery(from: location, allowing: .estimatedPlane, alignment: .any),
              let hit = sceneView.session.raycast(query).first else {
            message = "Can't find the surface there. Move closer, or move the phone slowly, and tap again."
            return
        }

        let position = hit.worldTransform.columns.3
        let point = SCNVector3(position.x, position.y, position.z)
        points.append(point)
        addDot(at: point)

        guard points.count == 2 else {
            message = "Now tap the other end."
            return
        }
        addLine(from: points[0], to: points[1])
        let text = Self.describe(meters: Self.distance(points[0], points[1]))
        measurement = text
        message = "About \(text)"
    }

    private func addDot(at point: SCNVector3) {
        let sphere = SCNSphere(radius: 0.003)
        sphere.firstMaterial = Self.material()
        let node = SCNNode(geometry: sphere)
        node.position = point
        add(node)
    }

    private func addLine(from start: SCNVector3, to end: SCNVector3) {
        let source = SCNGeometrySource(vertices: [start, end])
        let element = SCNGeometryElement(indices: [Int32(0), Int32(1)], primitiveType: .line)
        let line = SCNGeometry(sources: [source], elements: [element])
        line.firstMaterial = Self.material()
        add(SCNNode(geometry: line))
    }

    private func add(_ node: SCNNode) {
        sceneView.scene.rootNode.addChildNode(node)
        nodes.append(node)
    }

    private static func material() -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(Color.anthropicOrange)
        material.lightingModel = .constant
        material.readsFromDepthBuffer = false
        return material
    }

    private static func distance(_ a: SCNVector3, _ b: SCNVector3) -> Double {
        let dx = Double(a.x - b.x), dy = Double(a.y - b.y), dz = Double(a.z - b.z)
        return (dx * dx + dy * dy + dz * dz).squareRoot()
    }

    static func describe(meters: Double) -> String {
        String(format: "%.1f inches (%.1f cm)", meters / 0.0254, meters * 100)
    }
}
