# FreerideCam

An iPhone camera that draws your ride onto the video: speed, altitude, slope angle, resort, weather, compass and your place on the trail map.

| Corner | Shows |
| --- | --- |
| Top left | Speed in mph, altitude in feet |
| Top right | Resort name, current weather, snow overnight or expected tonight |
| Bottom left | Slope angle, and a compass strip: where the camera points |
| Bottom right | Resort map turned uphill, like a printed trail map, with your position and the run you are on |

- **Lenses:** a button for every optical zoom your iPhone has (0.5x, 1x, 2x, 5x on a 15 Pro Max), pinch for anything between, front or rear camera.
- **Steep mode (S):** tap **S** next to 0.5x on the rear camera to film wide aimed down the slope. Before you hit record, a live horizon line and target band in the middle of the frame guide your downward angle (turning green with a gentle tap when the horizon sits in the upper 25–30%), then hide once recording starts. Pick **Std** (wider view, default) or **Cin** (stronger stabilization) above the zoom bar; zoom stays locked while recording in **S**.
- **Video:** HD or 4K at 30 or 60 fps, portrait or landscape. 4K is recorded by Apple's own recorder, as in the Camera app, with **HDR** on (10-bit, better highlights, files about 20% larger) or off (8-bit). Music keeps playing. The volume buttons and Camera Control also start and stop recording.
- **Both cameras:** the button under the camera switch films with the back and the front camera at once. The other camera shows in a small window under the weather; tap it to swap them, also while recording. Your video settings apply to both, and you get two separate original videos in Photos, each with sound. With two cameras an iPhone 15 Pro Max can't do 4K 60 (it uses 4K 30; HD 60 works) or the 5x lens, and it gets warmer.
- **Overlay when you want it:** every ride is saved once, as a clean video in Photos. The app keeps only the ride data, a few KB. Tap the thumbnail and open a ride to watch it with the overlay on or off, or use **Export** to add a second video with the overlay to Photos. Trim it in Photos with **Save Video** and the overlay follows; **Save Video as New Clip** makes a separate video that the app doesn't know. Delete a ride in the app or in Photos and it is gone from both; Photos keeps it in Recently Deleted for a while. To delete several, hold one in **Rides** and swipe over the others. Without access to Photos, rides stay in the app. Rides from older versions stay there too.
- **3D:** open a ride and turn on **3D**. The app works out how near everything is, on the phone and without a network (about 12 seconds for 10 seconds of video on an iPhone 15 Pro Max, up to 3 minutes of video), lets near things move against far ones and deepens the light and shade. Pause while **3D** is on to pick **Tilt** (**Off** by default to keep the full wide view and skyline, or **Low** / **High** to pitch further down the slope); your last choice is remembered for playback and export. **Export** saves what is on screen, with the overlay, in 3D or both. That takes about 13 more seconds for 10 seconds of 4K 60; a hot phone needs longer, and the app shows how much time is left. **Before and after** puts the untouched video beside it, or above it for wide videos. The camera rests while **Rides** or **History** is open.
- **Other videos:** tap **+** in **Rides** to add videos from Photos, for example from the Camera app, a GoPro or a 360 camera. They stay where they are; removing one from Rides doesn't delete it.
- **Slope angle:** how steep the slope under you is, straight down the fall line. It comes from height maps of the resort (a 10 m grid) and is corrected by how fast you are actually dropping. Cliffs and bumps smaller than about 20 m are smoothed out, and the map doesn't know today's snow. Don't use it to judge avalanche danger.
- **History:** tap the thumbnail, then **History**. Average and top speed, vertical, steepest slope, distance and more, per trail, resort, day and run, with charts. Runs are tracked while the app is open at a resort, recording or not. Lifts and waiting don't count. Reinstalling every 7 days keeps the history; deleting the app erases it. To keep a copy, use the Files app: On My iPhone → FreerideCam → History.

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

Maps are bundled, so detection and the trail map work without signal. Weather needs a connection now and then; the last report is kept for 4 hours. At a resort that isn't bundled, speed, altitude, compass and weather still show, but no slope angle.

To add one, append its OpenStreetMap outline to `RESORTS` in `Tools/build_resorts.py` and run:

```bash
python3 Tools/build_resorts.py
python3 Tools/build_terrain.py
```

Test results are in [docs/test-results](docs/test-results/README.md).

## Code

| Folder | Role |
| --- | --- |
| `Camera/` | Capture, lenses, rotation, file writing |
| `Ride/` | GPS, compass, slope angle, resort detection, weather, ride history |
| `HUD/` | Drawing the overlay, shared by preview, recording and playback |
| `Clips/` | Rides in Photos, playback and exporting |
| `Depth/` | The depth model and the 3D view |

The simulator has no camera, so it films a still picture. See `SimulatedCamera.swift` for its launch options.

## License

The code, the logo and everything else not listed here is under the [MIT License](LICENSE). These parts come from others and keep their own licenses:

| Part | From | License |
| --- | --- | --- |
| `FreerideCamera/Depth/VideoDepth.mlpackage` | [Video Depth Anything Small](https://github.com/DepthAnything/Video-Depth-Anything), converted to Core ML | [Apache 2.0](FreerideCamera/Depth/VideoDepth-LICENSE.txt) |
| `FreerideCamera/Resources/resorts.json` | © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors, reduced to resorts, runs and lifts | [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/), also for changed copies |
| `FreerideCamera/Resources/Terrain/`, U.S. resorts | 3DEP data courtesy of the U.S. Geological Survey | Public domain |
| `FreerideCamera/Resources/Terrain/`, Canadian resorts | [Terrain Tiles](https://registry.opendata.aws/terrain-tiles/) with data from Natural Resources Canada. Contains information licensed under the Open Government Licence – Canada. | [Open Government Licence – Canada](https://open.canada.ca/en/open-government-licence-canada) |
| Weather, loaded by the app | [Open-Meteo](https://open-meteo.com) | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), free for non-commercial use |

When you publish a video that shows the trail map, credit "© OpenStreetMap contributors", for example in the caption.

Open-Meteo receives the resort's coordinates, or yours rounded to about 1 km when you are not at a known resort.
