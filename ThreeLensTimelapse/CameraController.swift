import Foundation
import AVFoundation
import UIKit

enum CaptureError: LocalizedError {
    case cannotAddInput
    case cannotAddOutput
    case noVideoConnection
    case noPhotoData

    var errorDescription: String? {
        switch self {
        case .cannotAddInput: return "无法添加摄像头输入"
        case .cannotAddOutput: return "无法添加照片输出"
        case .noVideoConnection: return "摄像头连接未就绪"
        case .noPhotoData: return "未取到照片数据"
        }
    }
}

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Result<Data, Error>) -> Void
    private var photoData: Data?
    private var finished = false

    init(completion: @escaping (Result<Data, Error>) -> Void) {
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            finish(.failure(CaptureError.noPhotoData))
            return
        }
        photoData = data
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        if let photoData {
            finish(.success(photoData))
        } else {
            finish(.failure(CaptureError.noPhotoData))
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        completion(result)
    }
}

final class CaptureWorker {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "ThreeLensTimelapse.capture.session")
    private var currentInput: AVCaptureDeviceInput?
    private var outputAdded = false
    private var pendingDelegates: [Int64: PhotoCaptureDelegate] = [:]

    func switchTo(device: AVCaptureDevice) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.currentInput?.device.uniqueID == device.uniqueID {
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    continuation.resume()
                    return
                }

                self.session.beginConfiguration()
                if let oldInput = self.currentInput {
                    self.session.removeInput(oldInput)
                    self.currentInput = nil
                }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    guard self.session.canAddInput(input) else {
                        self.session.commitConfiguration()
                        continuation.resume(throwing: CaptureError.cannotAddInput)
                        return
                    }
                    self.session.addInput(input)
                    self.currentInput = input

                    if !self.outputAdded {
                        guard self.session.canAddOutput(self.photoOutput) else {
                            self.session.commitConfiguration()
                            continuation.resume(throwing: CaptureError.cannotAddOutput)
                            return
                        }
                        self.session.addOutput(self.photoOutput)
                        self.photoOutput.maxPhotoQualityPrioritization = .quality
                        self.outputAdded = true
                    }

                    if self.session.canSetSessionPreset(.photo) {
                        self.session.sessionPreset = .photo
                    }

                    self.session.commitConfiguration()

                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    continuation.resume()
                } catch {
                    self.session.commitConfiguration()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func capturePhoto() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                let settings = AVCapturePhotoSettings(format: [
                    AVVideoCodecKey: AVVideoCodecType.jpeg
                ])
                settings.photoQualityPrioritization = .quality
                if #available(iOS 18.0, *) {
                    if self.photoOutput.isShutterSoundSuppressionSupported {
                        settings.isShutterSoundSuppressionEnabled = true
                    }
                }
                let settingsID = settings.uniqueID

                if self.photoOutput.connection(with: .video) == nil {
                    continuation.resume(throwing: CaptureError.noVideoConnection)
                    return
                }

                let delegate = PhotoCaptureDelegate { [weak self] result in
                    if let self {
                        self.queue.async {
                            self.pendingDelegates.removeValue(forKey: settingsID)
                        }
                    }
                    continuation.resume(with: result)
                }
                self.pendingDelegates[settingsID] = delegate
                self.photoOutput.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    func stopRunning() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.session.isRunning {
                    self.session.stopRunning()
                }
                continuation.resume()
            }
        }
    }
}

@MainActor
final class CameraController: ObservableObject {
    private let worker = CaptureWorker()
    var session: AVCaptureSession { worker.session }

    @Published private(set) var availableLenses: [LensInfo] = []
    @Published private(set) var counts: [Int] = [0, 0, 0]
    @Published private(set) var latestImages: [UIImage?] = [nil, nil, nil]
    @Published private(set) var currentLens: Lens?
    @Published private(set) var isPreparing = false
    @Published private(set) var isCapturing = false
    @Published private(set) var isProcessing = false
    @Published private(set) var renderProgress: Double = 0
    @Published private(set) var renderedVideos: [RenderedVideo] = []
    @Published var statusMessage = "等待相机初始化…"
    @Published private(set) var sessionDirectory: URL?

