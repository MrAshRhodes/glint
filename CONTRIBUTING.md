# Contributing to Glint

Thanks for helping to make Glint better. This guide covers building, testing, how the code is organized, and how releases are made.

## Requirements

- macOS 14 (Sonoma) or later, Apple silicon or Intel.
- A Swift 5.9+ toolchain: either full Xcode (CI uses Xcode 26) or only the Command Line Tools (`xcode-select --install`). See [Command Line Tools only](#command-line-tools-only).
- Nothing else. There is no Xcode project; Glint is a SwiftPM package plus a few shell scripts. Its only third-party dependency is [Sparkle](https://sparkle-project.org), which SwiftPM resolves for you.

## Build, run, test

```sh
make help       # list every target
make build      # debug build of every target
make test       # run the test suite
make run        # assemble dist/Glint.app and open it
```

| Target | What it does |
| --- | --- |
| `make build` / `make release` | Debug / optimized build of every target. |
| `make test` | Runs the Swift Testing suite, one test at a time (see below). |
| `make app` | Assembles `dist/Glint.app` for this Mac and signs it, ad-hoc unless `GLINT_SIGN_IDENTITY` is set (`CONFIG=debug` for a debug build). See [Signing and permissions](#signing-and-permissions). |
| `make universal` | Same, with arm64 and x86_64 slices merged by `lipo`. |
| `make run` | `make app`, then opens the app. It is a menu bar app, so look for its icon in the menu bar. |
| `make install` | Builds and copies `Glint.app` to `INSTALL_DIR` (default `/Applications`; quit a running Glint first). |
| `make zip` / `make dmg` | Release packaging into `dist/`: a universal build, the archive and its `.sha256`. |
| `make tap` | Renders the Homebrew cask to `dist/glint.rb`. |
| `make prepare-release VERSION=X.Y.Z` | Writes `VERSION` and moves the changelog's Unreleased entries into a dated `X.Y.Z` section, updating the comparison links. |
| `make signing-cert` | Create a throwaway self-signed certificate for local/CI tests, never release credentials. See [Release signing](#release-signing). |
| `make icon` | Redraws `Resources/AppIcon.icns` and `docs/assets/icon-1024.png`. |
| `make clean` | Removes `.build` and `dist`. |

Every SwiftPM call goes through `Scripts/swiftw.sh`. With Xcode installed it is plain `swift`; on a Command Line Tools-only Mac it adds the flags described next.

`make test` and CI run the suite with `--no-parallel`, one test at a time. Many tests open real AppKit windows, which all share the one main thread. Run together on a small machine such as a 3-core CI runner, they queue behind each other and their timed waits expire although nothing is wrong. Pass the same flag when you call `swift test` yourself.

### Screenshot colour policy

Raw screenshot PNGs keep the `CGImage` profile returned by ScreenCaptureKit (or the
permitted `screencapture` fallback). Glint does not override the platform's still
capture colour space or merely relabel its pixels. The frozen-region copy preserves
a supported source output space. This preserves supplied Display P3 data; it does
not promise that every OS/display capture API returns Display P3. A native capture
comparison is required to establish that for a particular machine.

The editor loader and compositor convert into premultiplied RGBA8 sRGB with Core
Graphics colour management. Composed PNG/TIFF therefore retain sRGB and alpha;
JPEG is flattened onto white in sRGB before encoding. Colours outside sRGB may
clip during that intentional conversion; raw history is the uncomposed alternative.
The low-level export API keeps the input profile at original size for PNG/TIFF,
but a size-changing resample uses the same sRGB bitmap policy as the compositor.
A scale option that needs no resize leaves the profile unchanged. Clipboard PNG
and TIFF use the same encoding policy as equivalent files, including scale and
backing-scale inputs. Pasting into an app that ignores profiles is outside Glint's
control. Recording explicitly uses sRGB.

`ColourPolicyTests` covers equivalent in-gamut sRGB/Display P3 patches, neutral
gradients, saturated P3 input, alpha edges, composition, original/resized export,
and private-pasteboard representations. Comparisons are in a common colour-managed
sRGB space, not between differently tagged RGB bytes. The deterministic RGBA8
in-gamut patch tolerance is 3/255 per channel (5/255 for quality-1 JPEG patch
centres, away from compression boundaries); neutral gradients allow 1/255.
These are regression tolerances for the synthetic pipeline, not perceptual
thresholds or proof of display fidelity. Repeated normalization must not convert
an already-normalized bitmap again. DPI/logical-size tests are separate from
colour checks.

Live acceptance for #111 still requires displaying the sRGB and Display P3 charts
on a wide-gamut display, recording the OS/display/profile configuration, and
comparing native SDR captures with Glint raw files, composed PNG/JPEG, and pasted
images in a colour-managed viewer. Record profile tags and common-space in-gamut
errors separately from intentional out-of-gamut clipping. Check translucent edges
over both light and dark backgrounds. HDR/extended-range capture and display
tone mapping are outside this initial SDR policy and are not validated by these
8-bit fixtures.

### Profiling the capture overlay

Use an optimized build (`make app`, not `CONFIG=debug`). On a Mac with full Xcode,
record Time Profiler and Points of Interest in Instruments, filtering signposts to
subsystem `io.github.mrashrhodes.glint`, category `SelectionOverlay`. Keep cold
(first capture after launching a new process) and warm captures separate. Compare
the same before/after revisions, displays, backing scales, refresh rates and input
path: area cursor motion, dragging (including Shift), and window-hover changes.
The intervals are `OverlaySetup` (synchronous entry work), `WindowEnumeration`,
`PanelCreation`, `OverlayFirstDraw` (session entry through the first panel's draw),
`FirstDraw`/`Draw` (per-view drawing CPU work), and `MouseMoved`, `MouseDragged`,
`MouseDown`, `MouseUp`, and `KeyDown` (handler CPU work). `InvalidationToDraw` spans
the oldest pending visual invalidation through that view's next draw completion;
coalesced events do not reset it. Intervals aborted on close are marked `cancelled`
and must be excluded from latency percentiles. Correlate these with input dispatch
and frame traces: invalidation omits earlier event processing, and draw completion
is **not** screen presentation. Use a presentation trace or external measurement
for real event-to-paint latency. To judge presentation skew between displays, compare one
overlay's per-panel `PanelCreation` and `FirstDraw` intervals on two or more displays; the
panels are created and ordered in front one after another, and that order changes only if
visible skew is demonstrated.
Report sample counts, p50/p95, and individual stalls over 50 ms in the first two
seconds. Check the actual display budget (16.7 ms at 60 Hz; 8.3 ms at 120 Hz) without
claiming unmeasured refresh rates or hardware. Signposts must not include cursor
coordinates, window metadata, or captured contents.

`FirstDraw` and `Draw` begin records also report `rects` (the number of nonempty
rectangles), `covered` (their union area divided by the view area), and `bounding`
(their bounding-box area divided by the view area). Overlaps are counted once and
rectangles are clipped to the view bounds. `appkit=1` means these came from
`getRectsBeingDrawn` during AppKit drawing; `appkit=0` marks the `dirtyRect` fallback
used by direct/offscreen draws and is **not** an observed AppKit clip. Geometry is
summarized before the CPU draw interval starts, only while signposts are enabled;
no coordinates or display/window identifiers are logged. This instrumentation
has overhead outside `Draw`, so compare equally instrumented runs.

Do not infer full-display repainting from `dirtyRect` alone, or infer a disjoint
clip from calls to `setNeedsDisplay`. A bounded AppKit probe on macOS 26.6
(25G5065a), Apple M2 Max, found one full-view effective rectangle for diagonal
crosshair invalidations in a layer-backed 1000 x 700-point panel: both `covered`
and `bounding` were 1. Two separated small rectangles were coalesced to their
bounding box as well. This was an occluded synthetic panel on a 1x display
reporting a maximum of 50 Hz, **not** the live capture UI, a Retina measurement,
or a presentation trace. It motivates measuring the effective live clip rather
than treating the disjoint-clip CPU benchmark below as representative of AppKit.

For redraw acceptance, record display model, resolution, backing scale, configured
and measured refresh rate, and cold/warm sample counts for diagonal pointer motion,
selection resizing and window hover. Report `covered` and `bounding` p50/p95
alongside handler/`Draw` CPU p50/p95, `InvalidationToDraw`, and a separate frame
trace showing missed presentations. A warm pointer-only CPU p95 below 1 ms is a
provisional target, not a measured result or a substitute for the display's frame
budget. Check for trails, flicker and stale labels/selection holes on each display
and across mixed-scale/refresh boundaries. These live measurements remain
outstanding; no rendering change is justified solely by the synthetic probe.

Signpost intervals can also be collected without Xcode or changes to system logging
settings. Start the collector before exercising an instrumented build, and use a
different output file for each cold/warm run:

```sh
mkdir -p .build/overlay-traces
/usr/bin/log stream --signpost --level debug --style ndjson --timeout 60 \
  --predicate 'subsystem == "io.github.mrashrhodes.glint" AND category == "SelectionOverlay"' \
  > .build/overlay-traces/cold.ndjson
```

The `--signpost` flag is required; `--level debug` alone does not collect these
intervals. Pair begin/end records by process ID, signpost ID, and signpost name,
ignoring the collector's non-event header/footer and cancelled intervals. The
collector stops after 60 seconds. This measures the instrumented intervals, not
WindowServer presentation or main-thread work outside them; retain the live frame
trace requirement above. The command has been smoke-tested against the offscreen
harness, which confirms collection but does not validate live overlay latency.

A bounded, permission-free CPU comparison also works with Command Line Tools:

```sh
Scripts/benchmark-overlay.sh baseline HEAD  # immutable git sources copied under .build/benchmark
Scripts/benchmark-overlay.sh current        # snapshot of current working sources
# Optional: compare clipped dirty regions instead of identical full-bounds draws.
DRAW_MODE=damage Scripts/benchmark-overlay.sh baseline HEAD
DRAW_MODE=damage Scripts/benchmark-overlay.sh current
# Compare the same damage after coalescing it to its bounding box.
DRAW_MODE=bounding Scripts/benchmark-overlay.sh current
```

The `swiftc -O` harness uses an unshown 1728 × 1117-point bitmap at 2×, three fixed
scenarios, 20 fresh processes per scenario, and 120 subsequent draws per process.
`ROUNDS=1..30` and `FRAMES=1..1000` bound the run. Each run preserves source hashes,
toolchain/host metadata, raw `samples.jsonl`, and percentile `summary.json` in
`.build/benchmark`. First draw really is the first overlay draw in that process,
but OS caches are not reset; view initialization and state-update time are reported
separately. No capture UI, capture permission request, or global mouse event is used.
These are synchronous CPU drawing measurements, **not** real mouse latency, frame
presentation, or a substitute for the live cold/warm acceptance trace above. Run
comparisons sequentially with other builds and heavy background work stopped. Damage
mode models a single draw with the disjoint dirty-region clip, not separate draws
for overlapping strips. Bounding mode uses one bounding-box clip when damage is
nonempty, retaining zero-draw samples when nothing changes; full mode redraws the
entire view on every sample. The summaries include modeled dirty-area/bounding-box
fractions and rectangle counts. None of these modes observes AppKit's actual clip;
the input sequence is synthetic and unpaced. Fraction calculations run outside
the reported update/draw CPU intervals.

Reference CPU comparison for [#42](https://github.com/MrAshRhodes/glint/issues/42):
Apple M2 Max (Mac14,6), 32 GiB, macOS 26.6 (25G5065a), `swiftc -O`, baseline
`348266e6f8502d766c3ce9beefd5589686dcc080`, `DRAW_MODE=damage`, default run sizes.
Both runs were sequential, after tests/builds finished. Times below include state
update plus drawing, in milliseconds; each scenario has 20 fresh-process samples
and 2,400 warm samples. Physical display refresh rate is not part of this test.

| Scenario | First draw before p50/p95 | First draw after p50/p95 | Warm before p50/p95 | Warm after p50/p95 |
| --- | --- | --- | --- | --- |
| Area cursor | 26.852 / 41.412 | 26.532 / 30.770 | 18.052 / 18.801 | 0.302 / 0.347 |
| Area selection | 26.145 / 29.929 | 26.316 / 29.431 | 16.080 / 17.840 | 0.618 / 1.300 |
| Window hover | 26.973 / 30.038 | 27.266 / 31.244 | 18.546 / 19.700 | 0.001 / 4.746 |

The improvement is in repeated redraw work, including moves after the first draw
of a fresh session; **first-draw cost remains**. Window-hover samples include moves
within the same window, which now require no drawing. Neither run recorded a CPU
update/draw over 50 ms within its first two seconds, but this excludes setup and
real event scheduling and does not establish the live acceptance target. Live
cold/warm traces, perceived latency, and physical mixed-display verification remain
outstanding; the signpost collector above is available on a Command Line Tools-only
host, but still requires exercising the actual capture UI.
The per-sample JSONL, summaries, manifests and source snapshots for this comparison
are retained locally under `.build/benchmark/baseline-20261022T151935Z-44265` and
`.build/benchmark/current-20261022T152237Z-60304` (ignored build artifacts; rerun the
commands above on another checkout).

### Capture, editor and export signposts

The overlay intervals above begin once the overlay is running. The `Capture` category of the same subsystem
(`io.github.mrashrhodes.glint`) covers the rest of the path, so the two numbers that decide whether Glint feels like a
native screenshot can be read from one collection: **hotkey → first overlay frame** and **mouse-up →
clipboard/thumbnail**. The same method applies: an optimized build, cold and warm captures kept separate, and the same
revisions, displays and input path when comparing.

| Interval | Spans |
| --- | --- |
| `QueueDelay` | A global hotkey's callback arriving, through the main actor handling it. |
| `CaptureTotal` | `CapturePipeline.start` through the end of the capture task, tagged `trigger` (`hotkey`, `menu`, `url`, `timer`) and `mode` (`area`, `window`, `fullscreen`, `repeatLast`, `text`, `areaToClipboard`, `timer`). |
| `PermissionCheck` | The Screen Recording permission check that starts an area, window or full-screen capture. |
| `ShareableContent` | One ScreenCaptureKit shareable-content query: Glint's own refill after launch or a change of screens or session, a capture that had no usable kept snapshot (the overlay's freeze, a grab), a window grab. |
| `SnapTargets` | Building the overlay's edge-snap targets. Emitted through `OverlayPerformance`, which stays free of GlintCore. |
| `CaptureImage` | One ScreenCaptureKit screenshot call. |
| `SelectionToImage` | The selection finishing (mouse-up) to the captured image, including the settle wait, grab and crop. Interactive area, window and text captures. |
| `RawWrite` | Writing the raw screenshot. |
| `Recognize` | One text-recognition pass over an image: automatic redaction, Detect Text or Capture Text. A capture is recognised once per set of redaction settings, so a capture that is redacted and then edited shows one interval, not two. |
| `Render` | Compositing the look for a direct export (editor off, or a clipboard-only capture). |
| `OutputWrite` | Saving a direct export, including its encode. |
| `EncodePNG`, `EncodeTIFF`, `EncodeJPEG`, `EncodeHEIC` | One `Exporter.data` encode, nested inside `OutputWrite` and `export.drag`. The clipboard's PNG encode starts in the background right after `Pasteboard` begins and its TIFF encode runs when an app asks for it, so neither is nested in `Pasteboard`; a save that reuses the clipboard's PNG has no `EncodePNG` of its own. |
| `Pasteboard` | Putting the image on the clipboard as a promise, which is all it covers: the PNG is encoded afterwards in the background and the TIFF, made from the PNG, only when an app pastes it. |
| `QuickAccessShown` | Creating the thumbnail panel and putting it on screen. |
| `editor.open` | An editor model's creation to its first finished preview. Every editor kind (capture, reopened image or project, recording, preset designer) emits it. |
| `editor.render` | One preview render, off the main thread. |
| `export.copy` | The editor's Copy action: snapshot, off-main-actor final render, clipboard promise and the follow-up work. |
| `export.drag` | The editor's drag-out, from the drag starting: off-main-actor final render and writing the drag file. |

`CaptureTotal` includes the time the user spends choosing, so read latency from the stage intervals, not from its
duration. Its end message says how the capture task ended: `cancelled` for Esc or task cancellation, `failed` for a
capture or permission error. A failure after the image exists (render, save, clipboard) is tagged on that stage's own
interval (`Render`, `OutputWrite`, `Pasteboard`) and leaves `CaptureTotal` untagged, and a render retry runs inside the
same `CaptureTotal`. Intervals ended by cancellation or an error must be excluded from latency percentiles, as for the
overlay.

Only one capture runs at a time, but other work can overlap it: Reopen Last Image retention encodes in the background
after the previous capture, the clipboard's PNG is encoded in the background after `Pasteboard` ends, and an editor that
is already open keeps rendering previews. Each interval has its own opaque signpost ID and there is no capture
identifier, so attribute stage intervals to a `CaptureTotal` by time containment only while nothing else ran, and read
an `Encode*` interval that is not inside an `OutputWrite` or `export.drag` interval as other work (the clipboard's
background PNG or its TIFF, retention, an editor Save). Metadata is limited to the trigger
and mode on `CaptureTotal` and `eventAgeMs` on `QueueDelay`: never add coordinates, window titles, file paths or image
content.

Glint keeps ScreenCaptureKit's shareable content (displays, applications and windows: metadata, no pixels) between
captures, so a hotkey does not wait for the query. It is queried after launch and again once the screens or the session
have been quiet for a second (display change, wake, screens waking, session becoming active), only when Screen
Recording is already granted, and never prompts. Three events in the `Capture` category, with `displays=<count>` as
their only metadata, show how a capture got its content: `ShareableContentKept` (it used the snapshot kept from before
the hotkey), `ShareableContentQueried` (nothing usable was kept, so it queried for itself: expected for the first
capture after a change, and for every capture if Glint's own application is missing from the snapshot) and
`ShareableContentRetried` (a capture failed on a kept snapshot, which was dropped, and ran again on a new query). The
kept share is `Kept / (Kept + Queried)`. Read the first capture after a launch, wake or display change apart from warm
ones. Permission checks are not cached; `PermissionCheck` shows whether they need to be.

The two headline numbers come from timestamps across both categories:

- Hotkey → first overlay frame: the `QueueDelay` begin time minus its `eventAgeMs`, to the `OverlayFirstDraw` end
  (category `SelectionOverlay`).
- Mouse-up → clipboard: the `MouseUp` begin (`SelectionOverlay`) to the `Pasteboard` end, which is when the clipboard
  holds the image's promise. A paste that comes before the background `EncodePNG` has ended waits for it, so that
  interval's end is when the PNG itself is there. Mouse-up → thumbnail: the
  same begin to the `QuickAccessShown` end. With **Open editor after capture** on, neither runs: read `editor.open`
  instead, which begins when the editor model is created rather than at mouse-up, and `export.copy`.

`QueueDelay` measures the scheduling delay between the Carbon callback and the main actor; it does not show that App
Nap is the cause. `eventAgeMs` is `GetCurrentEventTime() − GetEventTime(event)`, both on Carbon's event clock, so no
value is subtracted across clocks. `GetCurrentEventTime()` was checked against `ProcessInfo.systemUptime`: they
agree to the digit, with a worst difference of 0.65 ms over 2,000 paired reads. A *real* hotkey event's timestamp was
not checked, because that needs a physical key press, so treat the hotkey → first frame start as unverified. As with
the overlay, `OverlayFirstDraw` and `QuickAccessShown` end at CPU-side milestones, not on-screen presentation; pair
them with a live frame trace for any input-to-visible-frame claim.

Collect both categories the same way as the overlay trace:

```sh
mkdir -p .build/capture-traces
/usr/bin/log stream --signpost --level debug --style ndjson --timeout 60 \
  --predicate 'subsystem == "io.github.mrashrhodes.glint" AND (category == "Capture" OR category == "SelectionOverlay")' \
  > .build/capture-traces/cold.ndjson
```

The command was smoke-tested only against unit-test runs, not live captures. Those runs produced matched begin and
end records for every interval above except `ShareableContent`, `CaptureImage` and `QuickAccessShown`, which the
tests stub and which need a live capture. `QueueDelay` came from a unit test, not a real hotkey press.

To measure the delay after idle, sleep and display changes
([#106](https://github.com/MrAshRhodes/glint/issues/106)), collect both categories into one file for the whole session
and read it with `Scripts/capture-latency.cjs`. Start the collector before launching Glint, so the first capture is a
real cold start (`--timeout` takes seconds, or a number with an `m`, `h` or `d` suffix):

```sh
mkdir -p .build/capture-traces
/usr/bin/log stream --signpost --level debug --style ndjson --timeout 1h \
  --predicate 'subsystem == "io.github.mrashrhodes.glint" AND (category == "Capture" OR category == "SelectionOverlay")' \
  > .build/capture-traces/idle-wake.ndjson
```

The script takes every hotkey capture (a completed `QueueDelay`; menu and URL captures have none), dates it by its key
press (the `QueueDelay` begin time minus `eventAgeMs`) and puts it in one scenario:

- `first`: no earlier Glint signpost from that process is in the trace.
- `idle`: at least 60 s (`--idle-seconds`) after that process's last Glint signpost, so wait a minute after the previous
  capture finished.
- `warm`: every other capture. A p95 over fewer than 20 samples is only the maximum, so take 20 or more of any scenario
  you want one for.
- A scenario you name, for the first capture after something the log cannot see: a wake from sleep, a display being
  connected or changed, switching to another user or unlocking the session. Right after the event run
  `date '+%Y-%m-%d %H:%M:%S%z'`, press the hotkey, and pass that time as `--marker NAME=TIME`, once per event.

```sh
node Scripts/capture-latency.cjs \
  --marker 'wake=2026-11-10 18:20:00+0100' --marker 'display=2026-11-10 18:42:10+0100' \
  .build/capture-traces/idle-wake.ndjson
```

Several files are merged (`-` reads standard input), `--json` prints JSON and `--help` lists the options. A marker
that no capture followed is listed in the report, which is also what happens when the stream ended while the Mac slept.
Whether `log stream` survives sleep was not checked, so confirm the file keeps growing after a wake and start another
collector file if it does not.

The table has a row per stretch of the path: *key event to hotkey callback* (`eventAgeMs`), *callback to main actor*
(`QueueDelay`), their sum *key event to main actor* (the hotkey dispatch), *main actor to first overlay frame* (what
runs in between, such as the permission check, the freeze and the overlay's setup; the stage intervals above show which
part moved) and *key event to first overlay frame*, the headline number. A p50 more than 20 ms over warm, or a p95
that much over warm with 20 or more samples on both sides, is marked `(investigate)`. That 20 ms is the issue's initial
diagnostic threshold (`--penalty-ms`), not a result or a budget. The report holds durations and counts only, so it
shows how long each stretch took, not why: telling App Nap from a cache rebuild, a power-state change or a display wake
needs Instruments.

*Key event to hotkey callback* is also the first check of a real hotkey event's timestamp, which the clock check above
could not make. An age near zero and never negative is what one clock gives. An age that is negative or not a number is
left out and counted under "invalid event age", and ages of seconds would point to two different clocks.

Idle wake-ups are not in the signposts. Read them on the same host, build and idle period from Activity Monitor's Energy
tab (*Idle Wake Ups*), or with `top`, which accepts `idlew` on macOS 26.6 although its man page does not list it:

```sh
top -l 2 -s 60 -pid "$(pgrep -x Glint)" -stats pid,command,idlew
```

`IDLEW` is a running total (a trailing `+` means it grew since the previous sample), so the second sample minus the
first is the wake-ups in that minute. A penalty over the threshold is a reason to investigate, not evidence for a
persistent activity assertion or a recurring timer: either needs these counts from before and after the change. Record
the host with every figure: model, macOS build, displays (count, resolution, scale, refresh rate), power source, Glint
revision and the sample count per scenario. A build that caches display or window metadata
([#102](https://github.com/MrAshRhodes/glint/issues/102)) can pay to rebuild it in the first capture after a display
change or wake, which this report cannot separate from other startup work, so compare it with a build without the cache.

The script has only been run on synthetic traces and on a trace from unit-test runs, never on a live hotkey session, so
no idle, wake or display-change figure is recorded here: that needs the live capture UI and a physical key press.

Provisional reference-host budgets (targets, **not** measured native performance): hotkey → first overlay frame
≤ 100 ms, mouse-up → clipboard ≤ 200 ms, mouse-up → thumbnail ≤ 250 ms. No cold/warm p50/p95 for 1080p and 5K
displays is recorded here: that needs the live capture UI and has not been measured yet.

### Profiling launch and idle work

Work done at launch and while idle is marked with signposts in subsystem `io.github.mrashrhodes.glint`.
Nothing is recorded unless a collector is attached, and the signposts carry no paths, shortcuts or captured
content. Category `Launch` has the intervals `HotkeySync` (registering the global shortcuts), `UpdaterSetup`,
`SettingsWindowBuild` (the first time Settings opens; launch does not build it), `StatusMenuBuild` (each time
the menu bar menu opens) and `RecentItems` (the Open Recent lookup inside it), and the events
`HotkeysRegistered` and `LaunchFinished`, which report the milliseconds since the process started. Category
`IdleWork` has `PermissionPoll`, one Screen Recording check, which runs only while the Permissions pane is
on screen.

```sh
mkdir -p .build/launch-traces
/usr/bin/log stream --signpost --level debug --style ndjson --timeout 60 \
  --predicate 'subsystem == "io.github.mrashrhodes.glint" AND (category == "Launch" OR category == "IdleWork")' \
  > .build/launch-traces/cold.ndjson
```

Start the collector before launching the build you are measuring, and pair begin/end records as for the
overlay above. `HotkeysRegistered` marks when the shortcuts were registered. It is not the time until a
shortcut press works, which the signposts do not measure: time that with a live launch-and-press trace. Keep
cold launches (a new process) apart from warm ones, compare the same revisions, hardware and permission
state, and report sample counts. To check idle work, collect for a few minutes with Settings never opened,
then with the Permissions pane open and then closed or on another tab: `PermissionPoll` should appear only
while the pane is on screen.

### Timing diagnostics and the performance guard

`Glint --diagnose --timing` times, on the machine it runs on, the stages between a capture starting and its image being
exported, and prints the result as JSON. It complements the signposts above: those need a person to perform an
instrumented capture, while this runs from a terminal and gives p50/p95 figures that can be pasted into an issue.

```sh
Glint.app/Contents/MacOS/Glint --diagnose --timing [--timing-iterations 50] [--timing-cold-runs 20] [--allow-screen-capture]
```

| Stage (JSON key) | One execution |
| --- | --- |
| `shareable_content` | One ScreenCaptureKit shareable-content query, which every capture starts with. Needs Screen Recording permission. |
| `display_grab` | One `SCScreenshotManager` grab of the main display from that content, as the frozen overlay background is taken. Needs permission **and** `--allow-screen-capture`. |
| `selection_snapshot` | `WindowEnumerator.selectionSnapshot()`, the metadata-only window list behind snapping. |
| `render_and_encode` | `Compositor.render` with the default look, then a PNG encode, of the grabbed frame, or of a generated 2880 × 1800 frame when no pixels were grabbed. |

**Cold** is a stage's first execution in a freshly launched Glint process. Each cold run starts the same executable
with the internal `--timing-probe` option, which runs every stage once, in the order above, and prints one line of
timings that the parent keeps. The operating system's caches are not reset between runs, and a later stage in a probe
inherits what an earlier one warmed (the grab follows the content query), so read a cold figure as "first use in a new
process", not "first use after boot". **Warm** is a repeat in the measuring process after one discarded warm-up.
`--timing-iterations` sets the warm repeats per stage (20 to 1000, default 50) and `--timing-cold-runs` the fresh
processes (0 to 100, default 20). A p95 over fewer than 20 samples is only the maximum, so such a summary says
`"p95_reliable": false`.

The JSON holds `schema_version`, `glint_version`, `macos`, `architecture`, the `options` used, the rendered `frame`
(`source` is `display` or `synthetic`) and the `definitions` of cold and warm. Under `cold` and `warm`, each stage has
a `failures` count and a `timing` with `count`, `min_ms`, `p50_ms`, `p95_ms`, `max_ms` and `p95_reliable`. A stage that
did not run is under `skipped` with its reason: no permission, or no consent.

Plain `--diagnose` stays the aggregate-only report. `--timing` adds durations only. It reads display pixels solely
because you passed `--allow-screen-capture`; nothing passes that flag on its own, so CI, timers and tests never grab
the screen, and a cold-run probe grabs only when its parent was given the flag. Errors are counted, never quoted, and
no window title, display name, identifier or pixel reaches the output. Screen Recording permission is checked for the
process that runs the command, which macOS may attribute to the terminal app that started it rather than to Glint;
that attribution has not been verified on hardware.

The **Performance** workflow (`.github/workflows/performance.yml`, job "Performance guard") is a tripwire for gross
slowdowns, not a latency test and not a required check. It runs every Monday at 04:17 UTC, from **Run workflow** in the
Actions tab, and on pull requests that change the benchmark or the guard themselves. It needs no permission, never
captures the screen, and uploads only timing numbers, the revision and the runner's hardware model as the
`performance-summary` artifact for 30 days. It runs three things:

1. `Scripts/benchmark-overlay.sh current` with `ROUNDS=5`, in `full` mode and again with `DRAW_MODE=damage`: three
   scenarios, a fresh process per round and 120 warm draws each. These are the synthetic CPU drawing measurements
   described above.
2. `ExportTimingTests`. Its `syntheticRetinaExportStaysWithinBudget` test runs only when `GLINT_EXPORT_BENCHMARK=1`:
   it renders and encodes a synthetic 2880 × 1800 frame at 2× (30 times after a warm-up, set with
   `GLINT_EXPORT_BENCHMARK_ITERATIONS`), fails by itself when the p95 passes `GLINT_RENDER_ENCODE_BUDGET_MS` (default
   5000), and writes its samples as JSON to `GLINT_EXPORT_BENCHMARK_OUTPUT`. It also asserts that the PNG's density is
   72 dpi times the backing scale and that it carries a colour profile. Which profile that is belongs to the export
   colour policy, not to this test.
3. `.github/scripts/perf-guard.cjs`, which reads those summaries and never any pixels. It compares them with the
   limits in the workflow's `env`, writes `guard-summary.json` and a table to the job summary, and exits 1 over a limit.
   It fails closed on a missing scenario, too few samples, an unknown draw mode or an export that did not use the
   synthetic frame, so a broken benchmark cannot pass. `node --test .github/scripts/perf-guard.test.cjs` covers it and
   runs in CI.

| Limit in `performance.yml` | Value | Compared with | Reference |
| --- | --- | --- | --- |
| `PERF_OVERLAY_FULL_WARM_P95_MS` | 300 ms | Warm update + draw p95 of each scenario, full redraw | 23 to 33 ms |
| `PERF_OVERLAY_DAMAGE_WARM_P95_MS` | 60 ms | The same with `DRAW_MODE=damage` | 0.5 to 5.8 ms |
| `PERF_OVERLAY_FIRST_DRAW_MAX_MS` | 3000 ms | Slowest first draw of each scenario over the 5 fresh processes, view setup included | 155 to 215 ms |
| `PERF_EXPORT_P95_MS` | 5000 ms | Synthetic render + encode p95 | 320 to 365 ms |

The reference column is one loaded Apple M2 Max (Mac14,6, macOS 26.6) at revision `4c12eb0`, with a debug build for the
export (`swift test`), not a runner. The limits are about ten times that because a shared runner is noisy and the job
must catch an order-of-magnitude regression, not drift. Tighten them from the uploaded summaries once enough scheduled
runs show how much the runner varies.

To rehearse it locally, take the same measurements and point the guard at them:

```sh
ROUNDS=5 Scripts/benchmark-overlay.sh current                 # prints its .build/benchmark/current-… directory
ROUNDS=5 DRAW_MODE=damage Scripts/benchmark-overlay.sh current
GLINT_EXPORT_BENCHMARK=1 GLINT_EXPORT_BENCHMARK_OUTPUT="$PWD/.build/export-summary.json" \
  Scripts/swiftw.sh test --no-parallel --filter ExportTimingTests
PERF_OVERLAY_FULL_WARM_P95_MS=300 PERF_OVERLAY_DAMAGE_WARM_P95_MS=60 \
PERF_OVERLAY_FIRST_DRAW_MAX_MS=3000 PERF_EXPORT_P95_MS=5000 \
  node .github/scripts/perf-guard.cjs --overlay full=<full summary.json> --overlay damage=<damage summary.json> \
    --export .build/export-summary.json
```

### Profiling the editor render

Every preview, copy and export of a capture renders it again, so the editor keeps what a change of look doesn't
touch: `RenderCache` holds the capture's sRGB copy and the capture with its annotations burned in, and
`ImageFileCache` holds decoded background, wallpaper and watermark images until their files change. A bounded,
permission-free CPU comparison also works with Command Line Tools:

```sh
Scripts/benchmark-editor-render.sh compare origin/main  # interleaved: that revision's GlintCore vs. the working tree
Scripts/benchmark-editor-render.sh baseline HEAD        # one side only, from immutable git sources
Scripts/benchmark-editor-render.sh current              # one side only, a snapshot of the working tree
```

The `swiftc -O` harness compiles each variant's `Sources/GlintCore` with `Scripts/EditorRenderBenchmark.swift` into one
module and runs every scenario in a fresh process on a synthetic capture that is never shown (`SIZE`, default
`5120x2880`; `SOURCE=p3|srgb`, default `p3`): a padding drag with 0, 12 or 40 annotations, a shadow drag and an
annotation drag with 12, a padding drag with a magnifier among the annotations (its lens snapshot is never cached, so
that case always bakes again), a cycle through every background kind including the desktop wallpaper, a
full-resolution export right after a preview, and a `stages` run that times conversion, annotation baking,
composition, file decoding and stand-ins for the thumbnail and the present step separately. `ROUNDS=1..30`
(default 5) and `FRAMES=2..500` (default 24) bound the run; the first frame of each process is reported apart from
the warm ones, with peak memory. Each run keeps a manifest (host, toolchain, load average before and after, source
hashes), the raw `samples.jsonl` and a percentile `summary.json` under `.build/benchmark/editor-render-*`. The numbers
are offscreen CPU time and memory on one host, **not** main-thread stalls, frame pacing, window-server presentation
or input latency. Run comparisons with other builds and heavy background work stopped, and check the live editor by
hand.

## Command Line Tools only

Glint builds without Xcode, with a few differences:

- SwiftPM's default build engine needs Xcode, so builds use `--build-system native`. `Scripts/swiftw.sh` adds it for you and the resulting deprecation warning can be ignored.
- Swift Testing ships inside the Command Line Tools but is not on the default search paths. `make test` passes the extra flags; spelled out, it is:

  ```sh
  CLT=/Library/Developer/CommandLineTools/Library/Developer
  swift test --build-system native --no-parallel \
    -Xswiftc -F -Xswiftc $CLT/Frameworks \
    -Xlinker -F -Xlinker $CLT/Frameworks \
    -Xlinker -rpath -Xlinker $CLT/Frameworks \
    -Xlinker -rpath -Xlinker $CLT/usr/lib
  ```

- There is no XCTest, `xcodebuild`, `ibtool` or `actool`. That is why tests use Swift Testing, the UI is built in code and the app icon is drawn by `Scripts/make_icon.swift` rather than compiled from an asset catalog.

`Scripts/swiftw.sh` reads three environment variables: `SWIFTW_MODE` (`auto`, `xcode` or `clt`; overrides toolchain detection), `SWIFTW_BUILD_SYSTEM` (always pass `--build-system <value>`) and `SWIFTW_VERBOSE=1` (print the final command).

## Project layout

```
Package.swift             Four targets plus the tests
Sources/GlintCore         Models, compositor/renderer, auto-balance, OCR + redaction, export, presets
Sources/GlintCapture      ScreenCaptureKit capture, selection overlay, window picker, global hotkeys
Sources/GlintEditor       Annotation editor: canvas, tools, inspector sidebar, export actions
Sources/Glint             App shell: menu bar item, preferences, quick-access overlay, URL scheme, in-app updates
Tests/GlintCoreTests      Swift Testing suites for GlintCore
Resources/                Info.plist, entitlements and the generated app icon
Scripts/                  Build, packaging and release scripts
packaging/homebrew/       Homebrew cask template
.github/workflows/        CI and release workflows
site/                     Static product site and user guide (GitHub Pages)
```

## Architecture

```
Glint (executable) ──► GlintCapture ──► GlintCore
        │
        ├────────────► GlintEditor  ──► GlintCore
        └────────────► GlintCore
```

- **GlintCore** is the foundation and has no dependency on the other targets. It holds the document model, the renderer that composites a screenshot onto a background, auto-balance, OCR and redaction, export, and presets. It stays free of windows and views so that it can be unit tested; Foundation, CoreGraphics, CoreImage, Accelerate and Vision are all fine here.
- **GlintCapture** turns "the user wants a screenshot" into an image: ScreenCaptureKit, the selection overlay, the window picker and the global hotkeys.
- **GlintEditor** is the annotation editor: the canvas, the tools and the inspector sidebar.
- **Glint** is the app shell. It owns the menu bar item, preferences, the quick-access overlay, the `glint://` URL scheme and in-app updates, and wires the other targets together. `Updates.swift` holds `UpdateController`, which decides whether this copy can update itself (a direct install with a valid feed and key), is managed by Homebrew, or can't update, and which owns the "Check for Updates…" action and the opt-in schedule. `SparkleUpdateEngine.swift` is the only file that talks to Sparkle; tests replace it with a fake `UpdateEngine`. `UpdatesSection.swift` is the Preferences → About view, and the pure policy (frequencies, Homebrew receipt checks, feed and key validation) lives in `GlintCore/UpdatePolicy.swift`.

## Adding a feature

1. Put the model and the logic in **GlintCore** and write the tests first in `Tests/GlintCoreTests` (`import Testing`, `@Suite`, `@Test`, `#expect`).
2. Build the user interface in **GlintEditor** (editing) or **GlintCapture** (capturing). Keep UI and ScreenCaptureKit types out of GlintCore.
3. Connect it in the **Glint** app shell: a menu item, a preference, a hotkey or a URL scheme command.
4. Run `make test`, then `make run` and try the feature by hand.
5. A new permission needs a usage description in `Resources/Info.plist`. New resources (images, strings) are declared in `Package.swift`; `Scripts/build_app.sh` copies every SwiftPM `*.bundle` into the app on its own.

## Code style

- Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/). Use four-space indentation and keep lines around 120 columns or fewer.
- Prefer value types, small focused files and `let` over `var`. Mark UI code `@MainActor`. Avoid `!` and `try!` outside tests.
- Document public API with `///` comments and explain why, not what.
- Do not add a third-party dependency without discussing it in an issue first. Sparkle is the only one today and is pinned in `Package.resolved`.

## Capture snapping and the content-detection gate

The first stage of [#43](https://github.com/MrAshRhodes/glint/issues/43) supports window bounds and display edges only. Window rectangles are sampled front-to-back once per selection session, with covered edge segments removed before interaction. This is geometry, not recognition of arbitrary content. It requires no new permission and no analysis screenshot. Keep candidate building out of mouse-move handlers, use global CG display points rather than physical pixels, and preserve raw input when applying temporary snapping.

### Offline content-edge investigation

`Scripts/probe_content_edges.swift` is a standalone, synthetic-only feasibility probe, **not app code**. Run it with `Scripts/swiftw.sh Scripts/probe_content_edges.swift`; to measure optimized detector time, compile it with `xcrun swiftc -O Scripts/probe_content_edges.swift -o /tmp/glint-content-probe` and run that executable. It never captures the desktop or reads/writes images, history or clipboard.

The baseline accepts axis-aligned contrast runs of at least 48 sample pixels with a grayscale step of at least 40/255, on bounded 512×320 inputs, capped at 64 candidates. These are proposed edge classes, not a general content detector. Ground truth labels the card/control boundaries as targets and decorative stripes/text as non-targets. One-to-one matching allows one sample pixel of coordinate/endpoint error:

| Synthetic fixture | True positives | False positives | Missed target edges |
| --- | ---: | ---: | ---: |
| High-contrast card | 4 | 0 | 0 |
| Low-contrast card | 0 | 0 | 4 |
| Uniform image | 0 | 0 | 0 |
| Decorative stripes | 0 | 40 | 0 |
| Short text-like strokes | 0 | 0 | 0 |
| Long rules/underlines | 0 | 20 | 0 |
| Card moved between snapshots | 4 | 0 | 0 |
| Small control below minimum length | 0 | 0 | 4 |

An optimized local run on 2026-10-22 measured 0.30–0.36 ms for the first detector invocation per fixture and 0.30–0.32 ms warm medians (25 iterations). These timings exclude screen acquisition, downsampling and overlay rendering; they are **not** first-capture or pointer-responsiveness measurements. Aggregate precision is 8/68 (11.8%) and recall 8/16 (50%) on this deliberately mixed set. Real desktop accuracy is unmeasured. Raising confidence from these pixel runs alone cannot distinguish decoration from a meaningful boundary; low-contrast/small targets are missed, and moving content changes candidates between snapshots. **Content detection remains disabled**, with no target-choice UI.

Before enabling a content mode, improve and measure the detector against representative images (including texture, text, low contrast and motion), define supported edge classes and acceptance thresholds, and add asynchronous cancellation/stale-result tests. Analysis must use an in-memory ScreenCaptureKit snapshot with `allowScreencaptureFallback = false`, excluding Glint's windows and requiring the existing Screen Recording grant. Never route analysis through the temporary-PNG fallback, history, export or clipboard. Snapshot acquisition must start only for an explicitly requested capture, not at launch or when opening Preferences (this is about pixels: ScreenCaptureKit's shareable content, which holds only display, application and window metadata, is kept ready ahead of a capture, see the signposts section). Freeze accepted targets for the drag, release buffers on completion/cancellation, and report permission/detection failure while retaining window/free selection. Permission-denial/cancellation integration checks remain a gate for this unshipped phase.

### Interactive release checks

After `make test` and `make app`, check the same selection through area, area-to-clipboard, OCR-area and timed-area capture. Check live menu/Preferences synchronization, restart persistence and reset. Verify Command-click, including a first click on a secondary display, reaches the non-activating panel without moving it; starting a selection while the hotkey's Command is still held settles to the saved setting once released; stationary Command press/release updates the preview; Shift makes a square in each quadrant; Shift-arrow nudges by 10 (the selection during a drag, otherwise the pointer); Space before a drag still switches area/window; and Return/Esc/right-click keep their existing behavior. Compare preview and output at partially occluded edges, with no nearby windows, at display boundaries, and across negative-coordinate/mixed-Retina display arrangements.

Check the selection overlay's transitions live, with at least two displays of different scales, and record what could not be exercised as unverified:

- **Cursor.** The crosshair shows on every display's panel, including a panel that is not key (for example a secondary display while another is key) and while Glint is not the active app, after switching area/window mode, and when the pointer moves from one display to another; the arrow returns when the selection ends. Cursor rects only apply to the key window and AppKit does not support cursor updates for an always-active tracking area, so the panels also set the crosshair from the enter and move events; that this holds for a non-key panel while Glint is inactive has not been observed, so check it first.
- **Hold Space during a drag.** The whole rectangle follows the pointer without resizing, stops at the display edge and comes back with the pointer, releasing Space resumes resizing without a jump, a held (repeating) Space does not switch mode, and releasing the mouse while Space is held captures the moved rectangle. Compare the captured pixels with the preview on the 1x and the 2x display. Two known limits to confirm rather than assume fixed: if Command is pressed while Space is held, AppKit may withhold the Space key-up, so release Space first (otherwise the move lasts until Space is pressed and released again or the mouse is released); and a Shift square held back by a display edge can resize abruptly when resizing resumes after the move, as it already does after an arrow nudge.
- **Arrow nudge, then mouse.** With and without a drag, nudge and then move the mouse at once: the pointer and rectangle continue from the nudged position, with no stall or lag from event suppression after the pointer warp. Change the pointer's event suppression only if a focused reproduction shows it is needed.
- **Space and display changes.** With the overlay open, switch Spaces (Control-arrow, Mission Control) and connect, disconnect or rearrange a display: the overlay closes without capturing, no panel stays on screen, the arrow cursor returns, and the next capture works. Try it while dragging, while Space is held and during the freeze.
- **Skew.** On two displays, compare the `PanelCreation` and `FirstDraw` signposts of one overlay, as described above, and look for panels that appear visibly late.

Profile both the first overlay and a warm overlay with snapping off/on. Record candidate preparation separately from input handling and drawing; synthetic geometry timings alone cannot establish that first-load lag ([#42](https://github.com/MrAshRhodes/glint/issues/42)) is unchanged. Do not enumerate windows, capture pixels or run a detector per pointer event.

## Capture focus and self-capture checks

After changing screenshot acquisition or selection, run the focused capture and pipeline tests with
`Scripts/swiftw.sh test --no-parallel --filter 'WindowEnumeratorTests|ImageGrabberTests|SelectionOverlayTests|SelectionSessionTests|SnappingSelectionTests|CaptureGeometryTests|ScreenCapturerTests|CaptureWindowLifecycleTests|CapturePipelineTests'`
and `make build`. Build the native app with `make app CONFIG=debug` for the checks below. Synthetic
image tests establish pixel routing and lifecycle behavior, not another app's actual focus behavior.

| Target | Native checks |
| --- | --- |
| Glint editor | Leave an unsaved annotation visible. With **Hide Glint windows while capturing** off, capture it by area, window, full screen and repeat-last. With the default on, confirm exclusion. Cancel with Esc/right-click and verify the same editor, annotations and undo history remain. |
| Raycast, Spotlight, menu-bar menu, context menu, popover | Start with each open, use capture hotkeys, and inspect actual area/window/full-screen/repeat output and OCR content. Verify floating panels, not just popup-menu-level windows. Use synthetic content without personal data. |
| Ordinary windows | Check independent-window capture, transparency, the shadow option, cursor setting, clipboard-only output and editor output. |
| Window timing | A window pick (and a timed window grab) does not wait for the overlay: `CaptureOptions.windowSettleDelay` defaults to 0, the window list read by the freeze is reused while the window's size still matches, and one fresh lookup covers a window that is missing, was resized, or follows a real `windowSettleDelay` wait. Spot-check ten apps (for example Finder, Safari, Terminal, Notes, System Settings, Xcode, a Chromium app, a window with a sheet or popover, a full-screen app and a menu-bar utility): compare each capture with the frozen preview for title-bar active state, focus rings, shadow and corners. Also pick a window and close, move or resize it right after the click, and change displays before the click. Any difference means setting `windowSettleDelay` back to `settleDelay`. Live area grabs (timed area) still wait only what is left of `settleDelay` since the overlay closed. |
| Timer and entry points | Select an area, reopen a popup during the countdown, and confirm the final image uses the new state. Clicking the menu bar or confirming a URL can dismiss popups before capture starts; preserve URL consent and document this limitation. |
| Displays and cleanup | Exercise negative display origins, mixed 1x/2x scales, secondary-display selection, Space (including holding it during a drag)/Return/Esc, arrow nudging followed by mouse motion, modifiers and snapping. Switch Spaces and change the display layout while selecting. Repeat success, cancellation, denied permission and capture errors; ensure no late panels, observers or retained snapshot buffers, and that the arrow cursor is restored. |

Use optimized cold/warm runs and the overlay signposts described above to compare snapshot acquisition
and first-presentation costs separately. Do not treat drawing CPU measurements as end-to-end latency.
Record unavailable applications or display arrangements as unverified, not passed. Recording
must remain live and must not inherit screenshot freezing.

## Reopen Last Image, Reopen Last Video and Output retention

Keeping copied and dragged images is opt-in ([#52](https://github.com/MrAshRhodes/glint/issues/52)). Keeping finished screen recordings for Reopen Last Video is a second, separate opt-in that follows the same rules and shares the retention period. Unit tests use temporary directories, a controllable clock, an injected trash closure and private `UserDefaults` suites, never your real Output folder or Trash.

### Retention release checks

After `make test` and `make app`, point Preferences → Output → History folder at a scratch folder and check both the menu bar menu and the File menu:

1. **Defaults.** After **Reset all preferences**, or when upgrading from a release without this feature, the toggle is off, the period is **Forever**, **Reopen Last Image** is dimmed, and copying, dragging and waiting save and remove nothing (no `.glint-output-index.json` appears).
2. **Copy, drag, reopen.** Turn on **Keep copied and dragged screenshots for reopening**. For editor **Copy ⌘C**, a clipboard-only capture (⌃⌥⌘5), **Copy to clipboard** after capture, **Drag to share** and a quick-access thumbnail drag: finish the action, close the editor or let the thumbnail disappear, replace the clipboard, then choose **Reopen Last Image**. It opens the composed image with annotations and redactions intact and no second frame or background, and repeating the action with the unchanged image creates no duplicate in `Output/`. A failed render keeps nothing; an unwritable Output folder shows a notification while the copy or drag still succeeds.
3. **Restart persistence.** Copy an image and quit Glint immediately. Glint waits up to three seconds for pending writes; if they are still running, it cancels that quit attempt and notifies you to quit again once saving finishes. After relaunching, **Reopen Last Image** still opens it and **Open Recent** lists it. Delete the newest kept file in Finder: the item opens the next newest image, or is dimmed when none is left; an unreadable file is reported and forgotten. Opening either menu must stay responsive during slow cleanup, and its Reopen item updates when the background availability check finishes. Unavailable ordinary recent files are hidden, not forgotten, so reconnecting their drive restores them.
4. **Other settings.** With **Save styled output** on, the kept image is the file already saved, not a second one. `Raw/`, files saved with Save or Save As, and files that were already in `Output/` are never changed.
5. **Cleanup.** Choose **1 day**. With Glint quit, set the `date` (seconds since 1970) of two kept images in the scratch `.glint-output-index.json` to more than a day ago, `touch` one of them, and add a symlink, a pre-existing image, a Raw image and a manual save, then relaunch. Shortly after launch only the untouched back-dated image moves to the Trash. The `touch`ed image stays and is no longer tracked, the other files stay, a file being dragged is skipped, and nothing is removed the instant the picker changes. Choosing **Forever** again removes nothing else.
6. **History off.** Turn **Keep history** off: the toggle is dimmed with an explanation, nothing new is kept or removed, and Glint never turns history back on. Turning it on again resumes keeping and cleanup.

### Recording retention release checks

Repeat with the same scratch history folder. These cover **Keep screen recordings for reopening** and **Reopen Last Video**, which sits right after **Reopen Last Image** in both menus:

7. **Recording defaults.** After **Reset all preferences**, or when upgrading from a release without this feature, the recording toggle is off, **Reopen Last Video** is dimmed, and finishing a recording keeps nothing (no `.mp4`, `.glint-recording-index.json` or `.glint-recording-presentation-*.json` appears in `Output/`). Closing the recording editor still deletes the clip.
8. **Keep, close, reopen.** Turn on **Keep screen recordings for reopening**, record a few seconds with the pointer moving and some clicks, and close the editor at once. **Reopen Last Video** opens the footage untrimmed and unstyled, with the clicks and pointer effects available again. Trim it, add a look, export a clip and close the editor: the kept `.mp4` in `Output/` is byte-for-byte unchanged, still reopens, and no `Glint Recording … .mp4` private copy is left in the temporary folder. Clips you export stay where you saved them and are never tracked.
9. **Independence.** With only the screenshot toggle on, a recording keeps nothing and **Reopen Last Video** stays dimmed while **Reopen Last Image** still works; with only the recording toggle on, it is the other way round. Turning the recording toggle off keeps what is already kept reopenable and stops keeping new recordings.
10. **Restart and quit.** Finish a recording and quit straight away. Glint waits up to three seconds for the copy; if it is still running, it cancels that quit and notifies you ("Recording is still being saved"). After relaunching, **Reopen Last Video** opens the recording. Delete the kept file in Finder: the item is dimmed, or opens the next newest recording. Replace the newest kept file with something that is not a video: Glint reports it, forgets it and leaves the file alone. An unwritable Output folder shows "Recording not kept for reopening" while the recording still opens in the editor. If the copy fails while Glint is waiting to quit (make the Output folder unwritable just after you finish the recording, then quit), Glint stays open and says "Your recording was not kept"; the editor still has the recording, and quitting again, once you have seen the message, quits.
11. **Recording cleanup.** Choose **1 day**. With Glint quit, set the `date` of two kept recordings in the scratch `.glint-recording-index.json` to more than a day ago, `touch` one of them and add a manually exported `.mp4` to `Output/`, then relaunch. Shortly after launch only the untouched back-dated recording moves to the Trash, together with its pointer data, which sits next to the clip in the Trash as `<clip name> pointer data.json` (nothing is deleted outright); the `touch`ed one stays and is no longer tracked (its pointer data also goes to the Trash), and the exported clip is never touched. Cleanup also expires kept screenshots under the same period, and a recording being reopened is skipped.
12. **Recordings with history off.** Turn **Keep history** off: both keep toggles are dimmed, **Reopen Last Video** is dimmed, and nothing new is kept or removed. Turning it on again resumes keeping, cleanup and reopening.
13. **Save As over a kept recording.** Reopen the last video, then **Save As…** and pick the kept `.mp4` in `Output/` itself, a symlink to it, the same path through a symlinked folder, a hard link to it in `Output/` and (on a volume that ignores case) the name in another case. Each fails with “… is a recording Glint keeps for Reopen Last Video” and the kept file is byte-for-byte unchanged. A different name, in `Output/` or anywhere else, saves normally and is never tracked or expired.
14. **Put Back.** After step 11, select the expired recording and its `<clip name> pointer data.json` in the Trash and choose **Put Back**. Open the status menu: **Reopen Last Video** is enabled again, reopening shows the original pointer and clicks, and the recording is not moved to the Trash again at the next cleanup (its period starts over). Repeat, but put back only the clip: it stays where it is, not yet tracked and untouched, **Reopen Last Video** stays dimmed until its pointer data is put back too, and **Save As…** onto it is refused as in step 13, because it is the very recording Glint is waiting to take back (even if the file was changed meanwhile). A duplicate of the clip made in Finder, or another file with the clip's name, is never taken for the recording.

## Product site

The dependency-free site in `site/` is published to <https://mrashrhodes.github.io/glint/> by `.github/workflows/pages.yml` on changes to that directory on `main`, or by manual workflow dispatch. The Pages publishing source must be **GitHub Actions**. Only `site/` is uploaded; research, source and build outputs are not published to Pages.

Preview with `python3 -m http.server 8000 --directory site` and visit <http://localhost:8000/>. Edit `index.html`, `guide.html`, `styles.css` and `site.js` directly. The Light Table shows real pre-rendered exports, not a browser editor: JavaScript adds subject/preset selection, an Original/Finished comparison and command copying. The static preview, installation instructions and guide remain useful without JavaScript. Keep all asset links relative for the `/glint/` project path (the custom 404 uses that absolute prefix).

Run `node --test .github/scripts/site.test.cjs` (Node.js 20+) for asset/link integrity and preview/clipboard regression coverage; CI runs it alongside the app tests. Also check the homepage, guide and 404 in a browser at desktop and narrow mobile widths, with keyboard navigation, reduced motion and JavaScript disabled. Preview requests are latest-wins: a failed or superseded image load must not change the displayed image or selected controls. The site follows the system light/dark preference by default; the header theme toggle (revealed by `site.js`) cycles System → Light → Dark, stores an explicit choice in `localStorage` as `glint-theme` and sets `<html data-theme>`. A small inline script in each page's `<head>` applies that choice before `styles.css` loads to avoid a flash; keep it identical on every page. Check both themes, including with JavaScript disabled.

`Scripts/make_site_assets.sh` draws original sample images and renders them through Glint. It needs a built app and `cwebp`; set `GLINT_BIN` to use a specific build. The fonts are self-hosted with their OFL license texts in `site/fonts/`. Do not add third-party product artwork or comparison branding.

## Packaging, releasing and signing

### Local packages

`make zip` and `make dmg` (or `Scripts/package_release.sh --version X.Y.Z`) build a universal app and write to `dist/`: `Glint-<version>.zip`, `Glint-<version>.dmg`, a `.sha256` file for each, and the Homebrew cask `glint.rb`. If the x86_64 slice cannot be built, `Scripts/build_app.sh --universal` falls back to arm64 only and says so; pass `--require-universal` to make that an error. The release workflow does.

These default local packages are not notarized and must not be published as releases. Without `GLINT_SPARKLE_PUBLIC_KEY`, ad-hoc builds warn that in-app updates are unavailable; builds using a signing identity refuse to proceed without the key. With Developer ID, notarization credentials and the public key configured, pass `--notarize --require-universal`; see the [signing and notarization guide](packaging/signing/README.md#local-packaging-and-verification).

### Cutting a release

1. On a branch from `main`, run `make prepare-release VERSION=X.Y.Z`. It moves the Unreleased entries in the [changelog](CHANGELOG.md) into a new `## [X.Y.Z] - YYYY-MM-DD` section dated today, leaves an empty Unreleased section, updates the version comparison links and writes `VERSION`. It refuses an empty Unreleased section, an existing version or a version older than the latest release. Review the result (adjust the date if the release happens on another day), open the usual issue-linked pull request, merge it to `main` and wait for CI to pass. CI runs `node .github/scripts/changelog.cjs check`, which validates the sections, dates, ordering and links.
2. Tag the merged commit and push the tag: `git tag v1.2.3 && git push origin v1.2.3`. Do not create the release by hand.
3. `.github/workflows/release.yml` first checks that `CHANGELOG.md` at the tag has a `## [1.2.3]` section and stops before building if it does not; to recover, delete the tag (`git push origin :refs/tags/v1.2.3 && git tag -d v1.2.3`), complete step 1 and tag again. It also checks the Sparkle public key and requires a build number higher than the latest release's. It then builds the universal app, signs it with Apple Developer ID, notarizes and staples the app and DMG (see [Release signing](#release-signing)), and verifies the stapled app inside the ZIP. For stable releases it also [signs the final ZIP and generates the signed update feed](packaging/signing/README.md#publishing-the-update-feed). Only then does it create the GitHub release with that changelog section followed by `.github/release-notes-header.md` as its notes and attach the ZIP, DMG and their final checksums, plus `appcast.xml` and its checksum for stable releases. Tags containing a `-` (for example `v1.3.0-beta.1`) are marked as prereleases, use the Unreleased entries as notes when they have no section of their own, and publish neither an update feed nor a tap update. They are never offered as in-app updates. Preview the notes with `node .github/scripts/changelog.cjs notes 1.2.3`.
4. Update the tap. If `TAP_GITHUB_TOKEN` is configured in the protected **release environment**, the workflow does it. Use a fine-grained token limited to Contents read/write on `MrAshRhodes/homebrew-tap`, not a repository-scoped secret; see the [credential setup and migration steps](packaging/signing/README.md#github-actions-setup). Otherwise, once the release workflow has finished, run `Scripts/update_tap.sh --version 1.2.3 --from-release`.

Published releases are immutable. The cask pins the sha256 of the release zip, and every build differs byte for byte, so replacing an asset would break `brew install` for everyone. The workflow therefore never overwrites an existing release: a re-run only retries the tap update, and `--from-release` always hashes the zip that is actually published. To rebuild a broken release, delete the release and its tag first, or cut a new version.

### Homebrew tap

Users install with `brew install --cask mrashrhodes/tap/glint`. The cask lives in the `MrAshRhodes/homebrew-tap` repository and is rendered from `packaging/homebrew/glint.rb.tmpl` by `Scripts/render_cask.sh`.

Homebrew copies are updated only by Homebrew: users quit Glint, run `brew update && brew upgrade --cask glint`, then reopen it. `brew update` alone does not upgrade the app. Glint detects Caskroom ownership, never starts Sparkle for that copy, and shows the command with a **Copy Command** button instead of an in-app update. A Caskroom symlink still pointing to a manually replaced app is deliberately treated as Homebrew-owned; a different recorded version produces a hint, not permission to replace it. See [Switching an install between Homebrew and direct downloads](https://mrashrhodes.github.io/glint/guide.html#switching-installs). Finish the tap update before announcing that Homebrew users can upgrade.

- Preview what a release would publish: `Scripts/update_tap.sh --version X.Y.Z --from-release --dry-run`. It prints the cask and diffs it against the tap without changing anything.
- Create the tap repository the first time (needs `gh auth login`): `Scripts/update_tap.sh --create`.
- The cask preserves quarantine and Gatekeeper checks. Publish only Developer ID-signed, notarized artifacts; never restore a quarantine-removal workaround.

### Signing and permissions

macOS ties the Screen Recording permission to the app's code signature, specifically its designated requirement. For an ad-hoc signature (`codesign --sign -`) that requirement is the build's own hash, so every rebuild looks like a different app: the old grant stops applying, even if Glint still looks switched on in System Settings ([#39](https://github.com/MrAshRhodes/glint/issues/39)). Developer ID builds instead use the Apple trust chain, team identifier and bundle identifier, allowing later builds to satisfy the same requirement.

- Local builds are signed ad-hoc by default, so after rebuilding you may have to grant the permission again: choose **Re-authorize Screen Recording…** in Preferences → About, or run `tccutil reset ScreenCapture io.github.mrashrhodes.glint`, then switch Glint on when macOS asks and relaunch. To avoid this, set `GLINT_SIGN_IDENTITY` to a code-signing identity of your own, for example a self-signed one created in Keychain Access. Switching between your build and an installed release still needs a re-grant, because they are signed with different certificates.
- The release pipeline requires **Developer ID Application** signing, hardened runtime and a secure timestamp. `GLINT_REQUIRE_STABLE_SIGNATURE=1` also prevents local builds or packages from using ad-hoc signing.
- Self-signed test builds have no Apple Team ID, so they omit the hardened runtime: its library validation would otherwise refuse the embedded Sparkle framework. Developer ID builds always enable it, and `Scripts/verify_signature.sh --require-developer-id` checks it on the app and Sparkle's nested executables.
- `Scripts/package_release.sh --notarize` requires Glint's Developer ID identity and configured notarization credentials, and fails unless the final artifacts pass ticket validation and Gatekeeper assessment. See [Release signing](#release-signing).
- Before installing or updating a downloaded build, follow the [manual-download verification steps](README.md#install) using the ZIP or DMG and its matching `.sha256` file from the same official release. Continue only when verification succeeds and reports `OK`; otherwise stop without installing or clearing quarantine. If Gatekeeper rejects the app, stop and investigate rather than bypassing the warning.

### Release signing

Glint uses Developer ID signing and notarization for direct GitHub/Homebrew distribution, not the Mac App Store. Follow the [maintainer signing guide](packaging/signing/README.md) for certificate setup, encrypted backup and recovery, the notarization API key, local packaging, and credentials in the protected GitHub **release** environment. In-app updates also require a separate [Sparkle EdDSA key pair](packaging/signing/README.md#sparkle-update-signing): keep its private key in an environment secret and its public key in an environment variable. The optional tap token belongs in that protected environment too.

The tag workflow requires the public Apple team and bundle requirements in `packaging/signing/`, notarizes and staples the app and DMG, verifies the app extracted from the ZIP, and generates checksums after stapling. Stable releases then generate the signed Sparkle feed from that final ZIP. Missing credentials, an invalid signature, incomplete notarization or Gatekeeper rejection stops publication. There is no unsigned or self-signed fallback. Temporary signing and notarization credentials are cleaned up even on failure.

Pull-request CI uses `make signing-cert` only to create a throwaway **test** identity outside the repository. `Scripts/check_signing_continuity.sh` verifies that a rebuilt app satisfies the previous build's requirement without exposing production credentials; it does not prove end-user TCC behavior. The helper cannot overwrite production requirements.

The first Developer ID update from 1.5.3 or earlier needs one Screen Recording re-grant because the legacy signing requirement changes. Subsequent same-team Developer ID updates should preserve the grant. Before renewing the certificate, verify the new build against the previous released app's actual requirement and perform the [manual upgrade checks](packaging/signing/README.md#permissions-renewal-and-tests). Never rotate production identity by running the test certificate helper.

### Environment variables

| Variable | Used by | Meaning |
| --- | --- | --- |
| `VERSION`, `CONFIG`, `INSTALL_DIR` | `make` | Release version, `release` or `debug`, install location. |
| `GLINT_SIGN_IDENTITY` | `build_app.sh`, `package_release.sh` | Code signing identity (default `-`, ad-hoc). Releases require Glint's Developer ID Application identity. |
| `GLINT_REQUIRE_STABLE_SIGNATURE` | `build_app.sh`, `package_release.sh` | `1` fails the build or package when the app would be signed ad-hoc. |
| `GLINT_SPARKLE_PUBLIC_KEY` | `build_app.sh`, `package_release.sh`, `generate_appcast.sh` | Public EdDSA key embedded in the app. Required with a signing identity; an ad-hoc build without it cannot update itself. Store as a **release environment variable**, not a secret. |
| `GLINT_SPARKLE_PRIVATE_KEY` | `generate_appcast.sh` | Private EdDSA key from a **release environment secret**, passed to Sparkle tools on standard input. Never put it in a repository variable. The generator has no Keychain fallback. |
| `GLINT_REQUIREMENT_FILE` | signing verification | Test requirement override; cannot replace the Apple policy enforced by `--require-developer-id` or `--require-notarized`. |
| `GLINT_NOTARY_PROFILE`, `GLINT_NOTARY_KEYCHAIN` | `notarize.sh` | Stored notarytool Keychain profile and optional keychain path. |
| `GLINT_NOTARY_KEY_PATH`, `GLINT_NOTARY_KEY_ID`, `GLINT_NOTARY_ISSUER_ID` | `notarize.sh` | Team API private-key path, key ID and issuer ID; all required when no profile is set. CI decodes the key from its environment secret. |
| `SWIFTW_MODE`, `SWIFTW_BUILD_SYSTEM`, `SWIFTW_VERBOSE` | `swiftw.sh` and everything that calls it | See [Command Line Tools only](#command-line-tools-only). `build_app.sh` defaults the build system to `native`. |
| `TAP_GITHUB_TOKEN` | `update_tap.sh` | Fine-grained token used to push to the tap (default: your `gh` login). CI reads it from a **release environment secret**. |

## Pull requests

Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report vulnerabilities
privately using the [security policy](SECURITY.md), not in a public issue.

Every change to `main` needs an issue and a pull request, including documentation, maintenance, dependency and workflow changes. Do not push directly to `main`.

1. Create or choose an issue in `MrAshRhodes/glint` that describes the change.
2. Create a focused branch from `main`, for example `feat/123-short-description`.
3. Open a pull request to `main` and put `Fixes #123` in its description, outside comments and code blocks. `Closes` and `Resolves` also work, as do same-repository issue URLs. A PR number, nonexistent issue or issue in another repository does not count. Existing closed issues are allowed for follow-up work.
4. Add or update tests for behavior changes. Run `make test` and `make app`; run `node --test .github/scripts/issue-link.test.cjs` when changing the issue-link policy, `node --test .github/scripts/changelog.test.cjs` when changing the changelog tooling and `node --test Scripts/capture-latency.test.cjs` when changing the hotkey latency report (Node.js 20+).
5. Record notable user-visible changes under Unreleased in the [changelog](CHANGELOG.md), grouped as Added, Changed, Deprecated, Removed, Fixed, or Security. Call out breaking changes and any action users need to take. These entries become the release notes, and CI fails if the changelog is malformed, for example when a `[#123]` reference has no link definition at the bottom of the file.
6. Resolve review conversations, bring the branch up to date and wait for the required **Build and test** and **Issue link** checks before merging.

The issue-link check runs again when a PR is opened, reopened, updated, marked ready or its description is edited. It reads the current description and verifies the referenced issues with a read-only token. Do not rename either required job without updating branch protection.

### Main branch protection

Branch protection is configured in GitHub under **Settings > Branches**, not by the CI workflow itself. `main` requires a pull request, resolved conversations, and both checks from GitHub Actions, with the branch up to date before merging. These requirements apply to administrators too; force-pushes and branch deletion are disabled.

No second-person approval is required, so a solo maintainer can merge their own PR after the checks pass. Maintainers should review changes to the policy workflow itself, since it is part of the proposed code on a `pull_request` run. The workflow has no write permissions or deployment secrets and never interpolates PR text into executable code. Normal CI must not receive an admin token to change branch protection.
