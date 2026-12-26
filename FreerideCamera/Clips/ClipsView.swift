import AVKit
import SwiftUI

struct ClipsView: View {
    @State private var clips = Clip.all()
    @State private var pendingDelete: Clip?
    @Environment(\.dismiss) private var dismiss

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
                if clips.isEmpty { ContentUnavailableView("No rides yet", systemImage: "video", description: Text("Your recordings appear here.")) }
            }
            .navigationTitle("Rides")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .navigationDestination(for: Clip.self) { clip in
                ClipPlayer(clip: clip) { clips = Clip.all() }
            }
            .deleteConfirmation($pendingDelete) { clips = Clip.all() }
        }
    }
}

private struct ClipThumbnail: View {
    let clip: Clip
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .contentShape(.rect)
            .task { image = await clip.thumbnail() }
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
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            engine.setSize(size)
            videoSize = size
        }
        if let data = try? Data(contentsOf: clip.timelineFile),
           let saved = try? JSONDecoder().decode(RideTimeline.self, from: data), !saved.entries.isEmpty {
            engine.update(saved.entries[0].data)
            timeline = saved
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [engine] time in
                if let data = saved.data(at: time.seconds) { engine.update(data) }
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
            Text(FileManager.default.fileExists(atPath: item.overlayVideo.path)
                 ? "This video isn't in Photos. Deleting it can't be undone."
                 : "The clean copy and the ride data are removed for good. Videos already saved to Photos stay there.")
        }
    }
}
