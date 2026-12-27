@preconcurrency import AVFoundation
import AVKit
import Combine
import PhotosUI
import SwiftUI

struct ClipsView: View {
    let model: CameraModel
    @State private var clips: [Clip] = []
    @State private var clipIDs: [Clip.ID] = []
    @State private var loaded = false
    @State private var path: [Clip] = []
    @State private var isSelecting = false
    @State private var selection = SwipeSelection<Clip.ID>()
    /// Bytes on the phone per clip.
    @State private var sizes: [Clip.ID: Int64] = [:]
    @State private var pendingDelete: [Clip] = []
    @State private var picked: [PhotosPickerItem] = []

    // For finding the video under the finger, and scrolling when it nears an edge.
    @State private var gridFrame = CGRect.zero
    @State private var visibleFrame = CGRect.zero
    @State private var finger: CGPoint?
    @State private var scrolledBy: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    let done: () -> Void

    private static let spacing: CGFloat = 3
    private var columns: Int { max(1, Int((gridFrame.width + Self.spacing) / (110 + Self.spacing))) }
    private var selected: [Clip] { clips.filter { selection.ids.contains($0.id) } }

    var body: some View {
        NavigationStack(path: $path) {
            grid
            .safeAreaInset(edge: .bottom) {
                if !isSelecting {
                    Text("Map data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors · Heights: USGS and Natural Resources Canada · Weather by [Open-Meteo](https://open-meteo.com)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(8)
                }
            }
            .overlay {
                if loaded, clips.isEmpty {
                    ContentUnavailableView("No rides yet", systemImage: "video", description: Text("Your recordings appear here. Tap + to add other videos."))
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(isSelecting ? .hidden : .automatic, for: .tabBar)
            .toolbar { buttons }
            .navigationDestination(for: Clip.self) { clip in
                ClipPlayer(clip: clip, model: model) { Task { await load() } }
            }
            .task { await load() }
            .onChange(of: picked) { _, items in
                guard !items.isEmpty else { return }
                picked = []
                Task { await add(items) }
            }
            .task(id: isSelecting) {
                if isSelecting { await loadMissingSizes() }
            }
            // Photos may have changed while another app was open.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Task { await load() } }
            .alert("FreerideCam", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
                Button("OK") {}
            } message: {
                Text(model.message ?? "")
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: columns), spacing: Self.spacing) {
                ForEach(clips) { cell($0) }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { gridFrame = $0 }
            .gesture(SwipeToSelect(sideways: false, action: swipe))
            .gesture(SwipeToSelect(sideways: true, isEnabled: isSelecting, action: swipe))
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { scrolledBy = $1 }
        .onGeometryChange(for: CGRect.self) { space in
            let frame = space.frame(in: .global), insets = space.safeAreaInsets
            return CGRect(x: frame.minX, y: frame.minY + insets.top, width: frame.width, height: frame.height - insets.top - insets.bottom)
        } action: { visibleFrame = $0 }
        .task(id: finger != nil) { await scrollAtEdges() }
        .sensoryFeedback(.selection, trigger: selection.ids) { _, _ in finger != nil }
    }

    @ToolbarContentBuilder private var buttons: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .cancellationAction) {
                let all = selection.ids.count == clips.count
                Button(all ? "Deselect All" : "Select All") {
                    for clip in clips where selection.ids.contains(clip.id) == all { selection.toggle(clip.id) }
                }
            }
            ToolbarItem(placement: .confirmationAction) { Button("Cancel", action: stopSelecting) }
            ToolbarItemGroup(placement: .bottomBar) {
                Text(selected.compactMap { sizes[$0.id] }.reduce(0, +).formatted(.byteCount(style: .file)))
                    .font(.subheadline.monospacedDigit())
                    .fixedSize()
                    .padding(.horizontal, 8)
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { $pendingDelete.ask(for: selected, onDelete: deleted) }
                    .disabled(selection.ids.isEmpty)
                    .deleteConfirmation($pendingDelete, onDelete: deleted)
            }
        } else {
            if !clips.isEmpty {
                ToolbarItem(placement: .cancellationAction) { Button("Select") { isSelecting = true } }
            }
            ToolbarItem(placement: .primaryAction) {
                PhotosPicker(selection: $picked, matching: .videos, photoLibrary: .shared()) { Label("Add videos", systemImage: "plus") }
            }
            ToolbarItem(placement: .confirmationAction) { Button("Done") { done() } }
        }
    }

    private var title: String {
        guard isSelecting else { return "Rides" }
        return selection.ids.isEmpty ? "Select Rides" : "\(selection.ids.count) Selected"
    }

    private func cell(_ clip: Clip) -> some View {
        let isSelected = selection.ids.contains(clip.id)
        return ClipThumbnail(clip: clip)
            .overlay { if isSelected { Color.white.opacity(0.25) } }
            .overlay(alignment: .bottomTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(.white, isSelected ? Color.blue : .clear)
                        .shadow(radius: 2)
                        .padding(6)
                }
            }
            .onTapGesture { if isSelecting { selection.toggle(clip.id) } else { path = [clip] } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(clip.title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func load() async {
        clips = await Clip.loadAll()
        clipIDs = clips.map(\.id)
        loaded = true
        let validIDs = Set(clipIDs)
        sizes = sizes.filter { validIDs.contains($0.key) }
        if isSelecting { await loadMissingSizes() }
    }

    /// The videos stay in Photos; Rides only remembers them.
    private func add(_ items: [PhotosPickerItem]) async {
        let ids = items.compactMap(\.itemIdentifier)
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard PhotoLibrary.canRead else { return model.message = PhotoLibrary.Failure.accessDenied.localizedDescription }
        do {
            let hidden = try await Task.detached(priority: .userInitiated) {
                let photos = PhotoLibrary.dates(ids)
                _ = try Clip.add(photos: photos)
                return items.count - photos.count
            }.value
            if hidden > 0 {
                model.message = "FreerideCam isn't allowed to open \(hidden == 1 ? "one of these videos" : "\(hidden) of these videos"). Choose Full Access in Settings → Apps → FreerideCam → Photos."
            }
        } catch {
            model.message = error.localizedDescription
        }
        await load()
    }

    /// Scans clip sizes lazily only when Select mode is active, avoiding directory scans on normal gallery opens.
    private func loadMissingSizes() async {
        let missing = clips.filter { sizes[$0.id] == nil }
        guard !missing.isEmpty else { return }
        let computed = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: missing.map { ($0.id, $0.size) })
        }.value
        sizes.merge(computed) { _, new in new }
    }

    private func deleted() {
        stopSelecting()
        Task { await load() }
    }

    private func stopSelecting() {
        isSelecting = false
        selection = SwipeSelection()
    }

    private func swipe(_ phase: SwipeToSelect.Phase, _ point: CGPoint) {
        switch phase {
        case .began:
            guard let index = index(at: point), index < clips.count else { return }
            isSelecting = true
            selection.startSwipe(at: index, in: clipIDs)
            finger = point
        case .moved:
            guard finger != nil else { return }
            finger = point
            followFinger()
        case .ended:
            finger = nil
            selection.endSwipe()
        }
    }

    private func followFinger() {
        guard let finger, let index = index(at: finger) else { return }
        selection.continueSwipe(to: index, in: clipIDs)
    }

    /// Counts on past the last video, so a swipe below it reaches it.
    private func index(at point: CGPoint) -> Int? {
        guard gridFrame.width > 0 else { return nil }
        let width = (gridFrame.width + Self.spacing) / CGFloat(columns)
        let height = (width - Self.spacing) * 4 / 3 + Self.spacing
        let column = min(max(Int((point.x - gridFrame.minX) / width), 0), columns - 1)
        return max(0, Int(((point.y - gridFrame.minY) / height).rounded(.down))) * columns + column
    }

    /// Keeps going while the finger rests near the top or bottom.
    private func scrollAtEdges() async {
        let edge: CGFloat = 70
        while !Task.isCancelled, let finger {
            let over = finger.y < visibleFrame.minY + edge ? finger.y - visibleFrame.minY - edge
                : max(0, finger.y - visibleFrame.maxY + edge)
            let furthest = max(0, gridFrame.height - visibleFrame.height)
            let target = min(max(scrolledBy + min(max(over / edge, -1), 1) * 12, 0), furthest)
            if over != 0, abs(target - scrolledBy) > 0.5 {
                scrollPosition.scrollTo(y: target)
                followFinger()
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}

private struct ClipThumbnail: View {
    let clip: Clip
    @State private var image: UIImage?

    init(clip: Clip) {
        self.clip = clip
        _image = State(initialValue: clip.cachedThumbnail())
    }

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .contentShape(.rect)
            .task(id: clip.id) {
                if image == nil { image = await clip.thumbnail() }
            }
    }
}

/// How far a long job is, and how much longer it takes.
private struct ProgressBox: View {
    let title: String
    let progress: Double
    let timeLeft: TimeLeft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress) { Text("\(title) \(Int(progress * 100))%").font(.subheadline) }
            TimelineView(.periodic(from: .now, by: 1)) { Text(timeLeft.text(at: $0.date)).font(.caption) }
        }
        .monospacedDigit()
        .frame(maxWidth: 220)
        .padding(12)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
        .padding(.top, 12)
    }
}

