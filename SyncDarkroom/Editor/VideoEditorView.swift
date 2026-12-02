import AVFoundation
import AVKit
import Observation
import SwiftUI

/// Editing state for one video: trim, sound, crop/rotation, light & color, presets.
@MainActor
@Observable
final class VideoEditorModel {
    let item: LibraryItem
    /// The original video that edits are rendered from.
    let source: URL
    /// The edited copy being reworked, if the editor was opened on one.
    let editingCopy: URL?

    var recipe: EditRecipe {
        didSet { recipeChanged(oldValue) }
    }
    private(set) var duration: Double = 0
    private(set) var oriented: CGSize = .zero
    private(set) var frames: [UIImage] = []
    private(set) var loadError: String?
    private(set) var isExporting = false
    private(set) var exportProgress = 0.0
    var exportError: String?
    var currentTime: Double = 0
    private(set) var isPlaying = false

    let player = AVPlayer()
    @ObservationIgnored private let box: RecipeBox
    @ObservationIgnored private var asset: AVURLAsset?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var compositionTask: Task<Void, Never>?

    init(item: LibraryItem) {
        self.item = item
        if let sidecar = SidecarStore.load(forCopy: item.url) {
            let original = item.url.deletingLastPathComponent().appendingPathComponent(sidecar.source)
            if FileManager.default.fileExists(atPath: original.path) {
                source = original
                editingCopy = item.url
                recipe = sidecar.recipe
                box = RecipeBox(sidecar.recipe)
                return
            }
        }
        source = item.url
        editingCopy = nil
        recipe = EditRecipe()
        box = RecipeBox(EditRecipe())
    }

    var settings: VideoSettings {
        get { recipe.video ?? VideoSettings() }
        set { recipe.video = newValue == VideoSettings() ? nil : newValue }
    }

    var trimEnd: Double { settings.trimEnd ?? duration }

    func load() async {
        _ = await Task.detached { ImageLoading.coordinatedRead(self.source) { _ in true } }.value
        let asset = AVURLAsset(url: source)
        self.asset = asset
        do {
            duration = try await asset.load(.duration).seconds
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                loadError = VideoEditError.noVideoTrack.localizedDescription
                return
            }
            oriented = try await VideoEditing.orientedSize(track)
            let playerItem = AVPlayerItem(asset: asset)
            playerItem.videoComposition = try await VideoEditing.composition(for: asset, box: box)
            player.replaceCurrentItem(with: playerItem)
            player.isMuted = settings.muted
            await player.seek(to: CMTime(seconds: settings.trimStart, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            observeTime()
        } catch {
            loadError = error.localizedDescription
        }
        await loadFrames()
    }

    func stop() {
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    /// Plays only the trimmed part, looping.
    private func observeTime() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentTime = time.seconds
                self.isPlaying = self.player.rate > 0
                if self.player.rate > 0, time.seconds >= self.trimEnd - 0.02 {
                    self.seek(to: self.settings.trimStart)
                }
            }
        }
    }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePlay() {
        if player.rate > 0 {
            player.pause()
        } else {
            if currentTime < settings.trimStart || currentTime >= trimEnd - 0.05 { seek(to: settings.trimStart) }
            player.play()
        }
        isPlaying = player.rate > 0
    }

    private func loadFrames() async {
        guard let asset, duration > 0 else { return }
        let count = 12
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        var images: [UIImage] = []
        for i in 0..<count {
            let t = CMTime(seconds: duration * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            if let (cg, _) = try? await generator.image(at: t) { images.append(UIImage(cgImage: cg)) }
        }
        frames = images
    }

    private func recipeChanged(_ old: EditRecipe) {
        box.recipe = recipe
        player.isMuted = settings.muted
        if old.geometry != recipe.geometry {
            // A new frame size needs a new composition.
            compositionTask?.cancel()
            compositionTask = Task {
                guard let asset, let item = player.currentItem,
                      let composition = try? await VideoEditing.composition(for: asset, box: box),
                      !Task.isCancelled else { return }
                item.videoComposition = composition
                refreshPausedFrame()
            }
        } else {
            refreshPausedFrame()
        }
    }

    /// While paused, redraw the current frame with the new settings.
    private func refreshPausedFrame() {
        guard player.rate == 0, let item = player.currentItem else { return }
        let composition = item.videoComposition
        item.videoComposition = composition?.mutableCopy() as? AVVideoComposition
        seek(to: currentTime)
    }

    // MARK: Crop & rotate

    func rotate(clockwise: Bool) {
        var g = recipe.geometry
        g.quarterTurns = (g.quarterTurns + (clockwise ? 1 : 3)) % 4
        g.crop = nil
        recipe.geometry = g
        // Keep the chosen crop shape on the turned frame.
        let aspect = cropAspect
        cropAspect = aspect
    }

    func flip() {
        recipe.geometry.flipHorizontal.toggle()
    }

    /// Centered crop with this width ÷ height, or nil for the full frame.
    var cropAspect: Double? {
        didSet {
            guard let aspect = cropAspect, oriented.width > 0 else {
                recipe.geometry.crop = nil
                return
            }
            let base = Renderer.baseSize(for: oriented, geometry: recipe.geometry)
            let current = base.width / base.height
            var w = 1.0, h = 1.0
            if current > aspect { w = aspect / current } else { h = current / aspect }
            recipe.geometry.crop = CropRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
        }
    }

    // MARK: Saving

    func save(updatingCopy: Bool) async -> Bool {
        player.pause()
        isExporting = true
        exportProgress = 0
        defer { isExporting = false }
        let job = VideoExportJob(source: source, recipe: recipe, updating: updatingCopy ? editingCopy : nil)
        do {
            _ = try await job.run { value in
                Task { @MainActor in self.exportProgress = value }
            }
            return true
        } catch {
            exportError = error.localizedDescription
            return false
        }
    }
}

