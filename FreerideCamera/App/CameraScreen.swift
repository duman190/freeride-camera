import SwiftUI

struct CameraScreen: View {
    @Bindable var model: CameraModel
    @State private var showsClips = false

    var body: some View {
        GeometryReader { screen in
            let previewHeight = min(screen.size.height, screen.size.width * 16 / 9)
            ZStack(alignment: .top) {
                Color.black
                PreviewView(
                    model: model,
                    rotation: model.camera.screenRotation,
                    isDual: model.isDual,
                    isFront: model.camera.isFront,
                    showsHorizonGuide: model.camera.isSteep && !model.isRecording && !model.isDual && !model.camera.isFront,
                    previewLongSideFOV: model.camera.previewLongSideFOV,
                    steepStabilization: model.steepStabilization
                )
                    .frame(width: screen.size.width, height: previewHeight)
                    .overlay(alignment: .bottom) { StatusOverlays(model: model).padding(.bottom, 14) }
                    .overlay { ProblemOverlay(model: model) }
                VStack(spacing: 6) {
                    Spacer()
                    if !model.isDual, !model.camera.isFront, model.camera.isSteep, !model.isRecording {
                        SteepStabilizationBar(model: model)
                    }
                    ZoomRow(model: model)
                    ShutterRow(model: model, showsClips: $showsClips)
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
        .alert("FreerideCam", isPresented: Binding(get: { model.message != nil && !showsClips }, set: { if !$0 { model.message = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.message ?? "")
        }
        .onChange(of: showsClips) { model.isCameraCovered = showsClips }
        .sheet(isPresented: $showsClips, onDismiss: { Task { await model.refreshThumbnail() } }) {
            TabView {
                Tab("Rides", systemImage: "video") { ClipsView(model: model) { showsClips = false } }
                Tab("History", systemImage: "chart.bar.xaxis") { HistoryView(history: model.tracker.history) { showsClips = false } }
            }
        }
        .task { await model.refreshThumbnail() }
    }
}

private func iconTurn(for rotation: Int) -> Angle {
    // Turn icons the short way round.
    .degrees(Double(rotation == 270 ? -90 : rotation))
}

/// Isolated subview so high-frequency pinch/ramp zoom updates never re-evaluate the shutter bar or preview.
private struct ZoomRow: View {
    let model: CameraModel

    var body: some View {
        let options = model.camera.zoomOptions
        let zoom = model.zoom
        let multiplier = model.camera.displayMultiplier
        let turn = iconTurn(for: model.camera.screenRotation)
        let active = ZoomOption.active(in: options, at: zoom)
        let showsSteep = !model.isDual && !model.camera.isFront && !options.isEmpty
        let isSteep = model.camera.isSteep
        let lockedInSteep = model.isRecording && isSteep
        HStack(spacing: 8) {
            if showsSteep {
                Button { model.selectSteep() } label: {
                    Text("S")
                        .font(.system(size: isSteep ? 15 : 13, weight: .bold, design: .rounded))
                        .foregroundStyle(isSteep ? .yellow : .white)
                        .rotationEffect(turn)
                        .frame(width: 42, height: 42)
                        .background(.white.opacity(isSteep ? 0.22 : 0.12), in: .circle)
                }
                .disabled(model.isRecording || model.isSaving)
                .opacity(model.isRecording && !isSteep ? 0.3 : 1)
                .accessibilityLabel("Steep mode")
                .accessibilityAddTraits(isSteep ? .isSelected : [])
            }
            ForEach(options, id: \.self) { option in
                let isActive = !isSteep && option == active
                Button { model.select(option) } label: {
                    Text(isActive ? ZoomOption.text(zoom * multiplier) + "x" : ZoomOption.text(option.display))
                        .font(.system(size: isActive ? 15 : 13, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isActive ? .yellow : .white)
                        .rotationEffect(turn)
                        .frame(width: 42, height: 42)
                        .background(.white.opacity(isActive ? 0.22 : 0.12), in: .circle)
                }
                .disabled(lockedInSteep)
                .accessibilityLabel("\(ZoomOption.text(option.display))x zoom")
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .animation(.snappy, value: turn)
        .opacity(lockedInSteep ? 0.3 : 1)
    }
}

/// Compact stabilization switcher shown only when `S` mode is active and not recording.
private struct SteepStabilizationBar: View {
    let model: CameraModel

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SteepStabilization.allCases, id: \.self) { option in
                let selected = model.steepStabilization == option
                Button { model.selectSteepStabilization(option) } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .fixedSize()
                        .foregroundStyle(selected ? .black : .white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(selected ? Color.yellow : Color.white.opacity(0.14), in: .capsule)
                }
                .disabled(model.isRecording || model.isSaving)
                .accessibilityLabel("\(option == .standard ? "Standard" : "Cinematic") stabilization")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.black.opacity(0.55), in: .capsule)
    }
}

private struct ShutterRow: View {
    let model: CameraModel
    @Binding var showsClips: Bool

    var body: some View {
        let turn = iconTurn(for: model.camera.screenRotation)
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
            .accessibilityLabel("Rides and history")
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
                    qualityButton(model.camera.quality.resolution.rawValue, "Resolution", turn: turn, model.toggleResolution)
                    qualityButton("\(model.camera.quality.fps)", "Frames per second", turn: turn, model.toggleFrameRate)
                    if model.camera.quality.resolution == .uhd {
                        let on = model.camera.quality.hdr
                        qualityButton("HDR", "HDR", turn: turn, model.toggleHDR)
                            .opacity(on ? 1 : 0.6)
                            .overlay { if !on { Rectangle().fill(.white).frame(width: 34, height: 1.5).rotationEffect(turn).allowsHitTesting(false) } }
                            .accessibilityValue(on ? "On" : "Off")
                    }
                }
                VStack(spacing: 8) {
                    cameraButton("arrow.triangle.2.circlepath", "Switch camera", turn: turn, model.flip)
                    if CameraModel.canFilmWithBoth {
                        cameraButton("pip.fill", "Both cameras", turn: turn, isOn: model.isDual, model.toggleDual)
                            .disabled(model.isSaving || model.camera.problem == .cameraDenied)
                            .accessibilityValue(model.isDual ? "On" : "Off")
                    }
                }
            }
            .frame(width: 104, alignment: .trailing)
            .opacity(model.isRecording ? 0.25 : 1)
            .disabled(model.isRecording)
        }
        .foregroundStyle(.white)
    }

    private func cameraButton(_ symbol: String, _ name: String, turn: Angle, isOn: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(isOn ? .yellow : .white)
                .rotationEffect(turn)
                .frame(width: 48, height: 48)
                .background(.white.opacity(isOn ? 0.22 : 0.12), in: .circle)
        }
        .accessibilityLabel(name)
    }

    private func qualityButton(_ value: String, _ name: String, turn: Angle, _ action: @escaping () -> Void) -> some View {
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
}

private struct StatusOverlays: View {
    let model: CameraModel

    var body: some View {
        VStack {
            if let start = model.recordingStart {
                Text(start, style: .timer)
                    .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(.red, in: .capsule)
                    .accessibilityLabel("Recording time")
            }
            if !model.exporting.isEmpty, !model.isRecording {
                Label("Exporting…", systemImage: "wand.and.stars")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.5), in: .capsule)
                    .accessibilityHint("Keep the app open. The video with the overlay then appears in Photos.")
            }
        }
    }
}

private struct ProblemOverlay: View {
    let model: CameraModel

    var body: some View {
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