/// Plays the clean video with the HUD drawn live on top, so the overlay switches instantly.
private struct ClipPlayer: View {
    let clip: Clip
    let model: CameraModel
    let onDelete: () -> Void

    @State private var player = AVPlayer()
    @State private var engine = HUDEngine()
    @State private var timeline: RideTimeline?
    @State private var videoSize: CGSize?
    @State private var observer: Any?
    @State private var showsOverlay = true
    @State private var is3D = false
    /// Remembers the rider's chosen 3D tilt (`Off` by default across all clips).
    @AppStorage("depth3DTilt") private var storedTilt = Depth3DView.defaultTilt.rawValue
    @State private var isPlaying = false
    @State private var depthFile: DepthFile?
    /// While the depth is worked out, from 0 to 1.
    @State private var depthProgress: Double?
    @State private var depthTimeLeft = TimeLeft()
    @State private var video: RideVideo?
    @State private var played: AVAsset?
    @State private var message: String?
    @State private var pendingDelete: [Clip] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GeometryReader { space in
            VideoPlayer(player: player) {
                if showsOverlay, timeline != nil, let videoSize {
                    let area = AVMakeRect(aspectRatio: videoSize, insideRect: CGRect(origin: .zero, size: space.size))
                    HUDView(engine: engine)
                        .frame(width: area.width, height: area.height)
                        .allowsHitTesting(false)
                }
            }
        }
        .background(.black)
        .overlay(alignment: .top) {
            if let depthProgress {
                ProgressBox(title: "Making it 3D…", progress: depthProgress, timeLeft: depthTimeLeft)
            } else if model.exporting.first == clip {
                ProgressBox(title: "Exporting…", progress: model.exportProgress, timeLeft: model.exportTimeLeft)
            }
        }
        .overlay(alignment: .bottom) {
            if is3D, depthFile != nil, !isExporting, !isPlaying {
                HStack(spacing: 6) {
                    Text("Tilt")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                        .fixedSize()
                    ForEach(Depth3DView.Tilt.allCases, id: \.self) { option in
                        let selected = depthTilt == option
                        Button { storedTilt = option.rawValue } label: {
                            Text(option.label)
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .fixedSize()
                                .foregroundStyle(selected ? .black : .white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(selected ? Color.yellow : Color.white.opacity(0.18), in: .capsule)
                        }
                        .accessibilityLabel("3D tilt \(option.label)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .fixedSize()
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.65), in: .capsule)
                .padding(.bottom, 64)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isPlaying)
        .onReceive(player.publisher(for: \.timeControlStatus)) { status in
            isPlaying = status == .playing
        }
        .task(id: is3D) { await makeDepth() }
        .task(id: "\(is3D)-\(depthFile != nil)-\(isExporting)-\(storedTilt)") { await showDepth() }
        .navigationTitle(clip.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)  // its place is needed for the buttons
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Toggle("Overlay", isOn: $showsOverlay)
                    .toggleStyle(.button)
                    .disabled(timeline == nil)
                Spacer()
                Toggle("3D", isOn: $is3D)
                    .toggleStyle(.button)
                    .disabled(played == nil)
                Spacer()
                exportButton
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { $pendingDelete.ask(for: [clip], onDelete: deleted) }
            }
        }
        .task { await load() }
        .onDisappear {
            player.pause()
            if let observer { player.removeTimeObserver(observer) }
            observer = nil
        }
        .alert("FreerideCam", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") {}
        } message: {
            Text(message ?? "")
        }
        .deleteConfirmation($pendingDelete, onDelete: deleted)
        .onChange(of: isExporting) { _, isExporting in
            if isExporting {
                // Pause live playback so AVPlayer's 3D shader & decoder don't contend with OverlayExporter on the GPU.
                player.pause()
            } else if model.message == nil {
                message = "The exported video is in Photos."
            }
        }
    }

