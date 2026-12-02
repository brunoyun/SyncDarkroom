import AVFoundation
import CoreImage
import Foundation

enum VideoEditError: LocalizedError {
    case noVideoTrack
    case cantExport(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "This file has no video track."
        case .cantExport(let reason): "The video couldn't be saved: \(reason)"
        }
    }
}

/// The recipe a playing video composition reads for every frame; swapping it updates the preview live.
final class RecipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: EditRecipe

    init(_ recipe: EditRecipe) { value = recipe }

    var recipe: EditRecipe {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Applies photo-style edits (light, color, curves, HSL, crop, rotation) to every frame of a video.
enum VideoEditing {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Upright size of the video's frames.
    static func orientedSize(_ track: AVAssetTrack) async throws -> CGSize {
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let r = CGRect(origin: .zero, size: size).applying(transform)
        return CGSize(width: abs(r.width).rounded(), height: abs(r.height).rounded())
    }

    /// Output frame size for a recipe (crop and rotation change it).
    static func renderSize(for oriented: CGSize, recipe: EditRecipe) -> CGSize {
        let probe = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: oriented))
        var r = recipe.geometryOnly
        r.video = nil
        var size = Renderer.render(probe, recipe: r, scale: 1, includeMarkup: false).extent.size
        // Video encoders want even dimensions.
        size.width = max(2, (size.width / 2).rounded(.down) * 2)
        size.height = max(2, (size.height / 2).rounded(.down) * 2)
        return size
    }

    /// A video composition that renders each frame through `Renderer` with the box's current recipe.
    static func composition(for asset: AVAsset, box: RecipeBox) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoEditError.noVideoTrack }
        let oriented = try await orientedSize(track)
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let composition = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            var frame = request.sourceImage
            // Some systems hand over frames without the track's rotation: apply it here.
            if frame.extent.size != oriented, frame.extent.size == natural, !transform.isIdentity {
                frame = frame.transformed(by: transform).normalizedOrigin()
            }
            let output = Renderer.render(frame, recipe: box.recipe, scale: 1, includeMarkup: false)
            request.finish(with: output, context: ciContext)
        }
        let mutable = composition.mutableCopy() as! AVMutableVideoComposition
        mutable.renderSize = renderSize(for: oriented, recipe: box.recipe)
        return mutable
    }
}

/// Renders an edited video and saves it as an edited copy next to the original, with its recipe.
struct VideoExportJob: Sendable {
    let source: URL
    let recipe: EditRecipe
    /// The edited copy to replace, or nil for a new copy.
    let updating: URL?

    private final class SessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ s: AVAssetExportSession) { session = s }
    }

    func run(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Sidecar {
        // Make sure a synced file is fully present before reading it.
        _ = ImageLoading.coordinatedRead(source) { _ in true }
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoEditError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let settings = recipe.video ?? VideoSettings()
        let start = CMTime(seconds: max(0, settings.trimStart), preferredTimescale: 600)
        let end = settings.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? duration
        let range = CMTimeRange(start: start, end: CMTimeMinimum(end, duration))

        // Trimmed copy of the tracks (without sound when muted).
        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(withMediaType: .video,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoEditError.noVideoTrack }
        try compositionVideo.insertTimeRange(range, of: videoTrack, at: .zero)
        compositionVideo.preferredTransform = try await videoTrack.load(.preferredTransform)
        if !settings.muted {
            for audio in try await asset.loadTracks(withMediaType: .audio) {
                let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try track?.insertTimeRange(range, of: audio, at: .zero)
            }
        }

        let videoComposition = try await VideoEditing.composition(for: composition, box: RecipeBox(recipe))
        let presets = AVAssetExportSession.exportPresets(compatibleWith: composition)
        let preset = presets.contains(AVAssetExportPresetHEVCHighestQuality)
            ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw VideoEditError.cantExport("no export session")
        }
        let isMP4 = source.pathExtension.lowercased() == "mp4"
        let output = outputURL(ext: isMP4 ? "mp4" : "mov")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(output.pathExtension)
        defer { try? FileManager.default.removeItem(at: temp) }
        session.outputURL = temp
        session.outputFileType = isMP4 ? .mp4 : .mov
        session.videoComposition = videoComposition
        // Keep the date, place and camera of the original.
        session.metadata = (try? await asset.load(.metadata)) ?? []

        let box = SessionBox(session)
        let poll = Task {
            while !Task.isCancelled {
                progress(Double(box.session.progress))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            box.session.exportAsynchronously { c.resume() }
        }
        poll.cancel()
        guard box.session.status == .completed else {
            throw VideoEditError.cantExport(box.session.error?.localizedDescription ?? "unknown error")
        }
        progress(1)

        let originalDate = (try? source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        try coordinatedWrite(to: output) { target in
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: target)
            }
        }
        if let originalDate {
            try? FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: output.path)
        }
        // An updated copy whose extension changed leaves the old file behind: remove it.
        if let updating, updating.lastPathComponent != output.lastPathComponent {
            try? coordinatedDelete(updating)
            SidecarStore.remove(forCopy: updating)
        }
        let sidecar = Sidecar(source: source.lastPathComponent, output: output.lastPathComponent,
                              updated: Date(), recipe: recipe)
        try SidecarStore.save(sidecar, folder: source.deletingLastPathComponent())
        return sidecar
    }

    private func outputURL(ext: String) -> URL {
        if let updating { return updating.deletingPathExtension().appendingPathExtension(ext) }
        let folder = source.deletingLastPathComponent()
        let base = source.deletingPathExtension().lastPathComponent
        func taken(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
                || FileManager.default.fileExists(atPath: SidecarStore.url(forCopy: url).path)
        }
        var candidate = folder.appendingPathComponent("\(base)_edit.\(ext)")
        var n = 2
        while taken(candidate) {
            candidate = folder.appendingPathComponent("\(base)-\(n)_edit.\(ext)")
            n += 1
        }
        return candidate
    }
}
