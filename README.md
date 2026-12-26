# ThreeLensTimelapse — 三摄延时摄影 iOS App

一个 SwiftUI iPhone 小工具：自定义拍摄间隔，按 **超广角 → 广角 → 长焦** 顺序轮流拍照，每颗摄像头各自合成一段延时 MP4。

## 功能
- 自动发现后置三颗摄像头（Ultra Wide / Wide / Telephoto）
- 自定义拍摄间隔（秒，最短 2 秒），支持 2/5/10/30/60s 快捷按钮
- 每个间隔依次切换三颗摄像头各拍一张照片，分别保存
- 实时显示三颗摄像头最新缩略图和拍摄张数；未开始拍摄时点按三个窗口可切换预览镜头，方便构图
- 拍照快门静音（iOS 18+ 使用系统快门声音抑制 API；旧系统受限于苹果限制）
- 停止后自动为每颗摄像头合成一段 1920 长边、30fps 的 H.264 MP4
- 视频可一键保存到系统相册，同时保存在 App 的 `Documents/TriLensTimelapse/<会话>/` 下
- 通过「文件」App 可导出原始 JPEG 帧和视频

## 目录结构
```
ThreeLensTimelapse/
├── project.yml                     # XcodeGen 工程配置
├── README.md
└── ThreeLensTimelapse/
    ├── ThreeLensTimelapseApp.swift
    ├── ContentView.swift
    ├── CameraController.swift      # 单 session 切换三摄像头 + 轮流拍照
    ├── CameraPreviewView.swift     # AVCaptureVideoPreviewLayer 包装
    ├── TimelapseVideoBuilder.swift # AVAssetWriter 合成延时视频 + 存相册
    ├── Models.swift
    └── Info.plist
```

## 在 Mac 上生成工程
需要 macOS + Xcode 15 或更新版本，以及 XcodeGen：

```bash
brew install xcodegen
cd ThreeLensTimelapse
xcodegen generate
open ThreeLensTimelapse.xcodeproj
```

然后在 Xcode 里：
1. 选择 `ThreeLensTimelapse` target → Signing & Capabilities → 选择你的 Team（需要真机运行，免费 Apple ID 也可以）。
2. 连接一台带三颗后置摄像头的 iPhone（Pro 系列）运行。
3. 首次启动允许相机权限，停止后保存视频时允许相册写入权限。

> 需要 iOS 17+，且设备必须同时具备后置超广角、广角、长焦三颗摄像头；普通两摄 iPhone 会提示摄像头数量不足。

## 实现说明与限制
- 采用普通 `AVCaptureSession` 依次切换输入，而不是 `AVCaptureMultiCamSession`，因此兼容性更好，也符合“轮流拍照”的工作方式。
- 每次切换摄像头后等待约 0.45 秒让自动曝光/对焦稳定；间隔太短时实际周期会受切换速度影响。
- 拍照是 JPEG，默认最高照片质量，原始帧可能较大（每张几 MB）；长时间拍摄注意手机存储空间。
- 三颗摄像头各自曝光/白平衡可能略有差异，延时视频中可能会看到轻微亮度/色温跳变，这是独立相机轮流拍摄的固有特性。
- 切换镜头瞬间预览可能短暂黑屏或跳变，属正常现象。
- 未加音频轨，输出为无声延时视频。
- App 进入后台/锁屏/切走后会立即停止拍摄并关闭相机会话，回到前台时自动恢复预览；合成视频期间也会暂时关闭相机节省电量。

## 用云 Mac 构建（GitHub Actions）
工程自带 `.github/workflows/ios-build.yml`：推到 GitHub 后可在 Actions 手动运行 `iOS Cloud Build`，会在 GitHub 的 macOS runner 上生成 Xcode 工程、编译 iphoneos 版本并输出未签名 IPA 作为 artifact。

注意：未签名 IPA 不能直接装到 iPhone，需要用 Sideloadly / AltStore 等工具用 Apple ID 签名安装，或者配置 Apple Developer 证书做正式签名/TestFlight。
