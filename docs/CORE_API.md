# GlintCore public API

`import GlintCore`. All value types are `Codable, Equatable, Sendable`. Pixel images are `CGImage`
(sRGB, RGBA8 premultiplied). **Image space = pixels, origin top-left, y down** (annotations, OCR boxes,
crop rects). Units for `RenderSettings` lengths are *points*; the compositor multiplies by `backingScale`
(after flooring to an integer number of points,).

## Colour / image utilities (`Utilities.swift`)
- `RGBAColor(r,g,b,a)` (0…1) · `RGBAColor(hex:"#RRGGBB[AA]")?` · `.hexString` · `.cgColor` · `.nsColor` ·
  `RGBAColor.white/.black/.red/.clear`.
- `ColorSpaces.sRGB`; `GlintImageIO.load(url:) -> CGImage?` (EXIF-orientation applied), `GlintImageIO.load(data:)`,
  `CGImage.glintSRGB() -> CGImage` (convert; returns the image itself when `isGlintSRGB`), `GlintBitmap.makeContext(width:height:)`,
  `CGImage.glintCropped(to: CGRect)`, `CGImage.glintThumbnail(maxPixelSide:) -> CGImage` (a downscaled copy with the
  same aspect ratio and transparency; an image that already fits is returned as is, never enlarged).

## Models
- `BackgroundStyle` enum: `.solid(RGBAColor)`, `.linear(LinearGradient)` (`angle` CSS degrees: 0 = to top,
  90 = to right; `stops:[GradientStop]`), `.mesh(MeshGradient)` (base colour + radial blobs),
  `.pattern(PatternStyle)` (dots/grid/stripes/checker/noise), `.image(path:String, fit:ImageFit)`,
  `.transparent`.
- `BackgroundCatalog.all: [BackgroundPreset]` (id, name, category, style; ≥ 24 original presets),
  `BackgroundCatalog.preset(id:)`, `.defaultID`.
- `ShadowSettings` (`enabled`, `strength` 0…100, `customLayers: [ShadowLayer]?`, `color`),
  `.resolvedLayers` (two layers contact + ambient derived from strength; 50 is the default look),
  `ShadowLayer(opacity, blur, offsetX, offsetY)` in points.
- `AspectRatioPreset`: `.auto, .square (1:1), .r4x3, .r3x2, .r16x9, .r9x16, .r4x5, .twitterPost, .twitterHeader, .linkedInPost, .instagramSquare, .instagramPortrait, .facebookPost, .youTubeThumbnail, .openGraph, .pinterestPin, .custom(w,h)`; `.ratio: CGFloat?`,
  `.displayName`, `.recommendedPixelSize`, `AspectRatioPreset.parse("4:3" | "1200x630")`, `.allBuiltIn`.
- `WindowFrameSettings(style:dark:title:screenEffects:)`: decorative chrome around the card. `WindowFrameKind`
  raw values are persisted in presets and never renamed: `.none`; windows `.macOS`, `.browser`, `.ide` (code
  editor), `.terminal`; devices `.phone`, `.retro` (retro monitor), `.handheld` (handheld console); playful
  `.arcade` (pixel arcade), `.comic` (comic panel), `.filmStrip`, `.photo` (photo print). Each kind has
  `displayName`, `category: WindowFrameCategory?` (`.window/.device/.playful`, nil for `.none`),
  `titlePlaceholder` (what `title` means, e.g. address, file name, caption) and `metrics: FrameMetrics`
  (`insets: FrameInsets(top:left:bottom:right:)` in points, `corner: FrameCornerRule` (`.user`,
  `.atLeast(pt)`, `.fixed(pt)`; `resolve(_:)` applies it to `cornerRadius`), `supportsScreenEffects`).
  `screenEffects` (default `true`, only encoded when `false`) toggles the subtle scanlines and glare of styles
  that support them. `insets`/`metrics`/`barHeight` (= `insets.top`) are shortcuts. Client code that switches
  exhaustively over `WindowFrameKind` must handle the new cases. `BorderStyle` (outer stroke),
  `Tilt(x,y)` degrees (`Tilt(uiX:uiY:)` maps 0…30 sliders, 15 neutral), `Rotation`
  (`.none/.cw90/.cw180/.cw270`), `WatermarkSettings` (text/image, 9 positions, opacity, size, colour).
- `RenderSettings`: `padding, inset, insetColor?, cornerRadius, shadow, background, aspectRatio,
  border, windowFrame, tilt, rotation, flipHorizontal, flipVertical, watermark, autoBalance, outputScale`.
  `RenderSettings.default`.
- `Preset(id,name,settings)`; `PresetStore(url:)` (`presets`, `defaultPresetID`, `add/update/delete/rename`,
  `uniqueName(_:)` (`base`, else first unused `base 2`, `base 3`, …),
  `load()/save()`, `exportPresets(to:)`, `importPresets(from:) -> Int`, `PresetStore.defaultURL` =
  `~/Library/Application Support/Glint/presets.json`, `Preset.builtIn`).

## Compositor
```swift
Compositor.render(image: CGImage, settings: RenderSettings, annotations: [Annotation] = [],
                  backingScale: CGFloat = 1, backgroundImage: CGImage? = nil,
                  wallpaper: CGImage? = nil, annotationTime: TimeInterval? = nil) throws -> CGImage
Compositor.renderDetailed(...) throws -> RenderResult   // image + layout + border + region
Compositor.layout(contentSize:insetApplied:settings:backingScale:overflow:) -> RenderLayout // canvas/card/screen/content/overflow rects (px, top-left); overflow defaults to none
```
Pipeline: auto-balance crop → annotations baked into content (Solid and Pixelate replace covered pixels) → rotate/flip →
inset band → window frame → rounded card + two-layer shadow → background → aspect-ratio fit → floating zoom cut-ins → tilt → watermark.
`RenderLayout.screenRect` is the content plus its inset band; the frame's insets surround it inside `cardRect`,
so `contentRect` (where annotations land) is offset by the frame's left and top insets. Frames are drawn
deterministically by the compositor, so the editor preview and exports show the same frame.
Aspect-ratio fitting never grows a canvas beyond the larger of its own area and an internal area budget
(16,384 × 8,192 px), so a very tall image with a wide aspect ratio keeps its natural size. The budget
is judged at an output scale of 1, so reduced previews and 1x/2x exports make the same choice.
Canvas expansion: only magnifier (`.magnify`) insets can enlarge the canvas. When an inset (with its outline,
connector, border and shadow) reaches beyond the base region (the auto-balance crop or the full image), the
baked content grows to include it; the auto-balance fill applies only inside the base region and the rest is
transparent. The card (inset band, frame, rounded corners, shadow, border) still wraps only the base content,
and the overflow floats over the background, with padding applied around both. `contentRect` keeps marking the
base content; `RenderLayout.overflowRect` is where the expanded content is drawn (equal to `contentRect` when
nothing overflows). Zoom cut-ins, their borders, outlines and connectors are composited above frame chrome,
screen effects, card corners and borders, even inside the card. Annotations ordered above a cut-in remain
visible over its inset. The first cut-in and all higher-z annotations form an ordered foreground above the frame;
lower-z annotations remain part of the screenshot. Redactions also replace their source pixels before the
frame is drawn. `RenderResult.region` is the base region in image pixels,
for mapping editor coordinates onto `contentRect`. Rotation, flips and tilt carry the overflow with the card.
`backgroundImage` supplies the wallpaper for `.image` styles (else loaded from path).
`render` and `renderDetailed` also take a final optional `presentation: Presentation?` (see Recording). It applies
only together with an `annotationTime`, and `nil` or an inert value leaves every pixel unchanged.
Both `render` and `renderDetailed` take the final optional `annotationTime` argument. Pass the frame's
source-recording time in seconds to draw only annotations for which `isVisible(at:)` is true. Leave it `nil`
for still-image rendering, which draws all annotations regardless of their ranges. Layout always uses the
complete annotation list, including inactive magnifier insets, so the canvas size and content placement do
not jump as annotations appear or disappear. Active redactions alone replace pixels and protect magnifier
samples for that frame; an inactive redaction does not hide content.
Rendering fails closed: if annotations cannot be baked in (e.g. the bitmap allocation fails), `render` throws
`RenderError.annotationsNotApplied` instead of returning the unredacted source, and every export path
(editor copy/save/share/drag, direct capture export, `--render`) aborts with an error.
The editor retains the image and annotations and offers **Retry** for the failed action, rendering again
with the current edits. Save retries keep the chosen destination and format; after retrying a drag export,
drag the **Drag to share** tile again to choose a destination. Capture auto-redaction and rendering failures offer
**Retry** or **Discard Capture**, retaining the same capture in memory and preserving required redactions.
Retries do not recapture the screen, repeat a raw-history save, or create a raw recovery file. This is
in-memory recovery, not protection against quitting or a crash. The CLI still exits with an error;
its input file is unchanged.
In the editor, Copy (⌘C or the button) and the drag out of the **Drag to share** tile take the image and annotations
as they are when the action starts (`EditorModel.finalRenderer()`) and render them off the main actor, so the window
keeps responding and edits made meanwhile do not change the copy. Copy puts the image on the clipboard once the
render has finished, so a failed render leaves the clipboard as it was and offers **Retry**, and a copy started later,
in this editor or another, replaces one that is still rendering. A drag starts at once and offers both a file promise
and the cache file's URL, which are fulfilled when the render and the file write have finished; if they fail, nothing
is handed to the destination and the editor beeps, shows the failure and offers **Retry**. Save and Share still render
on the main actor.

