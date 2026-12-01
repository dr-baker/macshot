# Macshot performance on Apple M3 Max

Measured December 1, 2026 on macOS 26.6.2 with 36 GiB of memory and Xcode 26.6. The baseline was `ecf987d` and the installed changes were merged in `c93d501`. Times below are medians in milliseconds.

## Capture, copy and editing

| Workflow | Before | After | Speedup |
|---|---:|---:|---:|
| Live capture to interactive overlay, 3456×2234 | 130.90 | 127.70 | 1.03× |
| Copy, 1920×1080 | 19.36 | 11.06 | 1.75× |
| Copy, 6016×3384 Retina | 167.02 | 80.96 | 2.06× |
| Copy with redactions, 3840×2160 | 72.08 | 35.96 | 2.00× |
| Copy with effects and Beautify window frame, 3840×2160 | 357.09 | 221.76 | 1.61× |
| Copy with a freshly rendered Accordion fold, 3840×2160 | 1,035.30 | 568.62 | 1.82× |
| Copy with a freshly rendered Accordion fold, 1920×1080 | 170.30 | 74.75 | 2.28× |
| Copy after the Accordion preview settled, 1920×1080 | 27.28 | 12.90 | 2.11× |
| Grab to rendered frame, plain screenshot | 6.00 | 1.27 | 4.72× |
| Drag to rendered frame, plain screenshot | 4.86 | 1.20 | 4.04× |
| Grab to rendered frame, screenshot with a background | 56.20 | 11.19 | 5.02× |
| Drag to rendered frame, screenshot with a background | 55.94 | 12.19 | 4.59× |

Live capture used the installed signed app on one display. Five capture commands per build were followed by Escape. The median includes screen acquisition and the first interactive overlay. On the original build, ScreenCaptureKit took 219 ms of a separate 285 ms first capture. Alternative on-demand APIs did not halve the wait while retaining the same capture settings.

Copy uses real editor Command-C routing with synthetic pixels, history and a private pasteboard. The endpoint reads both PNG and TIFF. Each iteration waits for its history write before the next one starts. Optimized XCTest builds had coverage off. We ran baseline, feature, feature, baseline, pooling ten timed copies per standard case and six per 1080p Accordion case. The older compiler-crashing video test file was excluded in both builds. The 4K cases render from scratch. The separate 1080p cases distinguish a cold presentation from a prepared one.

The editing fixture moves one filled rectangle among eight other annotations using real mouse events. Timing includes painting the resulting 1920×1080 frame in an offscreen Retina bitmap. Five interleaved Release processes per revision each measured twelve gestures per style. Full-redraw comparisons and before/after pixel hashes matched. Display refresh and input-device latency are outside this measurement.

## Capture overlay experiments

The installed app already prepares the overlay window before it needs the screenshot. In five live captures, the median ScreenCaptureKit call took 108.6 ms. The median from receiving the image to showing an interactive overlay was about 11 ms. These are medians of separate stages.

The table compares on-demand acquisition methods on the same 3456×2234 display. Each row used interleaved trials with half a second between requests. Times end when a full-resolution CGImage is available, before Macshot shows the overlay.

| Alternative | Existing rectangle request | Alternative | Samples per method |
|---|---:|---:|---:|
| Start a stream and convert the first complete frame | 112.5 ms | 77.0 ms | 12 |
| Screenshot with a prepared display filter | 124.5 ms | 111.0 ms | 12 |
| Same prepared filter, reversed trial order | 106.5 ms | 109.0 ms | 20 |
| Screenshot with a freshly enumerated display filter | 110.5 ms | 146.0 ms | 12 |

The stream preserved the display ICC profile but changed screenshot colors. A static panel with six solid sRGB colors gave identical repeated captures within each method. Even with an explicit BGRA stream, the methods differed by up to five levels per 8-bit channel inside the panel. The prepared-filter screenshot reproduced the panel and shadow pixels exactly, but its initial timing gain disappeared on the repeat run.

### Faster single-display capture with the cursor hidden

The fork now uses ScreenCaptureKit’s rectangle-only `captureImage(in:)` on a single display when the cursor is hidden. It checks the native pixel dimensions, RGB format, bit depth and painted corners. On a mismatch or error it retries with the existing configured screenshot. Cursor-on capture and multiple displays still use explicit configuration.

| Fixture | Configured screenshot | Rectangle-only screenshot | Samples per method |
|---|---:|---:|---:|
| Borderless panel with a shadow | 111 ms | 72 ms | 6 |
| Titled window with a shadow, reversed test order | 121 ms | 107.5 ms | 18 |

These are acquisition times through receipt of a full-resolution image. On the 3456×2234 display both methods returned the same color profile and pixel format. In all 18 titled-window trials the 590×434 pixel crop matched exactly in both native RGB and sRGB, including the title bar, wide-gamut colors and surrounding shadow. Positive controls with shadows disabled or the cursor enabled changed the expected pixels. A separate transient-menu trial matched the shadow but did not cover the menu body. The improved build has no new end-to-end overlay timing.

Macshot also skips the WindowServer window-list query when neither screenshot filename template uses `{window}`. The query took a median of 26.5 ms over 15 calls on this Mac and previously ran concurrently with capture. Its full duration cannot be counted as an overlay latency saving.

## Encoding, stitching and history

| Workflow | Before | After | Speedup |
|---|---:|---:|---:|
| Clipboard PNG encoding, ordinary | 12.92 | 3.07 | 4.21× |
| Clipboard PNG encoding, Retina | 127.34 | 28.58 | 4.46× |
| Clipboard PNG encoding, translucent | 12.87 | 4.68 | 2.75× |
| Clipboard PNG encoding, gradient | 12.82 | 2.75 | 4.67× |
| Two-frame scrolling capture, plain page | 27.17 | 11.13 | 2.44× |
| Two-frame scrolling capture, fixed header | 27.61 | 12.37 | 2.23× |
| GIF encoding, static screen | 57.04 | 26.24 | 2.17× |
| GIF encoding, moving cursor | 309.37 | 99.20 | 3.12× |
| GIF encoding, changing screen | 1,530.26 | 421.12 | 3.63× |
| Recent Captures menu preparation, first open | 29.58 | 25.20 | 1.17× |
| Recent Captures menu preparation, repeat open | 20.63 | 2.07 | 9.96× |

Encoder and stitch figures use seven samples from optimized standalone drivers. Both stitched canvases matched the expected pixels, and the PNG probe verified decoded pixels and color profiles. GIF timings include finalization. The three GIF fixtures produced byte-identical files. Parallel encoding increased measured peak memory for changing 1080p footage from 315 to 408 MiB. The frame queue caps outstanding work by both frame count and changed pixels.

The Recent Captures probe builds a native menu with 100 synthetic thumbnails in Debug. It records first-open time and the median of five subsequent preparations. The repeat case reuses thumbnail data and date formatting.

The controller supports live menu commands, capture logs, CPU sampling and fixture comparisons. [Run the profiling commands](local-development.md#drive-and-profile-macshot-pro-dev).