    private var isWide: Bool { videoSize.map { $0.width > $0.height } ?? false }

    private var depthTilt: Depth3DView.Tilt { Depth3DView.Tilt(rawValue: storedTilt) ?? .off }
    private var isExporting: Bool { model.exporting.contains(clip) }
    /// What is on screen is what gets exported.
    private var style: ExportStyle {
        ExportStyle(overlay: showsOverlay && timeline != nil, is3D: is3D, tilt: depthTilt)
    }
    private var hasNothingToExport: Bool { (!style.overlay && !style.is3D) || depthProgress != nil }

    @ViewBuilder private var exportButton: some View {
        if isExporting {
            let isFirst = model.exporting.first == clip
            Text(isFirst ? "Exporting \(Int(model.exportProgress * 100))%" : "Waiting…").monospacedDigit().fixedSize()
        } else {
            Menu("Export") {
                Button("Export as shown", systemImage: "square.and.arrow.up") { model.export(clip, style, video: video) }
                    .disabled(hasNothingToExport)
                Button(isWide ? "Before and after, over and under" : "Before and after, side by side",
                       systemImage: isWide ? "rectangle.split.1x2" : "rectangle.split.2x1") {
                    var both = style
                    both.besideOriginal = true
                    model.export(clip, both, video: video)
                }
                .disabled(hasNothingToExport)
            }
        }
    }