    private var prepared = false
    private var captureTask: Task<Void, Never>?
    private var lensDirectories: [Lens: URL] = [:]
    private var sessionID = ""
    private var appIsActive = true

    static func discoverLenses() -> [LensInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )
        var result: [LensInfo] = []
        for lens in Lens.allCases {
            if let device = discovery.devices.first(where: { $0.deviceType == lens.deviceType }) {
                result.append(LensInfo(lens: lens, device: device))
            }
        }
        return result
    }

    func prepare() async {
        guard !prepared, !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }

        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                continuation.resume(returning: granted)
            }
        }
        guard granted else {
            statusMessage = "没有相机权限，请到 设置 > 隐私与安全性 > 相机 中开启。"
            return
        }

        let lenses = Self.discoverLenses()
        guard lenses.count == 3 else {
            let names = lenses.map(\.name).joined(separator: "、")
            statusMessage = "需要三颗后置摄像头（超广角/广角/长焦），当前找到 \(lenses.count) 颗：\(names.isEmpty ? "无" : names)"
            return
        }

        do {
            try await worker.switchTo(device: lenses[0].device)
            availableLenses = lenses
            currentLens = lenses[0].lens
            prepared = true
            statusMessage = "相机就绪：\(lenses.map(\.name).joined(separator: " / "))"
        } catch {
            statusMessage = "相机初始化失败：\(error.localizedDescription)"
        }
    }

    func selectPreviewLens(_ lens: Lens) async {
        guard !isCapturing, !isProcessing else { return }
        guard let info = availableLenses.first(where: { $0.lens == lens }) else { return }
        do {
            try await worker.switchTo(device: info.device)
            currentLens = lens
            statusMessage = "预览：\(lens.title)（\(info.name)）"
        } catch {
            statusMessage = "切换预览镜头失败：\(error.localizedDescription)"
        }
    }

    func suspendCamera() async {
        appIsActive = false
        if isCapturing {
            captureTask?.cancel()
            _ = await captureTask?.value
            captureTask = nil
            isCapturing = false
            statusMessage = "已进入后台：拍摄已停止，摄像头已关闭，原始照片已保留。"
        }
        await worker.stopRunning()
    }

    func resumePreview() async {
        appIsActive = true
        guard prepared, !isCapturing, !isProcessing else { return }
        guard let info = availableLenses.first(where: { $0.lens == currentLens }) ?? availableLenses.first else {
            return
        }
        do {
            try await worker.switchTo(device: info.device)
            currentLens = info.lens
            statusMessage = "预览：\(info.lens.title)（\(info.name)）"
        } catch {
            statusMessage = "恢复相机预览失败：\(error.localizedDescription)"
        }
    }

    func start(interval: Double) async {
        guard !isCapturing, !isProcessing else { return }
        guard prepared, availableLenses.count == 3 else {
            statusMessage = "相机尚未就绪"
            return
        }
        guard interval >= 2 else {
            statusMessage = "拍摄间隔不能小于 2 秒"
            return
        }

        counts = [0, 0, 0]
        latestImages = [nil, nil, nil]
        renderedVideos = []
        renderProgress = 0
        guard let directory = createSessionDirectory(interval: interval) else { return }
        sessionDirectory = directory
        let lenses = availableLenses

        do {
            try await worker.switchTo(device: lenses[0].device)
            currentLens = lenses[0].lens
        } catch {
            statusMessage = "切换到第一颗摄像头失败：\(error.localizedDescription)"
            return
        }

        isCapturing = true
        statusMessage = "拍摄中：每 \(formatInterval(interval)) 秒三摄轮流各拍一张"
        let currentSessionID = sessionID
        captureTask = Task { [weak self] in
            _ = await self?.captureLoop(interval: interval, lenses: lenses, sessionID: currentSessionID)
        }
    }

    private func captureLoop(interval: Double, lenses: [LensInfo], sessionID: String) async {
        let settleNanos: UInt64 = 450_000_000

        while !Task.isCancelled {
            let roundStart = Date()
            for info in lenses {
                if Task.isCancelled { break }
                do {
                    try await worker.switchTo(device: info.device)
                    currentLens = info.lens
                    try? await Task.sleep(nanoseconds: settleNanos)
                    if Task.isCancelled { break }

                    let data = try await worker.capturePhoto()
                    let nextCount = counts[info.lens.rawValue] + 1
                    guard let lensDirectory = lensDirectories[info.lens] else { continue }
                    let url = lensDirectory.appendingPathComponent(String(format: "%06d.jpg", nextCount))
                    try await writeData(data, to: url)
                    counts[info.lens.rawValue] = nextCount
                    if let image = UIImage(data: data) {
                        latestImages[info.lens.rawValue] = image
                    }
                    let total = counts.reduce(0, +)
                    statusMessage = "拍摄中：\(info.lens.title) 第 \(nextCount) 张，共 \(total) 张"
                } catch is CancellationError {
                    break
                } catch {
                    statusMessage = "\(info.lens.title) 拍摄失败：\(error.localizedDescription)"
                }
            }
            if Task.isCancelled { break }

            let elapsed = Date().timeIntervalSince(roundStart)
            let wait = interval - elapsed
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stopAndRender() async {
        guard isCapturing else { return }
        captureTask?.cancel()
        _ = await captureTask?.value
        captureTask = nil
        isCapturing = false

        guard let directory = sessionDirectory else { return }
        await worker.stopRunning()
        isProcessing = true
        renderProgress = 0
        statusMessage = "正在合成 3 个视角的延时视频…"

        var results: [RenderedVideo] = []
        for lens in Lens.allCases {
            guard let lensDirectory = lensDirectories[lens] else { continue }
            let urls = frameURLs(in: lensDirectory)
            guard !urls.isEmpty else { continue }
            let outputURL = directory.appendingPathComponent("video_\(lens.rawValue)_\(lens.fileKey).mp4")
            do {
                try await TimelapseVideoBuilder.buildVideo(
                    frameURLs: urls,
                    outputURL: outputURL,
                    fps: 30,
                    progress: { [weak self] progress in
                        Task { @MainActor in
                            self?.renderProgress = progress
                        }
                    }
                )
                results.append(RenderedVideo(lens: lens, url: outputURL, frameCount: urls.count))
            } catch {
                statusMessage = "\(lens.title) 视频合成失败：\(error.localizedDescription)"
            }
        }

        renderedVideos = results
        renderProgress = 1
        isProcessing = false
        if results.isEmpty {
            statusMessage = "没有可合成的画面"
        } else {
            statusMessage = "已生成 \(results.count) 段延时视频"
        }
        if appIsActive {
            await resumePreview()
            if results.isEmpty {
                statusMessage = "没有可合成的画面"
            } else {
                statusMessage = "已生成 \(results.count) 段延时视频"
            }
        }
    }

    func saveToPhotos(video: RenderedVideo) async {
        do {
            try await PhotoLibrarySaver.saveVideo(at: video.url)
            statusMessage = "\(video.lens.title) 已保存到相册"
        } catch {
            statusMessage = "保存到相册失败：\(error.localizedDescription)"
        }
    }

    func saveAllToPhotos() async {
        for video in renderedVideos {
            await saveToPhotos(video: video)
        }
    }

    private func createSessionDirectory(interval: Double) -> URL? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = docs.appendingPathComponent("TriLensTimelapse", isDirectory: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let id = formatter.string(from: Date()) + "_" + UUID().uuidString.prefix(4)
        let directory = root.appendingPathComponent(id, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var directories: [Lens: URL] = [:]
            for lens in Lens.allCases {
                let lensDirectory = directory.appendingPathComponent(
                    "lens_\(lens.rawValue)_\(lens.fileKey)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: lensDirectory, withIntermediateDirectories: true)
                directories[lens] = lensDirectory
            }

            let manifest = SessionManifest(
                id: id,
                createdAt: Date(),
                interval: interval,
                lenses: Lens.allCases.map(\.title),
                fps: 30
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let manifestData = try encoder.encode(manifest)
            try manifestData.write(to: directory.appendingPathComponent("session.json"))

            lensDirectories = directories
            sessionID = id
            return directory
        } catch {
            statusMessage = "创建存储目录失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func frameURLs(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return files
            .filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func writeData(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .utility) {
            try data.write(to: url, options: .atomic)
        }.value
    }

    private func formatInterval(_ interval: Double) -> String {
        if interval == interval.rounded() {
            return String(format: "%.0f", interval)
        }
        return String(format: "%.1f", interval)
    }
}
