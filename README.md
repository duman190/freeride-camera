# FreerideCam

An iPhone camera that draws your ride onto the video: speed, altitude, resort, weather, compass and your place on the trail map.

| Corner | Shows |
| --- | --- |
| Top left | Speed in mph, altitude in feet |
| Top right | Resort name, current weather, snow overnight or expected tonight |
| Bottom left | Compass: where the camera points |
| Bottom right | Resort map turned uphill, like a printed trail map, with your position and the run you are on |

- **Lenses:** a button for every optical zoom your iPhone has (0.5x, 1x, 2x, 5x on a 15 Pro Max), pinch for anything between, front or rear camera.
- **Video:** HD or 4K at 30 or 60 fps, portrait or landscape. 4K is recorded by Apple's own recorder, as in the Camera app, with **HDR** on (10-bit, better highlights, files about 20% larger) or off (8-bit). Music keeps playing. The volume buttons and Camera Control also start and stop recording.
- **Hide the overlay later:** the version with the overlay goes to Photos. A clean copy stays in the app: tap the thumbnail, open a ride, switch **Overlay** off, or **Save without overlay**. In 4K the phone can only write one video at a time, so the overlay is added right after recording: keep the app open until it finishes. Clean copies take as much space as the video, so delete rides you are done with.
- **History:** tap the thumbnail, then **History**. Average and top speed, vertical, distance and more, per trail, resort, day and run, with charts. Runs are tracked while the app is open at a resort, recording or not. Lifts and waiting don't count. Reinstalling every 7 days keeps the history; deleting the app erases it. To keep a copy, use the Files app: On My iPhone → FreerideCam → History.

## Install on your iPhone

You need Xcode 26 and iOS 18 or later.

1. Xcode → Settings → Accounts: add your Apple ID.
2. iPhone → Settings → Privacy & Security → Developer Mode: turn it on and restart.
3. Open `FreerideCamera.xcodeproj`. In the FreerideCamera target, under Signing & Capabilities, choose your team. If the bundle identifier is taken, change it.
4. Pick your iPhone and press Run. With a free Apple ID, also trust the developer under iPhone → Settings → General → VPN & Device Management, and reinstall every 7 days.

## Try it away from the mountain

This fakes rides on your connected iPhone, down Hell's Delight at Kirkwood and Mott Canyon at Heavenly:

```bash
xcodebuild test -project FreerideCamera.xcodeproj -scheme RideDemo -only-testing:RideDemo/RideDemo -destination 'platform=iOS,name=<your iPhone>' -allowProvisioningUpdates
```

## Resorts

Maps are bundled, so detection and the trail map work without signal. Weather needs a connection now and then; the last report is kept for 4 hours. At a resort that isn't bundled, speed, altitude, compass and weather still show.

To add one, append its OpenStreetMap outline to `RESORTS` in `Tools/build_resorts.py` and run:

```bash
python3 Tools/build_resorts.py
```

Test results are in [docs/test-results](docs/test-results/README.md).

## Code

| Folder | Role |
| --- | --- |
| `Camera/` | Capture, lenses, rotation, file writing |
| `Ride/` | GPS, compass, resort detection, weather, ride history |
| `HUD/` | Drawing the overlay, shared by preview, recording and playback |
| `Clips/` | Saved rides and hiding the overlay |

The simulator has no camera, so it films a still picture. See `SimulatedCamera.swift` for its launch options.

## Data

Map data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors, ODbL. Weather by [Open-Meteo](https://open-meteo.com) (CC BY 4.0, free for non-commercial use); it receives the resort's coordinates, or yours rounded to about 1 km when you are not at a known resort.
