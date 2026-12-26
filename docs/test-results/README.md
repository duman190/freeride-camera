# Test results, 2026-12-25

## Unit tests: 20 of 20 passed

iPhone 17 Pro simulator, iOS 26.3.

| Test | Result |
| --- | --- |
| HUDTests.testCompassRedrawSpeed | passed |
| HUDTests.testEveryCornerIsReadableOnWhiteSnow | passed |
| HUDTests.testTilesSitInTheirCorners | passed |
| HUDTests.testUnknownResortHidesItsCorners | passed |
| HeadingTests.testCameraDirection | passed |
| HeadingTests.testCardinals | passed |
| HeadingTests.testSmoothingCrossesNorth | passed |
| RecorderTests.testHUDIsBurnedIntoTheVideo | passed |
| RecorderTests.testStoppingWithoutFramesFails | passed |
| ResortTests.testDetection | passed |
| ResortTests.testHellsDelightIsRecognised | passed |
| RideTests.testCleanCopyHasNoOverlay | passed |
| RideTests.testTimelineLookupAndSaving | passed |
| RotationTests.testHUDTurnsWithThePhone | passed |
| WeatherTests.testDecoding | passed |
| WeatherTests.testEverySymbolExists | passed |
| WeatherTests.testForecastWhenLastNightWasDry | passed |
| WeatherTests.testLastNightThenTonight | passed |
| ZoomTests.testActiveOption | passed |
| ZoomTests.testLensesOfEachPhone | passed |

## iPhone 15 Pro Max, iOS 27.2.1, with faked GPS

Both `RideDemo` rides passed.

| Ride | Resort shown | Run shown | Screenshot |
| --- | --- | --- | --- |
| Hell's Delight | Kirkwood | Hell's Delight | [view](iphone-kirkwood.jpg) |
| Mott Canyon | Heavenly | Hully Gully | [view](iphone-heavenly.jpg), [map after zooming in](iphone-heavenly-map-zoomed.jpg) |

## Simulator

- [Overlay on the Hell's Delight photo, sideways, and on near-white snow](simulator-hells-delight.jpg)
- [Saved ride with the overlay on and off, and a frame of the recorded 4K file](simulator-hide-overlay.jpg)
- [Logo on the Home Screen](simulator-home-screen.jpg)

## Not tested yet

- Long 4K 60 recording, and heat or battery drain in the cold
- Sideways recording and the front camera on the iPhone
- A real day on the mountain
- 45 of the 81 listed resorts are not bundled yet, because the public map servers were overloaded. `Tools/build_resorts.py` fetches them.
