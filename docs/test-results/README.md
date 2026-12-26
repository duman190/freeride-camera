# Test results, 2026-12-25

## Unit tests: 24 of 24 passed

iPhone 17 Pro simulator, iOS 26.3.

| Test | Result |
| --- | --- |
| AltitudeTests.testEarlyWrongFixesAreNotShown | passed |
| AltitudeTests.testFollowsAFastDescentAndIgnoresASpike | passed |
| HUDTests.testCompassRedrawSpeed | passed |
| HUDTests.testSnowSummaryPicture | passed |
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
| RideTests.testOverlayAddedAfterRecording | passed |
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

## iPhone 15 Pro Max, real recordings

`RecordingDemo` passed: rear camera at 0.5x, 1x, 2x and 5x, and front camera at 1x, in 4K with sound.

Bugs it found:

| Bug | Cause | Fix | Checked on the iPhone |
| --- | --- | --- | --- |
| 4K 60 lost about half its frames | Slow encoder mode, and two 4K 60 videos at once is too much | Fast mode; in 4K the overlay is added after recording | No frames lost in the final 4K 60 and 4K 30 clips, front and rear; overlays finished in 1 to 13 s and the app reported no save errors |
| Selfie video repeated a strip at the edge | The camera's stabilization at 4K 60 | No selfie stabilization at 4K 60 | 0 of 6 clips with it off, 0 of 6 at 30 fps; 7 clips with it on had it |
| Saved selfies weren't mirrored | Not set | Mirrored like the preview | Yes, confirmed by the phone's owner |
| Altitude jumped after launch | Inaccurate first GPS fixes | Hidden until three accurate fixes agree | One launch: `--` for the first seconds of recording, then 4,705 ft, settling at 4,713 |

Final run, 4 clips (rear and front, at 4K 30 and 4K 60): no frame gaps and no repeated strip. Both fake GPS rides passed again on the same build.

## Simulator

- [Overlay on real snow: a sunlit slope enlarged from the Hell's Delight photo, and the whole photo](real-snow.jpg)
- [Overlay on the Hell's Delight photo, sideways, and on near-white snow](simulator-hells-delight.jpg)
- [Saved ride with the overlay on and off, and a frame of the recorded 4K file](simulator-hide-overlay.jpg)
- [10 inches of snow overnight, sample data on near-white](snow-overnight.jpg)
- [Logo on the Home Screen](simulator-home-screen.jpg)

## Not tested yet

- Long 4K 60 recording, and heat or battery drain in the cold
- Opening the finished overlay videos from Photos on the iPhone
- Sideways recording on the iPhone
- A real day on the mountain
