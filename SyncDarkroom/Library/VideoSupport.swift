import AVFoundation
import CoreGraphics
import CoreLocation
import Foundation
import ImageIO

/// Video files in the library: still frames, duration and metadata.
enum VideoSupport {
    static func isVideo(_ url: URL) -> Bool {
        ImageType(fileExtension: url.pathExtension) == .video
    }

    /// A frame (with the video's rotation applied), for thumbnails and analysis.
    static func frame(_ url: URL, maxPixelSize: Int, at seconds: Double? = nil) -> CGImage? {
        ImageLoading.coordinatedRead(url) { readURL -> CGImage? in
            let asset = AVURLAsset(url: readURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            // A moment in, so the poster isn't a black first frame.
            let time = CMTime(seconds: seconds ?? 0.5, preferredTimescale: 600)
            return (try? generator.copyCGImage(at: time, actualTime: nil))
                ?? (try? generator.copyCGImage(at: .zero, actualTime: nil))
        }
    }

    /// "1:05" / "1:02:05".
    static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// What the library knows about a video, read from its QuickTime/MP4 metadata.
struct VideoMetadata: Sendable {
    var duration: Double = 0
    var pixelWidth: Int?
    var pixelHeight: Int?
    var frameRate: Double?
    var codec: String?
    var hasAudio = false
    var dateTaken: Date?
    var make: String?
    var model: String?
    var latitude: Double?
    var longitude: Double?

    static func read(from url: URL) async -> VideoMetadata {
        var meta = VideoMetadata()
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) { meta.duration = duration.seconds }
        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let r = CGRect(origin: .zero, size: size).applying(transform)
                meta.pixelWidth = Int(abs(r.width).rounded())
                meta.pixelHeight = Int(abs(r.height).rounded())
            }
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 { meta.frameRate = Double(fps) }
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first {
                meta.codec = Self.codecName(CMFormatDescriptionGetMediaSubType(format))
            }
        }
        meta.hasAudio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
        if let date = try? await asset.load(.creationDate), let value = try? await date.load(.dateValue) {
            meta.dateTaken = value
        }
        var items = (try? await asset.load(.metadata)) ?? []
        items += (try? await asset.load(.commonMetadata)) ?? []
        for item in items {
            guard let id = item.identifier else { continue }
            switch id {
            case .quickTimeMetadataLocationISO6709, .commonIdentifierLocation:
                if let text = try? await item.load(.stringValue), let (lat, lon) = Self.parseISO6709(text),
                   GeoCoordinate.isValid(latitude: lat, longitude: lon) {
                    meta.latitude = lat
                    meta.longitude = lon
                }
            case .quickTimeMetadataMake, .commonIdentifierMake:
                if meta.make == nil { meta.make = try? await item.load(.stringValue) }
            case .quickTimeMetadataModel, .commonIdentifierModel:
                if meta.model == nil { meta.model = try? await item.load(.stringValue) }
            case .quickTimeMetadataCreationDate, .commonIdentifierCreationDate:
                if meta.dateTaken == nil, let value = try? await item.load(.dateValue) { meta.dateTaken = value }
            default: break
            }
        }
        return meta
    }

    /// "+48.8566+002.3522+035.000/" → (48.8566, 2.3522).
    static func parseISO6709(_ text: String) -> (Double, Double)? {
        let scanner = Scanner(string: text)
        guard let lat = scanner.scanDouble(), let lon = scanner.scanDouble() else { return nil }
        return (lat, lon)
    }

    private static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_HEVC: return "HEVC (H.265)"
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes4444,
             kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422LT: return "ProRes"
        default:
            let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((code >> $0) & 0xFF))) }
            return String(chars).trimmingCharacters(in: .whitespaces)
        }
    }
}

/// Durations for thumbnail badges, cached.
actor VideoDurationCache {
    static let shared = VideoDurationCache()
    private var cache: [String: Double] = [:]

    func duration(_ url: URL, key: String) async -> Double? {
        if let hit = cache[key] { return hit }
        guard let d = try? await AVURLAsset(url: url).load(.duration).seconds, d.isFinite else { return nil }
        cache[key] = d
        return d
    }
}