Rendering one capture repeatedly (an editor's previews, copies and exports) can share its look-independent work.
Pass one `RenderCache()` as the final `cache:` argument of `render`/`renderDetailed` and it keeps the capture's sRGB copy
and the capture with its annotations burned in, so a change of only the background, shadow, padding, window frame,
rotation, tilt, watermark or output scale composes without converting or baking again. The burned-in image is replaced
when the capture, the annotations, the auto-balance crop or its fill change. A cache holds at most `maxBytes`
(default 256 MB) of pixels, is safe to use from several threads at once, never keeps a failed bake (so a failure still
throws `annotationsNotApplied`), is bypassed for recording frames (`annotationTime`), and does not keep a bake that
includes a magnifier (its lens holds further full-size images), which is burned in again each time. Pixels are
identical with or without a cache. `cache.images` is an `ImageFileCache` (`image(at:variant:load:)`, usable on its own): it
keeps the decoded `.image` background and image watermark files, at most `capacity` (default 3) of them within
`maxBytes`, until the file is written to or replaced (its modification or change time, size or identity changes), and
never keeps a file that failed to load. `variant` names how a file is decoded, so two decodes of one file that can
differ are kept apart.
`DesktopWallpaper.currentURL()` finds the wallpaper file without decoding it and `DesktopWallpaper.load(url:using:)`
decodes it through an `ImageFileCache`, so an editor can read it off the main thread.

`ProvisionalFrame(image:settings:annotations:backingScale:maxPixels:)` is the editor's first frame: where a capture
sits in the composed preview, worked out without composing anything. It shares `Compositor.layout` and the
auto-balance crop with the renderer, so its `layout`, `region` and orientation match what `renderDetailed` returns for
the same input, and `draw(_:in:scale:)` places the oriented, cropped capture in `layout.contentRect`; the background,
shadow, frame and the card's corners are left to the composed preview. It is `nil` whenever the composed
preview could differ from the capture beyond that: any annotation (redactions are burned in), a tilt, or a capture
over `maxPixels` (40 million). As in the renderer, only captures of up to `AutoBalance.maxPixels` are scanned for an
auto-balance border, and only those are normalised to sRGB first, so a large capture costs nothing extra.
The editor draws the frame until its first composed preview exists, and holds the capture back, drawing neither
frame nor preview, while its own automatic redaction pass is pending, unless `EditorContext.redaction` is a finished
`RedactionAnalysis` taken with the editor's settings: the capture pipeline already burned the redactions in and read
the text, so the editor draws at once and does not read it again (see "OCR / redaction").
While that first pass is pending, `EditorModel.renderFinal()` throws `EditorError.redactionPending` (Copy, Save, Share
and drag-out report it with a retry), so nothing unredacted is published.

## Annotations
`Annotation(id,z,kind,style,visibleRange: AnnotationTiming? = nil)`; `AnnotationKind`: `.arrow(from,to) .line(from,to) .rectangle(CGRect)
.ellipse(CGRect) .pen([CGPoint]) .highlighter([CGPoint]) .text(origin,String,maxWidth) .counter(center,Int)
.blur(CGRect) .pixelate(CGRect) .redact(CGRect) .spotlight(CGRect) .emoji(center,String) .magnify(Magnifier)`.
Client code that switches exhaustively over `AnnotationKind` must handle `.magnify`.
`AnnotationStyle(color, fill?, strokeWidth, opacity, fontName, fontSize, bold, intensity, dashed, cornerRadius,
redactionPattern, redactionSecondaryColor, pixelateHighlight)`.
`annotation.boundingBox`, `.translated(by:)`, `Annotation.isRedaction` (solid/pixelate), `.isObfuscation` (blur only),
`.isMagnifier`.

`AnnotationTiming(start: TimeInterval, end: TimeInterval)` is a visible interval in **source-recording seconds**,
with an inclusive start and exclusive end (`start <= time && time < end`). Set `annotation.visibleRange` to
that interval for any annotation kind, or leave it `nil` for visibility throughout the clip. Annotations
decoded without a range keep the whole-clip behavior. `annotation.isVisible(at: TimeInterval)` tests this
visibility. `AnnotationTiming.isValid` requires finite values with `0 <= start < end`; decoding rejects an
invalid persisted range. If a mutable range is invalid or the timestamp is non-finite, visibility falls
back to showing the annotation rather than hiding a possible redaction.
Trimming does not rebase or rewrite annotation times: a range `[8, 10)` overlaps a trim starting
at 6 s at output times `[2, 4)`. A range outside the trim contributes no visible frames.
Time-limited redaction, pixelation and blur leave content exposed outside their ranges; default to `nil`
for redactions unless every other frame has been checked. Blur is not secure redaction at any time.

### Tracked redactions
`annotation.track: RedactionTrack?` (default `nil`) makes a `.redact` or `.pixelate` annotation follow moving
content. `RedactionTrack(keyframes:uncertainIntervals:analyzedRange:frameBounds:)` stores
`RedactionKeyframe(time:rect:source:)` (`.tracked` or `.manual`, rects in image space),
`RedactionUncertainInterval(start:end:anchorTime:anchorRect:resolution:)` (`resolution` `nil`, `.fixedCover` or
`.keyframes`), the analysed `AnnotationTiming` and the source frame bounds. `annotation.resolved(at:)` returns
the annotation drawn at a source time: keyframes interpolate (tracked samples hold until the next frame), and
unresolved or out-of-range time uses `FailSafeCover.rect(anchor:elapsed:bounds:)`, a padded rect that grows with
the time since the last confident frame. An invalid track covers the whole frame. `Compositor.render` resolves
tracks automatically when `annotationTime` is set. `editingView(at:)` gives the unpadded position for editors;
`setManualKeyframe(at:rect:)`, `removeKeyframe(near:)`, `resolveInterval(containing:as:visibleRange:sourceDuration:)`
and `reopenInterval(containing:)` edit a track.
`RedactionGate.unresolvedIntervals(in:sourceDuration:)` lists time that still needs review (uncertain tracking,
time outside the analysed range, invalid tracks or tracked Blur); `blocksExport(_:range:)` tests an export range
and `validate(_:at:sourceDuration:)` throws `RedactionGateError.unresolvedTracking` so renderers fail closed.
`RedactionTracker(url:)` (Vision-backed, on device) or `RedactionTracker(source:thresholds:makeTracker:)` runs
`track(RedactionTrackingRequest(anchorTime:anchorRect:range:), progress:)` forwards and backwards from the anchor
frame, honours task cancellation, and flags low-confidence results, sudden jumps, size changes and content leaving
the frame as uncertain intervals instead of following them.
Encoded, the optional `track` key holds `keyframes` (`time`, `rect`, `source`), `uncertainIntervals` (`start`,
`end`, `anchorTime`, `anchorRect`, optional `resolution`), `analyzedRange` and `frameBounds`; annotations without
it decode untracked. Tracking is an aid: callers remain responsible for reviewing every frame. Editable projects
(see Projects below) keep tracks, so a reopened recording is still blocked until its flagged time is reviewed.

`Magnifier(source:inset:shape:showsSourceOutline:showsConnector:)` (the editor's **Zoom** tool): an enlarged copy
of `source` drawn in `inset`, both `CGRect`s in image space; `inset` may lie partly or fully outside the image
(see canvas expansion above). `shape: MagnifierShape` (`.circle` default, `.rectangle`), `showsSourceOutline`
and `showsConnector` (both default `true`, decoded as defaults when absent); `magnification` =
`inset.width / source.width`. `style.color` colours the border, outline and connector; `style.strokeWidth` sets the border width.
`boundingBox` spans source and inset; `translated(by:)` moves both. The inset samples what lies beneath it:
the source with every active `isRedaction` annotation applied (whatever its z order) plus annotations drawn before it.
It never shows pixels an active redaction covers; if sampling fails it draws a solid `style.color` fill instead.
`AnnotationRenderer.draw(in ctx: CGContext, annotations:, imageSize:, source: CGImage?)` — `ctx` must map
image space (top-left, y down) onto the target (e.g. flipped context). `AnnotationRenderer.bake(source:annotations:) -> CGImage?` (nil on failure).
`.redact` and `.pixelate` replace covered pixels completely, regardless of color alpha or annotation opacity.
Solid defaults to `redactionPattern: .plain`; `.checkerboard` alternates `color` and
`redactionSecondaryColor`, with no transparent gaps. Pixelate draws a deterministic decorative mosaic from a
non-sensitive palette, never from source pixels. `pixelateHighlight: true` incorporates `color` as an accent
without removing the mosaic. `intensity` controls tile size in image pixels. New appearance fields decode
older annotations using plain fill, a light secondary color, and no pixelation highlight.
Blur alone samples source pixels and is obfuscation, not secure redaction: information may be recoverable,
so do not use it for secrets. It retains its opacity-independent rendering behavior.
Exported images contain the flattened replacement, not editable layers or embedded originals. This does
not erase original images, separately saved raw captures, or the editor's in-memory undo history.

`RedactionStyle` (`solid`, `blur`, `pixelate`) describes manual modes only, with `.displayName` and
`.isObfuscation`. The editor's **Redact / Obfuscate** tool starts in Solid redaction mode for each image.
The current-style label is a native menu for Solid, Blur, or Pixelate; the Redact icon and `3` shortcut
activate the tool without cycling modes. Inspector appearance controls edit patterns, colors, mosaic
highlight, and tile size. Blur shows an unsafe-for-secrets warning. Recording timing controls also warn when
Solid, Pixelate or Blur is limited to a range, because content outside it is exposed. Appearance defaults
are local to the editor session; automatic redaction remains plain opaque Solid.

## AutoBalance
`AutoBalance.detectBorder(in:maxPixels:) -> BorderInfo?` (`color`, `perimeterFraction`, `margins`),
`AutoBalance.balanceCropRect(imageSize:border:) -> CGRect` (may extend beyond image),
`AutoBalance.crop(_:to:fill:) -> CGImage`, `AutoBalance.balance(_:) -> BalanceResult?`.

## OCR / redaction
- `TextRecognizer.recognize(in:) async throws -> [RecognizedLine]` (`text`, `box`, `words`, `confidence`,
  `rect(for: Range<String.Index>)`).
  Images taller than 4,096 px are read in 4,096 px bands with a 256 px overlap; boxes are mapped back to the
  full image and lines repeated in an overlap are removed, so OCR and auto-redaction cover tall images.
  `TextRecognizer.statistics` (`passes`, `failures`, `seconds`, `inFlight`) counts recognition passes in the
  process: one per `recognize`/`recognizeSync` call, however many bands. It only grows and other work adds to it, so
  read it before and after an action and subtract. Each pass is also a `Recognize` signpost interval (see
  CONTRIBUTING.md). `TextRecognizer.Options` is `Equatable`.
- `SensitiveCategory` (`email, phone, creditCard, ipAddress, apiKey, ssn, url, macAddress, custom`),
  `SensitiveInfoOptions(categories:, customWords:, caseSensitive:)` (+ `.default`, `.all`),
  `SensitiveInfoDetector(options:).matches(in: String) -> [SensitiveMatch]`,
  `.findings(in: [RecognizedLine]) -> [SensitiveFinding]` (rect + category), `Luhn.isValid(_:)`.
- `AutoRedactOptions(detector:, color:, padding:, recognizer:)` and `AutoRedactOptions(detector:, color:,
  backingScale:, recognizer:)`, which takes its padding from `RedactionPolicy`;
  `AutoRedact.run(_ image:, options:) async -> [Annotation]` (an OCR failure yields no annotations, so it is not for
  output that must not leak); `AutoRedact.annotations(for lines:, options:)`;
  `AutoRedact.analyse(_ lines:, options:, imageSize:) -> (annotations:, analysis:)`.
  Automatic redaction always generates solid `.redact` annotations, independent of the manual mode.
  Detection is a first pass, not a guarantee; review the exported image before sharing.
- `RedactionPolicy` is how recognised text becomes covered pixels, shared by the capture pipeline, the editor and
  `EditorHeadless`: Vision's normalised boxes (origin bottom-left) become image pixels with a top-left origin
  (`x * width`, `(1 - maxY) * height`); a match grows by `RedactionPolicy.padding(backingScale:)`, which is
  `paddingPoints` (3) logical points, so 3 px at 1× and 6 px at 2×; the result is clipped to the image and dropped when
  nothing is left. A capture is therefore covered identically whichever of them redacts it.
- `RedactionAnalysis` (`notRequested`, `pending`, `noMatches(Settings)`, `matches(Findings, Settings)`,
  `failed(String)`, `cancelled`) is the state of one capture's automatic redaction. `Settings` is the detector options
  plus the recogniser options (not the colour or padding); `Findings` has counts only, never the recognised text.
  `isReusable(for:)` is true only for a finished answer (`noMatches`/`matches`) with equal settings. The capture
  pipeline reads the text once and passes its finished analysis to the editor in `EditorContext.redaction`, both when
  it opens the editor itself and when a direct export's thumbnail offers Edit, so the editor reuses it instead of
  reading the already-redacted pixels again. A `pending`, `failed`, `cancelled` or `notRequested` analysis, or one taken
  with other settings, is not reused and the editor runs its own pass, holding the capture back until it finishes.
  `EditorModel` keeps the latest analysis as `redactionAnalysis` and discards the result of a pass that was
  superseded, or that finishes after the editor closed (`EditorModel.close()`, called when its window closes, which
  leaves it `cancelled`).
  `EditorHeadless.render` follows the same rules and now throws when recognition fails instead of returning
  unredacted pixels. The raw file, when saved, is written from the original capture before any redaction and is
  unchanged by it.

API migration: `AutoRedactOptions.style` and its initializer argument have been removed. Remove `style:`
from automatic-redaction calls. Explicit `.blur` annotations are manual obfuscation;
`.pixelate` now means secure source-independent replacement, not conventional source-derived pixelation.
`Annotation.isRedaction` includes `.redact` and `.pixelate`; `.isObfuscation` identifies only `.blur`.
Annotation case names and their serialized representations are unchanged.

## Export / paths
- `ExportFormat`: `.png(interlaced:)` (`.plainPNG`), `.jpeg(quality:)`, `.heic(quality:)`, `.tiff`; `.fileExtension`.
  `ExportScale`: `.original, .x1, .x2` (relative to the image's backing scale).
- `Exporter.data(for:format:scale:backingScale:) throws -> Data`,
  `Exporter.write(_:to:format:scale:backingScale:replacing:)` (throws `ExportError`: `.encodingFailed`,
  `.writeFailed(String)`, `.fileExists`; replaces an existing file by default, while `replacing: false` stages the
  bytes beside `url` and moves them into place, so a file that another writer created at that name meanwhile is left
  alone and `.fileExists` is thrown for the caller to pick another name),
  `Exporter.copyToClipboard(_:scale:backingScale:pasteboard:)` (PNG + TIFF on `NSPasteboard`; pass the same `scale` and
  `backingScale` as the matching `write` and the pasted image has the saved file's pixel size and density). It
  returns once the pasteboard holds a promise for the image and encodes nothing itself: `true` means the pasteboard
  took the promise. The PNG is encoded in the background from then on, so it is normally ready when something pastes;
  the TIFF, which only legacy apps ask for, is made from that PNG when one asks. `Exporter.data(for:…)` and `write` of
  a plain PNG of the same image at the same `scale` and `backingScale` reuse the clipboard's PNG, so copying and saving
  one capture encode it once. `Exporter.flushPendingClipboard()` makes whatever is still only promised real; call it
  as the app quits (`applicationWillTerminate`) so a copy that nothing has pasted yet outlives the process.
- `OutputPaths(historyDirectory:, saveDirectory:, fileNameTemplate:)`: `rawURL(date:)`, `outputURL(date:)`,
  `saveURL(date:format:)`, `FileNaming.fileName(template:date:uuid:)` (`{datetime}` = `yyyy-MM-dd-HH.mm.ss`,
  `{uuid}`), `FileNaming.uniqueURL(directory:baseName:ext:)` (collision → `-2`, `-3`…). Default template
  `Glint-{datetime}`; raw = `Glint-{datetime}-{uuid}.png` in `Raw/`, output in `Output/`.

## Capture signposts (`CaptureSignposts.swift`)
Timing signposts for the capture path beyond the overlay, in subsystem `io.github.mrashrhodes.glint`, category
`Capture`. CONTRIBUTING.md ("Capture, editor and export signposts") lists the intervals and how to read them. Metadata
is limited to a trigger, a mode label and durations: never coordinates, window titles, file paths or image content.
- `CaptureSignposts.begin(_:) -> Interval?` and `end(_:_:)` bracket an interval. A handle is `nil` while signposts are
  disabled and `end(nil)` does nothing; `Interval` is `Sendable`. `end` takes an `Outcome` (`.completed`, `.cancelled`,
  `.failed`); the last two are tagged on the interval's end, and those intervals are not latency samples.
- `CaptureSignposts.measure(_:_:)` times a synchronous or `async` body, ending the interval as `.cancelled` or
  `.failed` when it throws (`Outcome(error:)` tells `CancellationError` from a real failure).
- `beginCapture(trigger:mode:)` (`CaptureTotal`, with `Trigger` `.hotkey`, `.menu`, `.url`, `.timer`) and
  `beginQueueDelay(eventAgeSeconds:)` (`QueueDelay`) record the only metadata beyond a name.
- `Exporter.data(for:…)` emits `EncodePNG`/`EncodeJPEG`/`EncodeHEIC`/`EncodeTIFF` (not when it reuses the clipboard's
  PNG) and `Exporter.copyToClipboard` emits `Pasteboard`, which covers publishing the promise only: the PNG's
  `EncodePNG` runs on a background queue after it, and the TIFF's `EncodeTIFF` only when an app asks for it. Every
  caller is timed without changing its signature. `TextRecognizer.recognizeSync` emits `Recognize`, one interval per
  recognition pass.

## Timing statistics and the export fixture (`TimingStatistics.swift`, `ExportTiming.swift`)
What `Glint --diagnose --timing` and the CI performance guard share; CONTRIBUTING.md ("Timing diagnostics and the
performance guard") says how they are used. Neither type reads the screen.
- `TimingStatistics.summarize(_ samplesMs: [Double]) -> TimingSummary?`: nearest-rank percentiles (the method
  `Scripts/benchmark-overlay.sh` uses) over the finite samples, `nil` when none remain. `TimingSummary` holds `count`,
  `minMs`, `p50Ms`, `p95Ms`, `maxMs` (milliseconds, rounded to 0.01) and `p95Reliable`, which is false below
  `TimingStatistics.reliableP95Count` (20) samples, where p95 is only the maximum. It encodes as `count`, `min_ms`,
  `p50_ms`, `p95_ms`, `max_ms` and `p95_reliable`. `TimingStatistics.milliseconds(_ duration: Duration) -> Double`.
- `ExportTiming.syntheticFrame(width:height:) -> CGImage?`: a deterministic frame (gradient desktop, a window with text,
  a block of photo-like noise), 2880 × 1800 by default (`syntheticWidth`, `syntheticHeight`: a 1440 × 900-point
  display at 2×); `nil` when the size cannot be drawn. `ExportTiming.renderAndEncode(_:backingScale:settings:) throws
  -> Data` is one export as a file or the clipboard gets it: `Compositor.render` with the default look, then
  `Exporter.data` as a plain PNG at the capture's density (`backingScale` × 72 dpi).

## Output retention (`OutputRetention.swift`)
Opt-in keeping of the composed images a user copied or dragged, plus age-based cleanup of the images Glint itself
saved to `Output/`. It backs **Reopen Last Image** and the screenshot side of **Keep screenshots and recordings in
Output for** (kept recordings have their own index; see Recording retention). Nothing is written,
tracked or deleted until the user opts in (`AppPreferences.keepCopiedImages`, or a finite
`AppPreferences.outputRetention`), and everything is paused while `saveHistory` is off; history is never switched
back on. The Output folder is `prefs.outputPaths.outputDirectory`, read on every call, so a changed history folder
is respected.
```swift
public enum OutputRetentionPeriod: Int, CaseIterable, Sendable, Identifiable {
    case forever = 0, oneDay = 1, sevenDays = 7, thirtyDays = 30, ninetyDays = 90
    public init(storedDays: Int)    // unknown or negative → .forever (fail safe)
    public var days: Int?           // nil for .forever
    public var displayName: String  // "Forever", "1 day", "7 days", "30 days", "90 days"
    public var id: Int
}
public enum OutputRetentionSource: String, Codable, Sendable { case copied, dragged, saved }
public struct RetainedOutput: Equatable, Sendable {
    public let url: URL
    public let date: Date           // written or last reused; cleanup ages the file from here
    public let source: OutputRetentionSource
    public let backingScale: CGFloat  // pixels per point of the stored file, to reopen it at the right size
    public let reused: Bool         // an existing tracked file already held this image
    public init(url: URL, date: Date, source: OutputRetentionSource, backingScale: CGFloat, reused: Bool = false)
}
public struct OutputCleanupReport: Equatable, Sendable {
    public var removed: [URL]; public var skippedActive: [URL]; public var untracked: [URL]
    public var failures: [String]; public var isEmpty: Bool
    public init(removed: [URL] = [], skippedActive: [URL] = [], untracked: [URL] = [], failures: [String] = [])
}
public enum OutputRetentionError: Error, Equatable, LocalizedError { case disabled, encodingFailed, writeFailed(String) }

public final class OutputRetention: @unchecked Sendable {
    public init(preferences: AppPreferences, now: @escaping @Sendable () -> Date = { Date() },
                moveToTrash: @escaping @Sendable (URL) throws -> Void = { try OutputRetention.moveToSystemTrash($0) },
                activeFiles: OutputActiveFiles = .shared)
    public var retainsCopies: Bool       // keepCopiedImages && saveHistory
    public var tracksSavedOutputs: Bool  // saveHistory && (keepCopiedImages || outputRetention != .forever)
    public var cleansUp: Bool            // saveHistory && outputRetention != .forever
    public func retain(_ image: CGImage, source: OutputRetentionSource, backingScale: CGFloat) throws -> RetainedOutput
    public func register(savedFile url: URL, image: CGImage, backingScale: CGFloat)
    public func register(savedFile url: URL, image: CGImage, backingScale: CGFloat, exportScale: ExportScale)
    public func latest() -> RetainedOutput?
    public func isManaged(_ url: URL) -> Bool
    public func discard(_ url: URL)
    public func cleanUp() -> OutputCleanupReport
    public static func moveToSystemTrash(_ url: URL) throws
}

/// Files in use for a drag, which `cleanUp()` skips.
public final class OutputActiveFiles: @unchecked Sendable {
    public static let shared: OutputActiveFiles
    public init()
    public func begin(_ url: URL); public func end(_ url: URL); public func contains(_ url: URL) -> Bool
}
```
- Every method is thread-safe and touches the disk (`retain` also encodes the image), so call them off the main
  thread. One process-wide lock, shared by all instances, guards each read-modify-write of the index.
- `retain` takes the **successfully rendered** image (annotations and redactions baked in), never the original
  capture, so call it only after `Compositor.render` has succeeded. It throws `.disabled` unless `retainsCopies`
  (checked again before anything is written, so turning keeping off or moving the Output folder while an image is
  still being encoded writes nothing), writes the image to the Output folder with the user's `exportFormat`/`exportScale` and `OutputPaths.outputURL`
  naming, and records it. It never replaces an existing file, and removes the new file again if it cannot be
  tracked. An image whose pixels match an unchanged tracked file (SHA-256 of normalized sRGB RGBA8 pixels plus
  dimensions) reuses that file (`reused == true`) and refreshes its date instead of writing a duplicate. Report
  a failure, but do not treat the copy or drag it belongs to as failed.
- `register(savedFile:image:backingScale:)` tracks a file Glint just saved to the Output folder, such as the
  auto-saved styled output, as `.saved`, so it can be reopened, deduplicated and expired. No-op unless
  `tracksSavedOutputs`, or when `url` is not a regular file directly inside the current Output folder.
  The three-argument form uses the current export-scale preference. For deferred registration, use
  `register(savedFile:image:backingScale:exportScale:)` with the same export-scale snapshot passed to the writer:
  `.original` records the captured backing scale (or 1 if non-finite/nonpositive), `.x1` records 1 and `.x2`
  records 2. Later preference changes must not change the saved file's recorded density.
- `latest()` returns the newest tracked file that still exists as a regular, non-symlink file directly in the
  current Output folder and prunes entries whose file is gone. Reopen it with GlintEditor's
  `EditorContext(image:backingScale:rawURL:source:isComposed: true)`, passing `RetainedOutput.backingScale` as
  `backingScale` (the stored file's own pixel density, so a later 1×/2× export does not resample it again): the editor
  opens the flattened result without applying a frame or background again. `isManaged(_:)` reports whether the
  index in a URL's own folder tracks it; `discard(_:)` drops an entry without deleting the file.
- `cleanUp()` returns an empty report unless `cleansUp`. It moves expired entries to the Trash through `moveToTrash`;
  an entry expires when `date < now - days`, so an image exactly at the cutoff is kept. It only considers files
  listed in the index that Glint wrote directly inside the current Output folder: never `Raw/`, manual saves or
  exports, untracked or pre-existing files, or subfolders (no recursion), and never a file in `OutputActiveFiles`
  (`skippedActive`, still tracked). An entry whose file is no longer a regular file (such as a symlink), or whose
  size or modification date changed since Glint wrote it, is untracked (`untracked`), not deleted. A file that is
  already gone is just dropped from the index, and one that cannot be read right now is left alone. If the move
  fails, the file and its entry stay and the message is added to `failures`. Each file is judged on fresh state,
  so a preference change or a concurrent `retain` that reuses it is respected.
- The index is the hidden `.glint-output-index.json` in the Output folder: a `version` plus `entries` with a
  `fileName`, `date`, SHA-256 `digest`, `source`, `size`, `modified` and `backingScale`. An entry whose name is not
  a plain file name (empty, `.`, `..`, containing `/`, or the index itself) is dropped on read. Writes are atomic.
  A missing, corrupt or unknown-version index is treated as empty: it never crashes and never causes a deletion.
- The editor's drag cache (`Caches/Glint/Drag`, removed when the editor closes) is separate, and a retained Output
  file is never the editor's drag payload. A quick-access thumbnail drag can offer a file that is already in the
  Output folder (capture writes it in the background, and a drag that starts before the file exists carries the
  image itself), so wrap that drag in `OutputActiveFiles.begin/end` (calls nest) to keep `cleanUp()` from removing
  it. `begin` waits briefly if `cleanUp()` is moving that very file to the Trash at that moment, so check that the
  file still exists after calling it.

## Recording retention (`RecordingRetention.swift`)
Opt-in keeping of finished screen recordings, the recording counterpart of Output retention. It backs **Reopen Last
Video**. Kept clips go to the Output folder and expire under the same `AppPreferences.outputRetention` period as kept
screenshots. Nothing is written, tracked or deleted until the user opts in (`AppPreferences.keepRecordings`, off by
default and independent of `keepCopiedImages`), and everything is paused while `saveHistory` is off; history is never
switched back on. The Output folder is `prefs.outputPaths.outputDirectory`, read on every call.
```swift
public struct RetainedRecording: Equatable, Sendable {
    public let url: URL               // a clip directly in the current Output folder
    public let date: Date             // when it was kept; cleanup ages it from here
    public let duration: TimeInterval
    public let pixelSize: CGSize
    public let hasPointerData: Bool   // a pointer/click sidecar was kept with it
}
public enum RecordingRetentionError: Error, Equatable, LocalizedError {
    case disabled, writeFailed(String), nothingKept, unavailable(String), copyFailed(String)
}
public final class RecordingRetention: @unchecked Sendable {   // every method is thread-safe
    public init(preferences: AppPreferences, now: @escaping @Sendable () -> Date = { Date() },
                moveToTrash: @escaping @Sendable (URL) throws -> Void = { try OutputRetention.moveToSystemTrash($0) },
                activeFiles: OutputActiveFiles = .shared,
                workingDirectory: URL = FileManager.default.temporaryDirectory)
    public var retainsRecordings: Bool   // saveHistory && keepRecordings
    public var cleansUp: Bool            // saveHistory && outputRetention != .forever
    public func retain(_ video: RecordedVideo) throws -> RetainedRecording
    public func latest() -> RetainedRecording?
    public func discard(_ url: URL)
    public func reopen() async throws -> RecordedVideo
    public func cleanUp() -> OutputCleanupReport
}
extension OutputPaths { public func recordingURL(date: Date = Date()) -> URL? }   // unused `.mp4` name in Output/
```
- Calls hit the disk (and `retain` copies a file), so make them off the main thread. The Glint app queues `retain`
  right after a recording finishes and opens the editor once it is done, whatever the outcome.
- `retain(_:)` copies the finished clip (`RecordedVideo.url`, resolving a symlink first) into `Output/` and tracks it;
  the clip itself is left for the editor to own. What is kept is the original recording, before any trimming or
  styling, plus its `PresentationCapture` (pointer path and clicks) in a hidden sidecar. The copy is staged outside
  the lock, not in `Output/`, in a folder the system makes for that one call on the Output folder's volume
  (`FileManager.url(for: .itemReplacementDirectory, appropriateFor:)`), which the call removes however it ends. It is
  then checked again under the lock and moved into place without ever replacing a file; a failure removes everything
  it wrote. No file is ever deleted because its name looks like something Glint made. It throws `.disabled` unless
  `retainsRecordings`, checked again just before the file is put in place, so turning keeping off, turning history off
  or moving the Output folder while the copy is running keeps nothing. `.writeFailed` carries the reason when it
  cannot be stored.
- `latest()` returns the newest tracked recording that still exists as a regular, non-symlink file directly in the
  current Output folder, after taking back any recording that was put back from the Trash (see below), and drops
  entries whose file is gone (their pointer data goes to the Trash). It is not gated by
  `retainsRecordings`, so recordings kept earlier stay reopenable after keeping is turned off; it returns nil while
  history is off. `discard(_:)` stops tracking a recording: the recording is left alone and its pointer data goes to
  the Trash.
- `reopen()` marks the newest kept recording in use (`OutputActiveFiles`, so cleanup cannot trash it mid-copy), makes
  a private working copy in `workingDirectory` (a clone on APFS), measures that copy and returns a `RecordedVideo`
  with `deletesFileOnClose: true`: the editor owns the copy and deletes it when it closes, and the kept original is
  never opened, changed or deleted. The pointer data comes back only if the kept file is still exactly what Glint
  wrote (size, modification date and pixel size); otherwise it opens as the video it is now, without it. Throws
  `.nothingKept`; `.unavailable` when the file is missing or is not a playable video (it is then untracked, never
  deleted); `.copyFailed` when the copy could not be made (the recording stays tracked).
- `cleanUp()` has the same rules as `OutputRetention.cleanUp()` and returns the same `OutputCleanupReport`. It moves
  expired entries (`date < now - days`) to the Trash, each together with its pointer data, and only considers tracked
  regular files directly in the current Output folder: never screenshots, `Raw/`, manual saves or exports, untracked or
  pre-existing files. A file in use is skipped, one that changed since it was kept is untracked, not deleted, and one
  that cannot be trashed stays tracked and is listed in `failures`. The file's device and inode are noted when cleanup
  first looks at it, and its size, modification date and identity are checked again inside the
  `OutputActiveFiles.removeUnlessActive` step that moves it to the Trash, so a file that was swapped for another one
  in between (an export that replaced it, say) is left alone and untracked, never trashed. A clip that did go to the
  Trash is remembered there (below), and its pointer data follows it at the end of the pass: data that cannot be moved
  stays in `Output/` under its hidden name, is listed in `failures` and is tried again at every pass.
  What is to be remembered is saved before a file moves (write-ahead), so a failure after the move cannot lose it: if
  the index cannot be saved, the clip is not moved and is listed in `failures`; if the Trash then refuses the clip, the
  index goes back to what it was (a failure to save that is listed too, and the clip is taken back from its files at
  the next look).
- Nothing Glint kept is deleted outright. The pointer data of a recording that leaves the index is renamed
  `<clip name> pointer data.json`, so that it can be found next to the clip in the Trash, and moved there. If it cannot
  be moved it goes back where it was. For a recording that is gone or changed, cleanup and `latest()` then keep the
  entry, so the next pass tries again (cleanup lists it in `failures`); `discard(_:)` stops tracking regardless.
- **Putting a recording back from the Trash.** When cleanup moves an unchanged expired clip to the Trash, its entry is
  replaced by a remembered recording in the index's `trashed` list: the entry as it was kept, the device and inode of
  the clip and of its pointer data, the name the pointer data has in the Trash (`trashedAs`), and when it went.
  `trashedAs` is saved before the pointer data is renamed and moved, and is nil only while that has not started or was
  rolled back after the Trash refused it, with the data back under its hidden name. While the recording is in the
  Trash its pointer record is never cleared because the data is not found under its hidden name (it may be in the
  Trash under the saved name), and pointer data whose name cannot be saved stays where it is and is listed in
  `failures`. A move to the Trash and back, which is what Finder's Put Back does on one volume,
  is a rename, so the files keep their identity (checked against the real `FileManager.trashItem`). `latest()`,
  `reopen()` and the end of a cleanup pass take a recording back (`adoptRestored`, under the lock) only when the file
  at the clip's name is a regular file with the recorded size, modification date and identity, and its pointer data, if
  it had any, is back with its recorded identity, either under its hidden name or under `trashedAs`, from where it is
  renamed to the hidden name. A clip put back alone waits for its pointer data, and the other way round. A copy, a file
  with the same name, size and date but another identity, and anything else is never taken for it and is left alone;
  nothing is deleted or enrolled that was not Glint's. A recording taken back is tracked as if it had just been kept:
  its date is now, so its expiry starts over, and a pointer track and clicks that were kept come back with it
  (`reopen()` returns them in `RecordedVideo.presentation`). Of several taken back at once, the newest recording is the
  one `latest()` returns. Only the newest `RecordingRetention.maxTrashed` (100) are remembered, apart from those whose
  pointer data is still waiting to go to the Trash; the Trash itself is never touched. A recording that was gone,
  changed or swapped, and one that was discarded, leaves nothing to put back.
- `isKeptRecording(at:)` (internal) says whether a URL is, or is another way to reach, a kept recording: the same path
  through a symlink or a folder alias, the name in another case on a case-insensitive volume, a hard link in the
  same folder, or the name of an entry whose file is gone. It reads the index in the folder the path really leads to,
  under the index lock, so it needs no preferences and holds wherever the Output folder is. A clip that was put back
  from the Trash counts from the moment it is back, before Glint takes it back: the file under the clip's name is
  recognised by the device and inode recorded for it (so one that was changed since is still protected), and so are
  the ways to reach it above. The name of a clip that is still in the Trash, a copy of it and another file under its
  name are not a kept recording, and an export may take that name. (A hard link made in
  another folder is not detected; replacing it only replaces that link, never the kept file.)
  `RecordingExportFiles.makeStagingDirectory(forDestination:)` and `commit(_:to:fileManager:activeFiles:)` use it to
  refuse such a destination with `RecordingExportError.writeFailed`, so Save As can never replace a kept recording.
  `commit` holds a claim on its destination in `OutputActiveFiles` while it checks and writes: cleanup that is moving
  that file to the Trash finishes first, and cleanup leaves a file alone while an export is going in. It also checks
  and writes inside `RecordingRetention.performUnlessKept(at:_:)`, which holds the index lock from the check to the
  end of the write, so a recording that is being kept (`retain` takes the same lock to put its clip in place) cannot
  take the destination in between: either the export wins the name and the recording gets the next free one, or the
  recording was there first and the export is refused.
- The index is the hidden `.glint-recording-index.json` in the Output folder (a `version`, `entries` with an `id`,
  `fileName`, `date`, `duration`, `width`, `height`, `size`, `modified` and `hasPresentation`, and `trashed`, the
  remembered recordings above); pointer data lives in
  `.glint-recording-presentation-<id>.json`. An unfinished copy exists only in the system's staging folder described
  above, never in `Output/`. It is separate from `.glint-output-index.json`, so neither
  feature can reopen or remove the other's files. An entry whose name is not a plain `.mp4` file name, or whose
  measurements could not be opened, is dropped on read, and so is a remembered recording whose names could point
  anywhere but at a clip or at pointer data next to it. One damaged entry never hides the others, and a damaged
  `trashed` list never hides the kept recordings. A missing,
  corrupt, oversized or newer-versioned index reads as empty and never causes a deletion.

## Recording
Recording model, GIF/MP4 exporter, and file and clipboard helpers. GlintCapture hands over a `RecordedVideo`;
the recording editor trims and exports it. `RecordingTrim`, `RecordingExportOptions`, `RecordingExportSpeed`, `GIFExportOptions`,
`RecordingFileFormat` and `GIFMaxWidth` are `Codable` so projects can store them (see Projects), as are the presentation
types below. The exporter, file and clipboard types are not.
Shortcut: `HotkeyAction.recordScreen` (see Preferences).
```swift
public enum RecordingExporter {
    public typealias ProgressHandler = @Sendable (Double) -> Void
    public typealias FrameRenderer = @Sendable (CGImage, TimeInterval) throws -> CGImage
    public static func export(source: URL, range: ClosedRange<TimeInterval>, options: RecordingExportOptions,
                              outputDirectory: URL? = nil, progress: ProgressHandler? = nil,
                              frameRenderer: FrameRenderer? = nil) async throws -> URL
}
```
- `RecordedVideo(url:duration:pixelSize:deletesFileOnClose:presentation:)`: by default `url` is a unique temporary `.mp4` that the
  recording editor owns and deletes when it closes (a reopened project's clip is its private snapshot copy, so it is
  deleted too, and so is the private copy Reopen Last Video opens from a kept recording; see Recording retention);
  pass `deletesFileOnClose: false` for a file someone else owns; `duration` is in seconds, as the capture layer measured it.
  `presentation` is the pointer data recorded alongside (or `nil`). `RecordingPhase` (for menu and
  status text): `.idle`, `.selecting`, `.ready`, `.countdown(Int)` (seconds left), `.recording`, `.finishing`.
- Presentation (all `Codable, Equatable, Sendable`; every field decodes with a default when missing, so older or
  partial payloads load as inert). Positions are source video pixels (top-left origin); times are source-recording
  seconds, measured from the first frame.
  - `Presentation(capture: PresentationCapture?, settings: PresentationSettings)`; `isInert` is true when nothing
    would be drawn. `drawsPointer` tells whether the compositor draws the pointer itself.
  - `PresentationCapture(pointer: PointerTrack, clicks: [ClickEvent], pointerIsBaked: Bool = true, pointerScale: Double = 1)`.
    `pointerIsBaked` means macOS drew the pointer into the frames (it can be emphasised but not resized or hidden);
    `pointerScale` is video pixels per screen point. `PointerTrack` encodes as `[[time, x, y], …]`, collapses still
    runs on `append(_:)` and interpolates with `position(at:)`. `ClickEvent(id:time:position:button:)`, with
    `PointerButton` `.left`/`.right`.
  - `PresentationSettings(clicks: ClickHighlightStyle, cursor: CursorEmphasis, zooms: [ZoomSegment])`.
    `ClickHighlightStyle(enabled: false, leftColor:, rightColor:, size: 40, duration: 0.6, removed: Set<UUID>)`;
    `CursorEmphasis(scale: 1, hidden: false, halo: false, haloColor:, spotlight: false, radius: 48)`.
  - `ZoomSegment(id:start:end:rect:ease: 0.4)`: eases in, holds and eases out (`amount(at:)`); `fitted(_:in:)` grows
    `rect` to the frame's aspect ratio (at most 8×) and keeps it inside; `viewport(at:sourceSize:)` is the visible
    area. Where segments overlap the later start wins. Zoom never changes the output size, and redactions are applied
    before zooming, so they cover their content at every zoom level.
- `export` returns a new `RecordingExport-<UUID>.gif|mp4` in `outputDirectory` (default
  `RecordingExportFiles.defaultWorkingDirectory`, created if missing); the caller owns it, and `source` is only read.
  `validatedRange(_:sourceDuration:)` runs before any frame is read: it throws `invalidRange`, or `rangeTooShort` under
  0.2 s (the whole file if shorter), and clamps an end up to 0.1 s past the duration. `readableDuration(of:)` gives an
  `AVAsset`'s duration (`sourceUnreadable` if it isn't a playable video). `progress` gets 0…1 off the main thread,
  ending with 1. Cancelling the surrounding `Task` deletes the partial file and throws `CancellationError`.
- `RecordingExportSpeed`: `.normal` (1×, default), `.double` (2×) or `.quadruple` (4×).
  `speed.outputDuration(for: trim.duration)` divides the selection length by the rate. Output time `t` maps to
  `trim.start + speed.sourceDuration(for: t)`. The selection, playback and redaction review gate stay in source seconds.
- `frameRenderer` is called for every exported frame with the oriented source frame at full size, before any resizing,
  and its source-recording timestamp in seconds. Do not subtract the trim start or rescale that time.
  The editor passes it as `annotationTime`
  to `Compositor.render`, with the complete annotations list (redactions included), settings and
  background captured at export start. Annotation ranges are therefore evaluated on the same clock in preview,
  GIF/MP4 export and copy. The renderer must return a constant size (else `encodingFailed`). If it throws, the export
  deletes the partial file and rethrows it unchanged; no unrendered frame is ever substituted. Transparency is flattened
  on white. **API migration:** existing frame-renderer closures must accept the second argument; ignore it only when
  the rendering does not depend on annotation timing.
- GIF: `GIFLimits.frameCount(duration:framesPerSecond:)` frames (rounded, at least 1), one every `1/framesPerSecond` s
  of output, rendered, scaled down to `maxWidth` (never up) and written one at a time (memory stays near
  one frame), looping forever. The last frame ends at the output duration rounded to centiseconds
  (`GIFLimits.minimumDelayCentiseconds` is 2).
  Use output seconds for limits, frame counts and size estimates. An over-limit GIF throws `gifLimitExceeded`; a rate outside
  `GIFLimits.frameRates` throws `unsupportedFrameRate`.
- MP4 is always silent. At 1× without `frameRenderer` or a source audio track, the whole file is passed through
  (re-encoded if that fails), a trimmed range gets a highest-quality re-encode (a passthrough cut can only start on
  a keyframe). Otherwise Glint encodes video only as H.264; odd sizes get white padding at the right and bottom.
  Static 1× exports keep source timing. With `resamplesStyledFrames` or a faster speed, frames are rendered
  at a fixed output cadence (the source's nominal rate kept within
  30–60 fps, `RecordingExporter.resampledFrameInterval(nominalFrameRate:)`): the newest source frame is held and
  rendered at each output time, so time-based presentation effects (zoom, click ripples, a drawn pointer) keep moving
  where a screen capture delivered no new frames. The editor also sets the flag for timed annotations and moving redactions.
- Options: `RecordingExportOptions(format:gif:speed:resamplesStyledFrames:)` (the last defaults to `false`); `RecordingFileFormat` `.gif`/`.mp4` (`fileExtension`, `displayName`,
  `utType`); `GIFExportOptions(framesPerSecond:maxWidth:)`; defaults are `.gif`, 15 fps and `.w640`. `GIFMaxWidth`
  `.w480`/`.w640`/`.w720`/`.original` (`pixelCap` 480/640/720/1280; `outputSize(for:)` keeps the aspect ratio).
- `GIFLimits`: `frameRates` `[10, 15, 20]`, `defaultFrameRate`, `maxDuration` 30 s, `maxFrameCount` 450,
  `originalWidthCap` 1280; `maxDuration(framesPerSecond:)` is the shorter of 30 s and 450 frames (22.5 s at 20 fps);
  `isSupported(framesPerSecond:)`; `estimatedByteCount(duration:options:sourceSize:)` (rough); `format(seconds:)`
  (`12.3 s`, `1:02.3`); `issue(duration:options:)` is nil when a range fits, else a `GIFLimitIssue` (`duration`,
  `framesPerSecond`, `frameCount`, `maxDuration`, plain-language `message`).
- `RecordingTrim(sourceDuration:)`: `start`, `end`, `duration`, `range`, `isFullRange`. `setStart(_:)` and `setEnd(_:)`
  clamp to `0…sourceDuration`, keep the handles at least `shortestDuration` apart (`minimumDuration` 0.2 s, or the whole
  file if shorter) and ignore non-finite values; `setSourceDuration(_:)` adopts the file's duration. To fit a GIF, call
  `limitDuration(to: speed.sourceDuration(for: GIFLimits.maxDuration(framesPerSecond: fps)))`: it shortens from the end, only when asked.
- `RecordingExportError` (`LocalizedError`, `Equatable`; each case has a user-facing `errorDescription`):
  `sourceMissing(String)`, `sourceUnreadable(String)`, `invalidRange(start:end:sourceDuration:)`,
  `rangeTooShort(minimum:)`, `unsupportedFrameRate(Int)`, `gifLimitExceeded(GIFLimitIssue)`,
  `frameUnavailable(time:reason:)`, `encodingFailed(String)`, `writeFailed(String)`, `exportSessionFailed(String)`,
  `pasteboardWriteFailed`.
- `RecordingExportFiles`: `defaultFileName(format:date:timeZone:)` gives `Glint Recording 2026-11-05 at 14.29.16.gif`;
  `makeStagingDirectory(forDestination:)` makes a fresh empty folder, on the destination's volume when possible, that
  the caller removes; `commit(_:to:fileManager:activeFiles:)` creates missing folders and replaces an existing file in
  one step, so a failure never leaves a half-written destination (no `-2` renaming: confirm overwrites yourself). Both
  refuse a destination that is, or reaches, a recording kept for Reopen Last Video with `writeFailed` (see Recording
  retention); `commit` makes that check and the write one step under the lock that guards the kept recordings, and
  holds a claim on its destination in `OutputActiveFiles` while it writes. To save: stage,
  `export(…, outputDirectory: staging)`, `commit`, remove the staging folder.
- `RecordingPasteboard.copy(_:format:to:directory:now:)` moves the exported file into a new subfolder of `directory`
  (default `defaultDirectory`, `Caches/Glint/Clipboard/Recordings`), puts it on the pasteboard (default `.general`) and
  returns the new URL; on failure the file stays where it was. A GIF goes on as `public.gif` data plus a file URL, an
  MP4 as a file URL only. Copies are kept for `retention` (24 h); each copy first runs
  `pruneExpired(in:now:retention:)`.

## Projects (`GlintProject.swift`, `ProjectStore.swift`)
Editable `.glint` projects keep the original capture plus the editor state, so every element stays changeable after
reopening. **Privacy:** the original capture includes everything that was redacted; share flattened exports only.
```swift
public struct GlintProject {   // @unchecked Sendable
    var state: ProjectState; var source: ProjectSource; var snapshotDirectory: URL?
    func discardSnapshot(fileManager: FileManager = .default)
}
public enum ProjectState { case screenshot(ScreenshotProjectState), recording(RecordingProjectState) }
public enum ProjectSource { case image(CGImage), video(URL) }
public enum ProjectStore {
    public static func write(_ project: GlintProject, to url: URL, generator: String? = nil,
                             fileManager: FileManager = .default) throws
    public static func read(from url: URL, snapshotRoot: URL = defaultSnapshotRoot) throws -> GlintProject
    public static func removeAllSnapshots(in root: URL = defaultSnapshotRoot, fileManager: FileManager = .default)
}
```
- Package layout (a folder with the `glint` extension, UTI `io.github.mrashrhodes.glint.project`, conforming to
  `com.apple.package`): `manifest.json`, `project.json`, `source/capture.png` or `source/recording.mp4`, and optional
  `assets/background.png` / `assets/watermark.png`.
- `ScreenshotProjectState(settings:annotations:backingScale:source:)` and
  `RecordingProjectState(settings:annotations:trim:options:duration:pixelSize:presentation:)` are `Codable`; `ProjectState` encodes
  with a `"kind"` key (`"screenshot"`/`"recording"`) and exposes `settings` and `annotations`. A recording state only
  decodes when `RecordingProjectState.isValid(duration:pixelSize:)`: a finite duration up to `maxDuration` (24 h) and
  whole-pixel sides in `1...maxPixelSide` (16384); a `RecordingTrim` only when `0 ≤ start ≤ end ≤ sourceDuration`. Annotation ranges stay in
  source-recording seconds. A `.screenshot` state needs an `.image` source and `.recording` a `.video` source, else
  `ProjectFormatError.mismatchedSource`.
- `ProjectManifest(format:formatVersion:requiredFeatures:generator:)`: `format` must be `ProjectManifest.formatName`;
  `formatVersion` is `currentFormatVersion` (1). `validate(supportedFeatures:)` runs before `project.json` is decoded:
  a newer version throws `newerVersion`, an unknown required feature `unsupportedFeatures`. `generator` is
  informational only.
- **Extension point:** a feature that changes how a project renders adds a string to `ProjectFeatures.supported` and
  returns it from `ProjectFeatures.required(by:)` when a project uses it, so older builds refuse that project instead
  of rendering it wrongly. Optional fields that older builds can ignore need no
  feature string; decode them with `decodeIfPresent` and a default.
- **Output speed:** `RecordingProjectState.options.speed` stores the numeric multiplier. A missing value means 1×;
  unsupported values fail decoding. Only 2× and 4× require `ProjectFeatures.recordingSpeed` (`"recordingSpeed"`),
  preventing older builds from silently exporting those projects at 1×. The packaged source is never retimed.
- **Tracked redactions:** `ProjectFeatures.redactionTracks` (`"redactionTracks"`, never renamed) is required, and so
  written to `manifest.json`, exactly when some annotation in the state (screenshot or recording) has a `track`.
  A project without one does not require the tracking feature. A build that doesn't know the
  feature refuses the project with `unsupportedFeatures` ("Update Glint to open it") rather than opening it with
  redactions that no longer follow their content. Tracks round-trip whole (keyframes, uncertain intervals and their
  resolutions, analysed range, frame bounds), so a reopened recording keeps its per-frame rect, flagged intervals and
  fail-safe cover, and `RedactionGate` still blocks Export, Copy, Share and Drag until every flagged interval inside
  the trim is accepted, keyframed or trimmed away. A track with more than `RedactionTrack.maxKeyframes` (100,000)
  keyframes or `maxUncertainIntervals` (1,000) intervals fails to decode, so `read` refuses the project as `damaged`.
  A track that is merely invalid (no keyframes, overlapping intervals, missing frame bounds) still opens, covers the
  whole frame and blocks export until its redaction is deleted or trimmed away. `write` refuses a `project.json` over
  `Limits.projectBytes` (64 MiB) with `writeFailed`, so a project that saves also reopens.
- **Presentation:** `RecordingProjectState.presentation` defaults to `Presentation()` when omitted, including in
  older projects. It stores pointer samples, click events, removed click IDs, cursor styling and all zoom segments
  in `project.json`, and restores them before the editor's preview and export subscriptions start.
  `ProjectFeatures.presentation` (`"presentation"`, never renamed) is required whenever this value differs from
  `Presentation()`, even for disabled effects or an inert capture: older builds must not silently discard editable
  data. Normal-speed projects with neither presentation data nor tracked redactions require no features.
- `write` encodes into a staging folder next to `url` and swaps it in with one replace, so a failure leaves any
  existing project untouched. Image backgrounds and watermarks are re-encoded into `assets/` (the user's file paths are
  never stored); a desktop-wallpaper background stores only the setting. Recordings are copied in, never moved.
- `read` opens every member relative to the package with `O_NOFOLLOW` (symlinks and folders where a file belongs are
  refused with `unsafeMember`), caps sizes (`ProjectStore.Limits`), never follows paths found in the JSON, and reads
  each member once. Assets are written from their validated bytes, and the video is cloned (or stream-copied) from the
  validated descriptor, into a new private `0700` folder under `snapshotRoot` (default: `GlintProjects` in the
  temporary folder); the returned URLs point there, so later changes to the package can't reach the open editor. The
  project owns that folder (`snapshotDirectory`): call `discardSnapshot()` once nothing reads it any more (the app
  does so when the editor closes and any project save has finished). A failed read leaves no snapshot behind;
  `removeAllSnapshots()` clears leftovers and is meant for launch only. Errors are `ProjectFormatError` (`LocalizedError`): `notAProject`,
  `newerVersion(Int)`, `unsupportedFeatures([String])`, `missingMember(String)`, `unsafeMember(String)`,
  `memberTooLarge(String)`, `damaged(String)`, `mismatchedSource`, `unreadableAsset(String)`, `writeFailed(String)`.
- `ProjectStore.isProject(_:)` checks the extension; `defaultFileName(date:timeZone:)` gives
  `Glint Project 2026-11-05 at 14.29.16.glint`; `contentType` is the exported `UTType`.
- Projects are never output-retention files: `OutputRetention` only manages the images it indexed.

## Preferences
`AppPreferences(defaults:)` (`.shared`), typed properties for folders, `saveHistory`, `saveRaw`, `saveOutput`,
`copyToClipboardAfterCapture`, `openEditorAfterCapture`, `autoBalance`, `autoRedact` + `autoRedactOptions`,
`defaultPresetName`, `hotkeys`, `hideDockIcon`, `launchAtLogin` (value only; app registers the login item),
`soundsEnabled`, `notificationsEnabled`, `theme` (`AppTheme`), `closeAfterCopy`, `hideWindowsDuringCapture`,
`fileNameTemplate`, `exportFormat`, `exportScale`, `lastRenderSettings`, `rememberSettings` (whether new screenshots, in
the editor and in automatic export, start from `lastRenderSettings` instead of the default preset; until set, on
unless `defaultPresetName` is set),
`keepCopiedImages` (opt-in, off by default: keep copied and dragged composed images for Reopen Last Image; key
`glint.keepCopiedImages`), `keepRecordings` (opt-in, off by default and independent of `keepCopiedImages`: keep the
original clip of every finished recording for Reopen Last Video; key `glint.keepRecordings`; see Recording
retention), `outputRetention` (`OutputRetentionPeriod`, `.forever` by default and shared by kept screenshots and
recordings; stored as a day count under `glint.outputRetentionDays`, where an unknown or negative value reads as
`.forever`; see Output retention),
`annotationColor`, `redactColor`;
`AppPreferences.Key`, `resetToDefaults()` (which also restores `keepCopiedImages`, `keepRecordings` and `outputRetention`).
The `AppPreferences.redactStyle` property has been removed. The legacy `glint.redactStyle` key is ignored
by editing and automatic redaction, and is still cleared by `resetToDefaults()`. Manual redaction mode is not persisted.
`KeyCombo(keyCode, modifiers: KeyModifiers)` with `.displayString`, `.carbonModifiers`; `HotkeyAction`
(`captureArea` ⌃⌥⌘4, `captureAreaToClipboard` ⌃⌥⌘5, `captureWindow` ⌃⌥⌘6, `captureFullscreen` ⌃⌥⌘3,
`captureText` ⌃⌥⌘7, `repeatLast` ⌃⌥⌘R, `recordScreen` ⌃⌥⌘9); `HotkeyAction.defaultCombo`.