    private func deleted() {
        onDelete()
        dismiss()
    }

    private func load() async {
        guard videoSize == nil else { return }
        let video: RideVideo
        do { video = try await clip.video() } catch { return message = error.localizedDescription }
        let asset = await video.playable()
        self.video = video
        let start = video.trim?.start.seconds ?? 0
        let timelineURL = clip.timelineFile

        // Load video track metadata and decode ride.json in parallel off the main thread.
        async let loadedSize: CGSize? = {
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
            guard let (size, turn) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
            return HUDPlacement(transform: turn, size: size).uprightSize
        }()
        async let loadedTimeline: RideTimeline? = Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: timelineURL),
                  let saved = try? JSONDecoder().decode(RideTimeline.self, from: data),
                  !saved.entries.isEmpty else { return nil }
            return saved
        }.value

        if let size = await loadedSize {
            // Render playback HUD at screen-matched resolution (~1080p short side) instead of 4K.
            let short = min(size.width, size.height)
            let scaleDown = short > 1080 ? 1080 / short : 1
            engine.setSize(CGSize(width: (size.width * scaleDown).rounded(), height: (size.height * scaleDown).rounded()))
            videoSize = size
        }
        if let saved = await loadedTimeline {
            var lastShown = saved.data(at: start) ?? saved.entries[0].data
            engine.update(lastShown)
            timeline = saved
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [engine] time in
                if let data = saved.data(at: start + time.seconds), data != lastShown {
                    lastShown = data
                    engine.update(data)
                }
            }
        }
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        played = asset
        player.play()
    }

    /// Works out the depth, once for each video.
    private func makeDepth() async {
        guard let video, played != nil, is3D, depthFile == nil else { return depthProgress = nil }
        // Fast path: already cached from an earlier view—load immediately without pausing playback or flashing progress.
        if DepthMaker.isReady(clip, video) {
            let clip = clip
            if let ready = try? await Task.detached(priority: .userInitiated, operation: {
                try DepthFile(DepthMaker.file(clip, video))
            }).value {
                guard !Task.isCancelled else { return }
                depthFile = ready
                return
            }
        }
        depthProgress = 0
        depthTimeLeft = TimeLeft()
        player.pause()
        do {
            depthFile = try await DepthMaker.depth(for: clip, video: video) { progress in
                Task { @MainActor in 
                    guard depthProgress != nil else { return }
                    depthProgress = progress
                    depthTimeLeft.update(progress)
                }
            }
            depthProgress = nil
            player.play()
        } catch {
            guard !Task.isCancelled else { return }  // turned off, or the screen was closed
            depthProgress = nil
            is3D = false
            message = UIApplication.shared.applicationState == .active ? error.localizedDescription : "Keep FreerideCam open while it makes the 3D view."
        }
    }

    private func showDepth() async {
        guard is3D, !isExporting, let depthFile, let played else { player.currentItem?.videoComposition = nil; return }
        let view = try? await Depth3DView.composition(for: played, depth: depthFile, shortSide: 1080, down: depthTilt.radians)
        guard !Task.isCancelled else { return }
        player.currentItem?.videoComposition = view
        // Refresh the paused frame immediately so switching Off / Low / High updates live.
        if player.timeControlStatus == .paused, let item = player.currentItem {
            await player.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }
}

