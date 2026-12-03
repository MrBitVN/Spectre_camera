import Foundation
import SwiftUI
import Combine
import AVFoundation
import Photos

public enum ScreenState {
    case camera
    case processing
    case result
    case gallery
}

public enum CaptureState {
    case idle
    case capturing
    case processing
    case result
    case error
}

private final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false

    func canAccept() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !inFlight
    }

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inFlight { return false }
        inFlight = true
        return true
    }

    func release() {
        lock.lock()
        inFlight = false
        lock.unlock()
    }
}

private actor CaptureFrameProcessor {
    private let blenderEngine = FrameBlenderEngine()
    private let videoWriter = CompanionVideoWriter()
    private var frameAligner: FrameAligner?
    private var hasInitializedBurst = false
    private var currentGeneration = 0

    func reset() async {
        currentGeneration += 1
        videoWriter.cancel()
        frameAligner?.reset()
        frameAligner = nil
        hasInitializedBurst = false
        await blenderEngine.reset()
    }

    func beginBurst(generation: Int) async {
        guard generation > currentGeneration else { return }
        currentGeneration = generation
        videoWriter.cancel()
        frameAligner?.reset()
        frameAligner = nil
        hasInitializedBurst = false
        await blenderEngine.reset()
    }

    func processFrame(
        generation: Int,
        image: UIImage,
        pixelBuffer: CVPixelBuffer,
        mode: LongExposureMode,
        saveVideo: Bool,
        isTripod: Bool
    ) async -> UIImage? {
        if generation > currentGeneration {
            await beginBurst(generation: generation)
        }
        guard generation == currentGeneration else { return nil }

        let imgWidth = Int(image.size.width)
        let imgHeight = Int(image.size.height)
        guard imgWidth > 0, imgHeight > 0 else { return nil }

        if !hasInitializedBurst {
            hasInitializedBurst = true
            await blenderEngine.start(mode: mode, width: imgWidth, height: imgHeight)
            frameAligner = FrameAligner(baseWidth: CGFloat(imgWidth), baseHeight: CGFloat(imgHeight))

            if saveVideo {
                let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
                let pbHeight = CVPixelBufferGetHeight(pixelBuffer)
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("spectreflow_\(Int(Date().timeIntervalSince1970)).mov")
                try? videoWriter.startWriting(outputURL: tempURL, width: pbWidth, height: pbHeight)
            }
        }

        let alignment = frameAligner?.align(image: image, pixelBuffer: pixelBuffer, isStableTripod: isTripod)
        let frameToBlend = alignment?.alignedImage ?? image

        _ = await blenderEngine.addFrame(image: frameToBlend)

        if saveVideo {
            videoWriter.appendPixelBuffer(pixelBuffer)
        }

        return frameToBlend
    }

    func finalize(saveVideo: Bool) async -> (image: UIImage?, videoURL: URL?) {
        let crop = frameAligner?.cropBounds
        let finalImage = await blenderEngine.finalizeResult(cropBounds: crop)
        var videoURL: URL? = nil
        if saveVideo {
            videoURL = await videoWriter.finishWriting()
        }
        return (finalImage, videoURL)
    }
}

@MainActor
public final class CameraViewModel: ObservableObject {
    public let cameraService = CameraService()
    public let stabilityDetector = MotionStabilityDetector()
    public let proManager = ProSubscriptionManager.shared
    public let photoRepository = PhotoRepository.shared
    private let frameProcessor = CaptureFrameProcessor()
    private nonisolated let sceneDetector = HeuristicSceneDetector()

    public private(set) var captureState: CaptureState = .idle
    @Published public var screenState: ScreenState = .camera
    @Published public var selectedMode: LongExposureMode = .auto
    @Published public var detectedMode: LongExposureMode = .motionBlur
    @Published public var selectedDuration: CaptureDuration = .sec3
    @Published public var settings: AppSettingsState = AppSettingsState()
    @Published public var showSettings: Bool = false
    @Published public var showOnboarding: Bool = false
    @Published public var showPermissionRationale: Bool = false
    @Published public var isLimitedAccess: Bool = false

    @Published public var processingMessage: String = ""
    @Published public var processingProgress: Float = 0.0
    @Published public var resultImage: UIImage? = nil
    @Published public var burstKeyframes: [UIImage] = []
    @Published public var companionVideoURL: URL? = nil
    @Published public var shareSheetPresented: Bool = false
    @Published public var hintMessage: String? = nil
    @Published public var exposureCompensation: Float = 0.0
    @Published public var lastSavedThumbnail: UIImage? = nil

    private nonisolated let frameGate = FrameGate()
    private var burstGeneration: Int = 0
    private var inFlightFrameTask: Task<Void, Never>? = nil
    private var effectiveModeAtCapture: LongExposureMode = .motionBlur
    private var hapticFeedback = UIImpactFeedbackGenerator(style: .medium)
    private var cancellables = Set<AnyCancellable>()

