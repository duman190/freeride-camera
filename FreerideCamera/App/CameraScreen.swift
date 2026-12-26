import SwiftUI

struct CameraScreen: View {
    @Bindable var model: CameraModel
    @State private var showsClips = false

    var body: some View {
        GeometryReader { screen in
            let previewHeight = min(screen.size.height, screen.size.width * 16 / 9)
            ZStack(alignment: .top) {
                Color.black
                PreviewView(model: model)
                    .frame(width: screen.size.width, height: previewHeight)
                    .overlay(alignment: .bottom) { timer.padding(.bottom, 14) }
                    .overlay { problem }
                VStack(spacing: 6) {
                    Spacer()
                    zoomRow
                    shutterRow
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 22)
            }
        }
        .ignoresSafeArea()
        // Volume buttons and Camera Control start and stop recording, which works with gloves on.
        .onCameraCaptureEvent { event in
            if event.phase == .ended { model.toggleRecording() }
        }
        .alert("FreerideCam", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.message ?? "")
        }
        .sheet(isPresented: $showsClips, onDismiss: { Task { await model.refreshThumbnail() } }) { ClipsView() }
        .task { await model.refreshThumbnail() }
    }

    private var turn: Angle {
        // Turn icons the short way round.
        .degrees(Double(model.camera.screenRotation == 270 ? -90 : model.camera.screenRotation))
    }

    // MARK: Zoom

    private var zoomRow: some View {
        let state = model.camera
        let active = ZoomOption.active(in: state.zoomOptions, at: state.zoom)
        return HStack(spacing: 8) {
            ForEach(state.zoomOptions, id: \.self) { option in
                let isActive = option == active
                Button { model.select(option) } label: {
                    Text(isActive ? ZoomOption.text(state.zoom * state.displayMultiplier) + "x" : ZoomOption.text(option.display))
                        .font(.system(size: isActive ? 15 : 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isActive ? .yellow : .white)
                        .rotationEffect(turn)
                        .frame(width: 42, height: 42)
                        .background(.white.opacity(isActive ? 0.22 : 0.12), in: .circle)
                }
                .accessibilityLabel("\(ZoomOption.text(option.display))x zoom")
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .animation(.snappy, value: turn)
    }

    // MARK: Shutter

    private var shutterRow: some View {
        HStack {
            Button { showsClips = true } label: {
                Group {
                    if let thumbnail = model.thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.12)
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 10))
                .overlay { if model.isSaving { ProgressView() } }
            }
            .disabled(model.isSaving || model.isRecording)
            .accessibilityLabel("Rides")
            .frame(width: 104, alignment: .leading)

            Spacer()
            Button(action: model.toggleRecording) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4)
                    RoundedRectangle(cornerRadius: model.isRecording ? 7 : 29)
                        .fill(.red)
                        .frame(width: model.isRecording ? 30 : 56, height: model.isRecording ? 30 : 56)
                }
                .frame(width: 68, height: 68)
                .contentShape(.circle)
            }
            .disabled(model.isSaving || model.camera.problem != nil)
            .animation(.snappy, value: model.isRecording)
            .accessibilityLabel(model.isRecording ? "Stop recording" : "Record")
            Spacer()

            HStack(spacing: 8) {
                VStack(spacing: 0) {
                    qualityButton(model.camera.quality.resolution.rawValue, "Resolution", model.toggleResolution)
                    qualityButton("\(model.camera.quality.fps)", "Frames per second", model.toggleFrameRate)
                }
                Button(action: model.flip) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 21, weight: .medium))
                        .rotationEffect(turn)
                        .frame(width: 52, height: 52)
                        .background(.white.opacity(0.12), in: .circle)
                }
                .accessibilityLabel("Switch camera")
            }
            .frame(width: 104, alignment: .trailing)
            .opacity(model.isRecording ? 0.25 : 1)
            .disabled(model.isRecording)
        }
        .foregroundStyle(.white)
    }

    private func qualityButton(_ value: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .rotationEffect(turn)
                .frame(width: 40, height: 32)
                .contentShape(.rect)
        }
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }

    // MARK: Overlays

    @ViewBuilder private var timer: some View {
        if let start = model.recordingStart {
            Text(start, style: .timer)
                .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(.red, in: .capsule)
                .accessibilityLabel("Recording time")
        }
    }

    @ViewBuilder private var problem: some View {
        if let problem = model.camera.problem {
            switch problem {
            case .cameraDenied:
                notice("Camera access is off", "Turn it on in Settings to record.", offersSettings: true)
            case .unavailable(let reason):
                notice("Camera unavailable", reason, offersSettings: false)
            }
        } else if model.tracker.locationDenied {
            notice("Location is off", "Speed, altitude, resort and map need it.", offersSettings: true)
        }
    }

    private func notice(_ title: String, _ detail: String, offersSettings: Bool) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.headline)
            Text(detail).font(.subheadline).multilineTextAlignment(.center)
            if offersSettings {
                Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                    .font(.subheadline.bold())
                    .foregroundStyle(.yellow)
            }
        }
        .padding(18)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 16))
        .padding(40)
    }
}