private extension Binding where Value == [Clip] {
    /// Videos in Photos need no question here, because iOS asks by itself.
    func ask(for clips: [Clip], onDelete: @escaping () -> Void) {
        if PhotoLibrary.canRead, clips.allSatisfy({ $0.photoID != nil && !$0.isImported }) {
            deleteClips(clips, then: onDelete)
        } else {
            wrappedValue = clips
        }
    }
}

private func deleteClips(_ clips: [Clip], then done: @escaping () -> Void) {
    Task { @MainActor in
        do { try await Clip.delete(clips) } catch { return }  // the user said no
        done()
    }
}

private extension View {
    /// Asks when there is something in `clips`.
    func deleteConfirmation(_ clips: Binding<[Clip]>, onDelete: @escaping () -> Void) -> some View {
        let count = clips.wrappedValue.count
        return confirmationDialog(count > 1 ? "Delete \(count) rides?" : "Delete this ride?",
                                  isPresented: Binding(get: { !clips.wrappedValue.isEmpty }, set: { if !$0 { clips.wrappedValue = [] } }),
                                  titleVisibility: .visible, presenting: clips.wrappedValue) { items in
            Button(items.count > 1 ? "Delete \(items.count) Rides" : "Delete", role: .destructive) {
                deleteClips(items, then: onDelete)
            }
        } message: { items in
            let local = items.filter(\.hasLocalVideo).count, added = items.filter(\.isImported).count
            Text(added == items.count ? "Only removed from Rides. The original \(added == 1 ? "video stays" : "videos stay") in Photos."
                 : added > 0 ? "\(added) of these you added from Photos, and they stay there. The others are deleted."
                 : local == items.count ? "The clean video and the ride data are removed for good. Videos with the overlay stay in Photos."
                 : "\(local) of these are stored in the app and are removed for good. The others move to Recently Deleted in Photos.")
        }
    }
}