    public init() {
        setupSubscriptions()
        stabilityDetector.startMonitoring()
        checkCameraPermission()

        let seen = UserDefaults.standard.bool(forKey: "has_seen_onboarding")
        if !seen {
            self.showOnboarding = true
        }

        photoRepository.$latestThumbnail
            .receive(on: DispatchQueue.main)
            .sink { [weak self] thumb in
                self?.lastSavedThumbnail = thumb
            }
            .store(in: &cancellables)

        cameraService.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    private func setupSubscriptions() {
        cameraService.canAcceptFrame = { [weak self] in
            self?.frameGate.canAccept() ?? false
        }

        cameraService.onFrameCaptured = { [weak self] image, pixelBuffer in
            self?.enqueueCapturedFrame(image: image, pixelBuffer: pixelBuffer)
        }

        cameraService.onPreviewPixelBuffer = { [weak self] pixelBuffer in
            let stats = self?.sceneDetector.analyzePixelBuffer(pixelBuffer)
            guard let stats = stats, let mode = self?.sceneDetector.classifyScene(stats: stats) else { return }
            Task { @MainActor [weak self] in
                if self?.detectedMode != mode {
                    self?.detectedMode = mode
                }
            }
        }

        cameraService.onBurstComplete = { [weak self] in
            Task { @MainActor in
                self?.handleBurstCompleted()
            }
        }

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.handleAppBackgrounded()
            }
            .store(in: &cancellables)
    }

    public func dismissOnboarding() {
        UserDefaults.standard.set(true, forKey: "has_seen_onboarding")
        showOnboarding = false
    }

    public func openOnboarding() {
        showOnboarding = true
    }

