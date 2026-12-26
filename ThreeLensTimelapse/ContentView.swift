import SwiftUI
import AVFoundation

struct ContentView: View {
    @StateObject private var controller = CameraController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var intervalText = "5"

    private var parsedInterval: Double? {
        Double(intervalText.replacingOccurrences(of: ",", with: "."))
    }

    private var intervalValue: Double {
        max(2, parsedInterval ?? 5)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    previewCard
                    lensRow
                    intervalCard
                    statusCard
                    actionArea
                    if !controller.renderedVideos.isEmpty {
                        videoList
                    }
                }
                .padding()
            }
            .navigationTitle("三摄延时摄影")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await controller.prepare()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await controller.resumePreview() }
                } else {
                    Task { await controller.suspendCamera() }
                }
            }
        }
    }

    private var previewCard: some View {
        ZStack(alignment: .topLeading) {
            CameraPreviewView(session: controller.session)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            if let lens = controller.currentLens {
                Text(lens.title)
                    .font(.caption.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.65))
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
                    .padding(12)
            }
        }
    }

    private var lensRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ForEach(Lens.allCases) { lens in
                    Button {
                        Task { await controller.selectPreviewLens(lens) }
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color(.secondarySystemBackground))
                                if let image = controller.latestImages[lens.rawValue] {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Image(systemName: "camera")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(height: 84)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(
                                        controller.currentLens == lens && !controller.isCapturing ? Color.accentColor : Color.clear,
                                        lineWidth: 2
                                    )
                            )

                            Text(lens.title)
                                .font(.caption.bold())
                            Text("\(controller.counts[lens.rawValue]) 张")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isCapturing || controller.isProcessing)
                    .frame(maxWidth: .infinity)
                }
            }

            if !controller.isCapturing && !controller.isProcessing {
                Text("未拍摄时点按三个窗口可切换预览镜头，方便构图。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var intervalCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("拍摄间隔")
                .font(.headline)

            HStack(spacing: 8) {
                TextField("秒", text: $intervalText)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .disabled(controller.isCapturing || controller.isProcessing)
                Text("秒（每轮三摄各拍一张）")
                    .foregroundStyle(.secondary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([2.0, 5.0, 10.0, 30.0, 60.0], id: \.self) { value in
                        Button("\(Int(value))s") {
                            intervalText = String(Int(value))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(controller.isCapturing || controller.isProcessing)
                    }
                }
            }

            Text("三颗后置摄像头依次切换拍摄，每次切换约需 0.4–1 秒稳定时间；间隔过小时会自动按实际切换速度拍摄。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var statusCard: some View {
        HStack(alignment: .top, spacing: 10) {
            if controller.isPreparing || controller.isProcessing {
                ProgressView()
                    .padding(.top, 2)
            }
            Text(controller.statusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var actionArea: some View {
        if controller.isProcessing {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: controller.renderProgress)
                Text("正在合成延时视频… \(Int(controller.renderProgress * 100))%")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else if controller.isCapturing {
            Button(role: .destructive) {
                Task { await controller.stopAndRender() }
            } label: {
                Label("停止并合成视频", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            Button {
                Task { await controller.start(interval: intervalValue) }
            } label: {
                Label("开始拍摄", systemImage: "camera.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(parsedInterval == nil || controller.availableLenses.count != 3)
        }
    }

    private var videoList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已合成视频")
                .font(.headline)

            ForEach(controller.renderedVideos) { video in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.subheadline.bold())
                        Text("\(video.frameCount) 帧 · \(video.url.lastPathComponent)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("保存到相册") {
                        Task { await controller.saveToPhotos(video: video) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Button {
                Task { await controller.saveAllToPhotos() }
            } label: {
                Label("全部保存到相册", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Text("文件同时保存在 App 的 Documents/TriLensTimelapse 目录，可在“文件”App 的“我的 iPhone”中查看。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
