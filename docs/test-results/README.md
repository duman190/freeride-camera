# Test results, 2026-12-25

## Unit tests: 45 of 45 passed

iPhone 17 Pro simulator, iOS 26.3.

| Test | Result |
| --- | --- |
| AltitudeTests.testEarlyWrongFixesAreNotShown | passed |
| AltitudeTests.testFollowsAFastDescentAndIgnoresASpike | passed |
| ExportTests.testStoppedExportEndsAndCanBeRepeated | passed |
| HUDTests.testCompassRedrawSpeed | passed |
| HUDTests.testEveryCornerIsReadableOnWhiteSnow | passed |
| HUDTests.testSnowSummaryPicture | passed |
| HUDTests.testTilesSitInTheirCorners | passed |
| HUDTests.testUnknownResortHidesItsCorners | passed |
| HeadingTests.testCameraDirection | passed |
| HeadingTests.testCardinals | passed |
| HeadingTests.testSmoothingCrossesNorth | passed |
| HistoryTests.testAnotherResortOrLostSignalEndsTheRun | passed |
| HistoryTests.testByTrailMatchesPerTrailInit | passed |
| HistoryTests.testGPSNoiseAddsNothing | passed |
| HistoryTests.testHistorySurvivesRelaunchAndDeletes | passed |
| HistoryTests.testLiftsAndWaitingAreLeftOut | passed |
| HistoryTests.testTrailsAreSplitAndCrossingsIgnored | passed |
| MovieRideTests.testEveryChangeIsLoggedInOrder | passed |
| PlacementTests.testHDRChoiceIsRememberedAndOldSettingsStillLoad | passed |
| PlacementTests.testOverlayGlowsInHDR | passed |
| PlacementTests.testOverlayIsUprightOnTurnedAndMirroredVideo | passed |
| PlacementTests.testTurnedHDRVideoKeepsItsFormat | passed |
| RecorderTests.testHUDIsBurnedIntoTheVideo | passed |
| RecorderTests.testStoppingWithoutFramesFails | passed |
| ResortTests.testDetection | passed |
| ResortTests.testFastParserMatchesJSONDecoder | passed |
| ResortTests.testHellsDelightIsRecognised | passed |
| RideTests.testHEVCSettingsMatchNativeIPhoneProfile | passed |
| RideTests.testOverlayAddedAfterRecording | passed |
| RideTests.testTimelineLookupAndSaving | passed |
| RotationTests.testHUDTurnsWithThePhone | passed |
| SlopeTests.testEveryResortHasAHeightMap | passed |
| SlopeTests.testKirkwoodHeightsAndSlopes | passed |
| SlopeTests.testMeasuredDropCorrectsTheMap | passed |
| SlopeTests.testShowsTheFallLineAlsoWhenCrossingTheSlope | passed |
| SwipeSelectionTests.testSwipeFromAPickedItemUnpicksAndStopsAtTheLast | passed |
| SwipeSelectionTests.testSwipePicksARangeAndLetsGoWhenGoingBack | passed |
| TrimTests.testOverlayStaysInStepWithATrimmedVideo | passed |
| TrimTests.testReadsATrimMadeInPhotos | passed |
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
| 4K 60 lost about half its frames | Slow encoder mode, and two 4K 60 videos at once is too much | In 4K the overlay is added after recording | No frames lost, see the comparison below |
| Selfie video repeated a strip at the edge | The camera's stabilization at 4K 60, when the app wrote the frames itself | Apple's movie recorder | Stabilization is on again; see below |
| Saved selfies weren't mirrored | Not set | Mirrored like the preview | Yes, confirmed by the phone's owner |
| Altitude jumped after launch | Inaccurate first GPS fixes | Hidden until three accurate fixes agree | One launch: `--` for the first seconds of recording, then 4,705 ft, settling at 4,713 |

Correction: checks before the comparison below only noticed gaps over 50 ms, so they missed single lost frames at 60 fps. They also ran while Xcode recorded the phone's screen, which uses the same video encoder and made every app lose frames.

## After the performance rewrite (commit 279992b)

| Check | Result |
| --- | --- |
| Recording on the iPhone, 4K 30 and 60, both cameras | No gap over 50 ms and no repeated strip in 4 clips; see the correction above |
| Resort and run lookup against the older code, 32,400 points | 18 differed, all on stretches shared by two runs; the older choice is back |
| GPU overlay drawing against Core Image | No visible difference |
| Starting a recording while an overlay is being made | **Crashed the app.** The export loop is rewritten; stopping it at 8 different moments and then finishing keeps every frame and all sound |

## Compared with Apple's Camera app

iPhone 15 Pro Max, rear camera, 4K 60, indoors, 8 to 13 seconds each, screen recording off. Every frame is counted. The views differ a little, so data rates are approximate.

| Recording | Frames lost | Data rate | Color |
| --- | --- | --- | --- |
| Apple's Camera app | 0 of 775 | 81 Mbps | 8-bit standard |
| FreerideCam, HDR off | 0 of 506 | 81 Mbps | 8-bit standard |
| FreerideCam, HDR on | 0 of 506 and 0 of 817 | 97 and 101 Mbps | 10-bit HDR, Dolby Vision |
| FreerideCam before, frames written by the app | 0 of 490 | 86 Mbps | 8-bit standard |

Selfies at 4K 60 with stabilization: the old way showed the repeated strip in at least 45 of 78 checked frames, Apple's recorder in 0 of 252 (3 clips).

The overlay version keeps every frame, the color format and about the same data rate as the original. Overlays took about 10 s for 6 s of 4K 60 on a warm phone.

## Clean videos in Photos

Simulator, with real taps:

| Check | Result |
| --- | --- |
| Recording | One clean video in Photos, only the ride data in the app |
| Export with overlay | A second video in Photos, nothing left behind in the app |
| Photos access refused | The ride stays in the app, and moves to Photos once access is on |
| Delete in the app | iOS asks. No keeps the ride, yes removes it from the app and Photos |
| Delete in Photos | The ride disappears from the app |
| Trim in Photos, 5.9 s to 3.3 s | The app plays and exports the same 3.3 s, with the overlay in step |

## Slope angle

- Kirkwood heights match the USGS point service within 2 m at five places.
- Hell's Delight averages about 30°, Funny Bunny under 12°.
- All 81 resorts have a height map that covers their lifts and runs.
- Crossing a slope, standing, lifts and bad GPS altitude are covered by `SlopeTests`.
- [Slope angle and compass strip, sample data](slope-angle.jpg)

## History

- Lifts, waiting, GPS noise, speed spikes and crossed trails are covered by `HistoryTests`.
- Both fake iPhone rides appear in the history under the right resort and trail.
- Installing the app again over itself kept the history unchanged (simulator).

## Simulator

- [History with charts, sample data](simulator-history.jpg)
- [Overlay on real snow: a sunlit slope enlarged from the Hell's Delight photo, and the whole photo](real-snow.jpg)
- [Overlay on the Hell's Delight photo, sideways, and on near-white snow](simulator-hells-delight.jpg)
- [Saved ride with the overlay on and off, and a frame of the recorded 4K file](simulator-hide-overlay.jpg)
- [10 inches of snow overnight, sample data on near-white](snow-overnight.jpg)
- [Logo on the Home Screen](simulator-home-screen.jpg)

## Not tested yet

- Long 4K 60 recording, and heat or battery drain in the cold
- Sideways recording on the iPhone
- History on a real day on the mountain, with real lifts and GPS
- The slope angle on a real slope
- Recording into Photos, trimming and exporting on the iPhone with this version
- Other edits in Photos, such as crops and filters: the app ignores them