struct VideoEditorView: View {
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(FolderStore.self) private var folderStore
    @State private var model: VideoEditorModel
    @State private var panel: Panel = .trim
    @State private var presets: [Preset] = []

    enum Panel: String, CaseIterable, Identifiable {
        case trim = "Trim", adjust = "Adjust", presets = "Presets", crop = "Crop"
        var id: String { rawValue }
    }

    init(item: LibraryItem, onSaved: @escaping () -> Void = {}) {
        self.onSaved = onSaved
        _model = State(initialValue: VideoEditorModel(item: item))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                VStack(spacing: 12) {
                    Picker("Panel", selection: $panel) {
                        ForEach(Panel.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 480)
                    Group {
                        switch panel {
                        case .trim: trimPanel
                        case .adjust: adjustPanel
                        case .presets: presetPanel
                        case .crop: cropPanel
                        }
                    }
                    .frame(height: 220)
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle(model.item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .disabled(model.isExporting)
            .overlay { if model.isExporting { exportOverlay } }
            .alert("Couldn't Save", isPresented: Binding(get: { model.exportError != nil },
                                                        set: { if !$0 { model.exportError = nil } })) {
                Button("OK") {}
            } message: { Text(model.exportError ?? "") }
        }
        .preferredColorScheme(.dark)
        .task {
            if let root = folderStore.rootURL { presets = Preset.builtIn + PresetStore.load(root: root) }
            await model.load()
        }
        .onDisappear { model.stop() }
    }

    // MARK: Preview

    @ViewBuilder
    private var preview: some View {
        if let error = model.loadError {
            ContentUnavailableView("Can't Open Video", systemImage: "video.slash", description: Text(error))
        } else {
            VideoPlayer(player: model.player)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(model.settings.muted ? "Unmute" : "Mute",
                   systemImage: model.settings.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                model.settings.muted.toggle()
            }
            Button("Reset", systemImage: "arrow.counterclockwise") {
                model.recipe = EditRecipe()
                model.cropAspect = nil
            }
            .disabled(model.recipe == EditRecipe())
            if model.editingCopy != nil {
                Menu("Save") {
                    Button("Update This Copy", systemImage: "square.and.arrow.down") { save(updating: true) }
                    Button("Save as New Copy", systemImage: "plus.square.on.square") { save(updating: false) }
                }
                .fontWeight(.semibold)
            } else {
                Button("Save Copy") { save(updating: false) }
                    .fontWeight(.semibold)
            }
        }
    }

    private func save(updating: Bool) {
        Task {
            if await model.save(updatingCopy: updating) {
                onSaved()
                dismiss()
            }
        }
    }

    private var exportOverlay: some View {
        VStack(spacing: 14) {
            ProgressView(value: model.exportProgress)
                .frame(width: 260)
            Text("Saving video… \(Int(model.exportProgress * 100))%")
                .monospacedDigit()
            Text("Keep SyncDarkroom open until it finishes.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: Panels

    private var trimPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            TrimBar(model: model)
                .frame(height: 64)
            HStack {
                Button {
                    model.togglePlay()
                } label: {
                    Label(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                Spacer()
                let length = model.trimEnd - model.settings.trimStart
                Text("\(VideoSupport.durationText(model.settings.trimStart)) – \(VideoSupport.durationText(model.trimEnd)) · \(VideoSupport.durationText(length)) long")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Text("Drag the yellow handles to keep only part of the video.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private var adjustPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Adjustment.allCases) { adjustment in
                    HStack {
                        Text(adjustment.title).frame(width: 130, alignment: .leading)
                        Slider(value: Binding(get: { model.recipe[adjustment] },
                                              set: { model.recipe[adjustment] = $0 }),
                               in: adjustment.range)
                        Text(adjustment.format(model.recipe[adjustment]))
                            .monospacedDigit()
                            .frame(width: 70, alignment: .trailing)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.recipe[adjustment] = 0 }
                    .accessibilityHint("Double-tap to reset")
                }
                Text("Double-tap a slider to reset it. Sharpening and noise reduction make the preview slower.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var presetPanel: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                presetButton("None", look: Look())
                ForEach(presets) { preset in presetButton(preset.name, look: preset.look) }
            }
        }
    }

    private func presetButton(_ name: String, look: Look) -> some View {
        let selected = model.recipe.look == look
        return Button {
            model.recipe.look = look
        } label: {
            Text(name)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(selected ? Color.accentColor.opacity(0.3) : Color.secondary.opacity(0.15),
                            in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var cropPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button("Rotate Left", systemImage: "rotate.left") { model.rotate(clockwise: false) }
                Button("Rotate Right", systemImage: "rotate.right") { model.rotate(clockwise: true) }
                Button("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { model.flip() }
            }
            .buttonStyle(.bordered)
            Text("Crop").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    aspectButton("Original", nil)
                    aspectButton("Square", 1)
                    aspectButton("16:9", 16.0 / 9)
                    aspectButton("9:16", 9.0 / 16)
                    aspectButton("4:3", 4.0 / 3)
                    aspectButton("3:4", 3.0 / 4)
                    aspectButton("4:5", 4.0 / 5)
                }
            }
            Text("The crop is centered in the frame.").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private func aspectButton(_ title: String, _ aspect: Double?) -> some View {
        let selected = model.cropAspect == aspect
        return Button(title) { model.cropAspect = aspect }
            .buttonStyle(.bordered)
            .tint(selected ? .accentColor : .secondary)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Filmstrip with two handles for the start and end of the trim, and the play position.
private struct TrimBar: View {
    let model: VideoEditorModel
    @State private var dragging: Handle?

    enum Handle { case start, end }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let total = max(0.01, model.duration)
            let startX = width * model.settings.trimStart / total
            let endX = width * model.trimEnd / total
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(model.frames.enumerated()), id: \.offset) { _, frame in
                        Image(uiImage: frame).resizable().scaledToFill()
                            .frame(width: width / CGFloat(max(1, model.frames.count)), height: geo.size.height)
                            .clipped()
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .leading)
                .background(Color.secondary.opacity(0.2))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                // Dim what is cut away.
                Color.black.opacity(0.6).frame(width: max(0, startX))
                Color.black.opacity(0.6).frame(width: max(0, width - endX)).offset(x: endX)
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.yellow, lineWidth: 4)
                    .frame(width: max(8, endX - startX))
                    .offset(x: startX)
                handle(at: startX, height: geo.size.height)
                handle(at: endX - 14, height: geo.size.height)
                // Play position.
                Rectangle().fill(.white).frame(width: 2, height: geo.size.height + 8)
                    .offset(x: width * min(1, max(0, model.currentTime / total)) - 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let t = min(total, max(0, Double(value.location.x / width) * total))
                        if dragging == nil {
                            let dStart = abs(value.startLocation.x - startX), dEnd = abs(value.startLocation.x - endX)
                            dragging = min(dStart, dEnd) < 30 ? (dStart <= dEnd ? .start : .end) : nil
                            if dragging == nil { model.player.pause() }
                        }
                        switch dragging {
                        case .start:
                            var s = model.settings
                            s.trimStart = min(t, model.trimEnd - 0.5)
                            model.settings = s
                            model.seek(to: s.trimStart)
                        case .end:
                            var s = model.settings
                            let end = max(t, s.trimStart + 0.5)
                            s.trimEnd = end >= total - 0.05 ? nil : end
                            model.settings = s
                            model.seek(to: end)
                        case nil:
                            model.seek(to: t)
                        }
                    }
                    .onEnded { _ in dragging = nil }
            )
        }
        .accessibilityElement()
        .accessibilityLabel("Trim")
        .accessibilityValue("\(VideoSupport.durationText(model.settings.trimStart)) to \(VideoSupport.durationText(model.trimEnd))")
    }

    private func handle(at x: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.yellow)
            .frame(width: 14, height: height)
            .overlay(Capsule().fill(.black.opacity(0.5)).frame(width: 3, height: height * 0.4))
            .offset(x: x)
            .allowsHitTesting(false)
    }
}

/// Opens the right editor for a library item.
struct AnyEditorView: View {
    let item: LibraryItem
    var onSaved: () -> Void = {}

    var body: some View {
        if item.isVideo {
            VideoEditorView(item: item, onSaved: onSaved)
        } else {
            EditorView(item: item, onSaved: onSaved)
        }
    }
}
