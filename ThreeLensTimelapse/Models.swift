import Foundation
import AVFoundation
import UIKit

enum Lens: Int, CaseIterable, Identifiable, Codable {
    case ultraWide = 0
    case wide = 1
    case telephoto = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .ultraWide: return "超广角"
        case .wide: return "广角"
        case .telephoto: return "长焦"
        }
    }

    var fileKey: String {
        switch self {
        case .ultraWide: return "ultraWide"
        case .wide: return "wide"
        case .telephoto: return "telephoto"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }
}

struct LensInfo: Identifiable {
    let lens: Lens
    let device: AVCaptureDevice

    var id: Int { lens.rawValue }
    var name: String { device.localizedName }
}

struct RenderedVideo: Identifiable {
    let id = UUID()
    let lens: Lens
    let url: URL
    let frameCount: Int

    var title: String { "\(lens.title) 延时视频" }
}

struct SessionManifest: Codable {
    let id: String
    let createdAt: Date
    let interval: Double
    let lenses: [String]
    let fps: Int
}
