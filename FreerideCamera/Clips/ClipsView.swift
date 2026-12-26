import AVKit
import SwiftUI

struct ClipsView: View {
    @State private var clips: [Clip] = []
    @State private var loaded = false
    @State private var pendingDelete: Clip?
    let done: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 3)], spacing: 3) {
                    ForEach(clips) { clip in
                        NavigationLink(value: clip) { ClipThumbnail(clip: clip) }
                            .accessibilityLabel(clip.title)
                            .contextMenu {
                                Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = clip }
                            }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Map data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors · Weather by [Open-Meteo](https://open-meteo.com)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            .overlay {
                if loaded, clips.isEmpty {
                    ContentUnavailableView("No rides yet", systemImage: "video", description: Text("Your recordings appear here."))
                }
            }
            .navigationTitle("Rides")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { done() } } }
            .navigationDestination(for: Clip.self) { clip in
                ClipPlayer(clip: clip) { Task { clips = await Clip.loadAll() } }
            }
            .deleteConfirmation($pendingDelete) { Task { clips = await Clip.loadAll() } }
            .task {
                clips = await Clip.loadAll()
                loaded = true
            }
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

/// Plays the clean video with the HUD drawn live on top, so the overlay switches instantly.
private struct ClipPlayer: View {
    let clip: Clip
    let onDelete: () -> Void

    @State private var player = AVPlayer()
    @State private var engine = HUDEngine()
    @State private var timeline: RideTimeline?
    @State private var videoSize: CGSize?
    @State private var observer: Any?
    @State private var showsOverlay = true
    @State private var isSaving = false
    @State private var message: String?
    @State private var pendingDelete: Clip?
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
        .navigationTitle(clip.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)  // its place is needed for the buttons
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Toggle("Overlay", isOn: $showsOverlay)
                    .toggleStyle(.button)
                    .disabled(timeline == nil)
                Spacer()
                Button(isSaving ? "Saving…" : "Save without overlay", action: save).disabled(isSaving)
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = clip }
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
        .deleteConfirmation($pendingDelete) {
            onDelete()
            dismiss()
        }
    }

    private func load() async {
        guard videoSize == nil else { return }
        let asset = AVURLAsset(url: clip.cleanVideo)
        let timelineURL = clip.timelineFile

        // Load video track metadata and decode ride.json in parallel off the main thread.
        async let loadedSize: CGSize? = {
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
            return try? await track.load(.naturalSize)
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
            engine.update(saved.entries[0].data)
            timeline = saved
            var lastShown = saved.entries[0].data
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [engine] time in
                if let data = saved.data(at: time.seconds), data != lastShown {
                    lastShown = data
                    engine.update(data)
                }
            }
        }
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        player.play()
    }

    private func save() {
        isSaving = true
        Task {
            do {
                try await PhotoSaver.save(clip.cleanVideo)
                message = "Saved to Photos without the overlay."
            } catch {
                message = error.localizedDescription
            }
            isSaving = false
        }
    }
}

private extension View {
    func deleteConfirmation(_ clip: Binding<Clip?>, onDelete: @escaping () -> Void) -> some View {
        confirmationDialog("Delete this ride from FreerideCam?",
                           isPresented: Binding(get: { clip.wrappedValue != nil }, set: { if !$0 { clip.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: clip.wrappedValue) { item in
            Button("Delete", role: .destructive) {
                try? item.delete()
                onDelete()
            }
        } message: { item in
            Text(item.isPending || FileManager.default.fileExists(atPath: item.overlayVideo.path)
                 ? "This video isn't in Photos. Deleting it can't be undone."
                 : "The clean copy and the ride data are removed for good. Videos already saved to Photos stay there.")
        }
    }
}