    public func checkCameraPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraService.configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.cameraService.configure()
                    } else {
                        self?.showPermissionRationale = true
                    }
                }
            }
        case .denied, .restricted:
            showPermissionRationale = true
        @unknown default:
            break
        }

        // Check limited photo access
        let photoStatus = PhotoLibrarySaver.checkAuthorizationStatus()
        self.isLimitedAccess = (photoStatus == .limited)
    }

    private func handlePreviewPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let stats = sceneDetector.analyzePixelBuffer(pixelBuffer)
        let mode = sceneDetector.classifyScene(stats: stats)
        if self.detectedMode != mode {
            self.detectedMode = mode
        }
    }

    public func selectLens(_ factor: CGFloat) {
        cameraService.setZoomFactor(factor)
    }

    public func cycleLens() {
        let lenses = cameraService.supportedLenses
        guard !lenses.isEmpty else { return }
        let current = cameraService.currentZoom
        let currentIndex = lenses.firstIndex(where: { abs($0 - current) < 0.1 }) ?? 0
        let nextIndex = (currentIndex + 1) % lenses.count
        let nextZoom = lenses[nextIndex]
        selectLens(nextZoom)
    }

    public func setExposureCompensation(_ ev: Float) {
        exposureCompensation = ev
        cameraService.setExposureTargetBias(ev)
    }

    public func openResultViewer() {
        if photoRepository.photos.isEmpty {
            hintMessage = NSLocalizedString("no_photos_yet", comment: "No photos captured yet")
        } else {
            screenState = .gallery
        }
    }

    public func flipCamera() {
        cameraService.flipCamera()
    }

    public func shutterPressed() {
        guard captureState == .idle else { return }

        if selectedDuration.isProOnly && !proManager.isProUnlocked {
            hintMessage = String(format: NSLocalizedString("hint_pro_required", comment: ""), selectedDuration.rawValue)
            return
        }

        captureState = .capturing
        burstGeneration += 1
        let gen = burstGeneration
        triggerHaptic()
        hintMessage = nil
        burstKeyframes.removeAll()

        frameGate.release()

        effectiveModeAtCapture = (selectedMode == .auto) ? detectedMode : selectedMode

        Task {
            await frameProcessor.beginBurst(generation: gen)
        }

        cameraService.startBurst(maxDurationSeconds: selectedDuration.rawValue)
    }

    public func shutterReleased() {
        guard captureState == .capturing else { return }
        guard let elapsedMs = cameraService.stopBurst() else { return }

        if elapsedMs < 1000 {
            // Held less than minimum 1 second -> discard
            captureState = .idle
            cleanupCapture()
            screenState = .camera
            hintMessage = NSLocalizedString("hint_hold_longer", comment: "")
        } else {
            handleBurstCompleted()
        }
    }

    public func shutterCanceled() {
        cancelCapture()
    }

    public func cancelCapture() {
        guard captureState == .capturing || captureState == .processing else { return }
        cameraService.cancelBurst()
        captureState = .idle
        cleanupCapture()
        screenState = .camera
    }

    private func cleanupCapture() {
        inFlightFrameTask?.cancel()
        inFlightFrameTask = nil
        frameGate.release()
        burstKeyframes.removeAll()
        Task {
            await frameProcessor.reset()
        }
    }

    public func clearHintMessage() {
        hintMessage = nil
    }

    nonisolated private func enqueueCapturedFrame(image: UIImage, pixelBuffer: CVPixelBuffer) {
        guard frameGate.tryAcquire() else { return }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            defer {
                self.frameGate.release()
            }

            let (state, gen, mode, saveVideo, isTripod) = await MainActor.run {
                (
                    self.captureState,
                    self.burstGeneration,
                    self.effectiveModeAtCapture,
                    self.settings.saveCompanionVideo,
                    self.stabilityDetector.stabilityState == .stable
                )
            }
            guard state == .capturing else { return }

            if let blendedFrame = await self.frameProcessor.processFrame(
                generation: gen,
                image: image,
                pixelBuffer: pixelBuffer,
                mode: mode,
                saveVideo: saveVideo,
                isTripod: isTripod
            ) {
                await MainActor.run { [weak self] in
                    guard let self = self, self.captureState == .capturing else { return }
                    if self.burstKeyframes.count < 12 {
                        self.burstKeyframes.append(blendedFrame)
                    }
                }
            }
        }

        Task { @MainActor [weak self] in
            self?.inFlightFrameTask = task
        }
    }

    private func handleBurstCompleted() {
        guard captureState == .capturing else { return }
        captureState = .processing
        triggerHaptic()
        screenState = .processing
        processingMessage = NSLocalizedString("blending_frames", comment: "")
        processingProgress = 0.5

        let pendingTask = inFlightFrameTask
        let saveVideo = settings.saveCompanionVideo

        Task {
            await pendingTask?.value
            let output = await frameProcessor.finalize(saveVideo: saveVideo)

            if let finalImage = output.image {
                self.companionVideoURL = output.videoURL
                self.resultImage = finalImage
                self.processingProgress = 1.0
                self.screenState = .result
                self.captureState = .result
            } else {
                self.cleanupCapture()
                self.captureState = .idle
                self.screenState = .camera
                self.hintMessage = NSLocalizedString("hint_hold_longer", comment: "")
            }
        }
    }

    public func saveResult(image: UIImage, onSuccess: @escaping () -> Void, onError: @escaping (String) -> Void) {
        Task {
            do {
                try await PhotoLibrarySaver.saveImage(image, pairedVideoURL: companionVideoURL)
                await MainActor.run {
                    self.photoRepository.fetchPhotos()
                    self.screenState = .camera
                    self.resultImage = nil
                    self.captureState = .idle
                    onSuccess()
                }
            } catch {
                await MainActor.run {
                    onError(error.localizedDescription)
                }
            }
        }
    }

    public func saveVideoOnly(onSuccess: @escaping () -> Void, onError: @escaping (String) -> Void) {
        guard let url = companionVideoURL else { return }
        Task {
            do {
                try await PhotoLibrarySaver.saveVideo(url)
                onSuccess()
            } catch {
                onError(error.localizedDescription)
            }
        }
    }

    public func exportLoopingWallpaper(onSuccess: @escaping () -> Void, onError: @escaping (String) -> Void) {
        guard !burstKeyframes.isEmpty else {
            onError("No frames available")
            return
        }
        triggerHaptic()
        let frames = burstKeyframes
        Task {
            do {
                let loopURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("spectreflow_loop_\(Int(Date().timeIntervalSince1970)).mov")
                let generatedURL = try await CompanionVideoWriter.createLoopingVideo(from: frames, outputURL: loopURL)
                try await PhotoLibrarySaver.saveVideo(generatedURL)
                await MainActor.run {
                    onSuccess()
                }
            } catch {
                await MainActor.run {
                    onError(error.localizedDescription)
                }
            }
        }
    }

    public func discardResult() {
        cleanupCapture()
        captureState = .idle
        resultImage = nil
        burstKeyframes.removeAll()
        companionVideoURL = nil
        screenState = .camera
    }

    public func selectMode(_ mode: LongExposureMode) {
        guard !cameraService.isCapturing else { return }
        triggerHaptic()
        selectedMode = mode
    }

    public func selectDuration(_ duration: CaptureDuration) {
        guard !cameraService.isCapturing else { return }
        triggerHaptic()
        selectedDuration = duration
    }

    public func triggerHaptic() {
        guard settings.hapticsEnabled else { return }
        hapticFeedback.impactOccurred()
    }

    private func handleAppBackgrounded() {
        if cameraService.isCapturing {
            cancelCapture()
        }
    }
}
