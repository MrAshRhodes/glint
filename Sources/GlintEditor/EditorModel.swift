import AppKit
import Combine
import GlintCore

enum EditorTool: String, CaseIterable {
    case select, text, arrow, redact, shape, zoom, pen, highlighter, counter

    var title: String {
        switch self {
        case .select: return "Select"
        case .text: return "Text"
        case .arrow: return "Arrow"
        case .redact: return "Redact / Obfuscate"
        case .shape: return "Shape"
        case .zoom: return "Zoom"
        case .pen: return "Pen"
        case .highlighter: return "Highlighter"
        case .counter: return "Counter"
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .text: return "textformat"
        case .arrow: return "arrow.up.right"
        case .redact: return "eye.slash"
        case .shape: return "square.on.circle"
        case .zoom: return "plus.magnifyingglass"
        case .pen: return "pencil.tip"
        case .highlighter: return "highlighter"
        case .counter: return "1.circle"
        }
    }

    /// The unmodified key that selects this tool. The toolbar labels and the editor's key handling both read it,
    /// so the shortcut shown is always the one that works.
    var keyHint: String {
        switch self {
        case .select: return "V"
        case .text: return "1"
        case .arrow: return "2"
        case .redact: return "3"
        case .shape: return "4"
        case .zoom: return "Z"
        case .pen: return "P"
        case .highlighter: return "H"
        case .counter: return "C"
        }
    }

    /// The tool whose `keyHint` matches `key`, ignoring case.
    init?(shortcutKey key: String) {
        guard let tool = Self.allCases.first(where: { $0.keyHint.lowercased() == key.lowercased() }) else { return nil }
        self = tool
    }

    var tip: String {
        switch self {
        case .select: return "Click to select, drag to move, Delete removes"
        case .text: return "Click to add text (press 1 again to change size)"
        case .arrow: return "Drag to draw an arrow (press 2 again for a plain line); hold Shift for 45°"
        case .redact: return "Choose Solid or Pixelate for secrets; Blur only obscures. Use the style menu to change mode."
        case .shape: return "Drag to draw a shape (press 4 again to change shape); hold Shift for squares"
        case .zoom: return "Drag around a detail to magnify it (press Z again for circle or rectangle); drag the inset to move it"
        case .pen: return "Draw freehand"
        case .highlighter: return "Highlight with a translucent stroke"
        case .counter: return "Click to place numbered markers"
        }
    }
}

enum ShapeVariant: String, CaseIterable {
    case rectangle, rounded, ellipse, line
    var next: ShapeVariant {
        let all = ShapeVariant.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

enum TextSizeVariant: Double, CaseIterable {
    case small = 15, normal = 30, big = 55
    var next: TextSizeVariant {
        let all = TextSizeVariant.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

enum ZOrderMove { case forward, backward, front, back }

/// Why the editor refuses to produce output.
enum EditorError: LocalizedError, Equatable {
    /// The first automatic redaction pass has not finished, so the pixels may still hold what it is about to cover.
    case redactionPending

    var errorDescription: String? {
        switch self {
        case .redactionPending:
            return "Glint is still checking this capture for sensitive information. Try again in a moment."
        }
    }
}

struct Preview {
    var image: CGImage
    var layout: RenderLayout
    var mapper: CanvasMapper
}

/// The capture placed on the canvas where the composed preview will put it, without composing anything.
struct ProvisionalPreview {
    var frame: ProvisionalFrame
    var mapper: CanvasMapper
}

/// Moments in the editor's opening that `EditorModel.milestones` times from when the model was created.
enum EditorMilestone: Hashable {
    /// An image of the capture, provisional or composed, was first drawn on the canvas.
    case firstImage
    /// The first composed preview was published.
    case composedPreview
}

enum ZoomAreaEditPhase { case began, changed, ended }

@MainActor
final class EditorModel: ObservableObject {
    private(set) var image: CGImage
    let isRecording: Bool
    var onBeginEditing: (() -> Void)?
    let backingScale: CGFloat
    /// The unstyled capture on disk. Capture writes it in the background, so it is set once the file exists.
    @Published private(set) var rawURL: URL?
    let source: String?
    /// The image is already a finished output, so it opens flattened and its look isn't remembered.
    let isComposed: Bool
    /// The editor was opened from a saved project, so its look is the project's and isn't remembered.
    let isRestored: Bool
    let preferences: AppPreferences
    let presetStore: PresetStore
    /// Set when the editor only designs a preset; the image is a throwaway preview.
    let design: PresetDesign?
    let undoManager = UndoManager()
    private(set) var editRevision = 0

    @Published var settings: RenderSettings {
        didSet {
            if isRecording, settings.autoBalance { settings.autoBalance = false }
            guard settings != oldValue else { return }
            editRevision += 1
            onBeginEditing?()
            if settings.usesDesktopWallpaper != oldValue.usesDesktopWallpaper { refreshWallpaper() }
            if remembersSettings {
                preferences.lastRenderSettings = settings
                preferences.autoBalance = settings.autoBalance
            }
            refreshProvisional()
            requestRender()
        }
    }
    @Published private(set) var annotations: [Annotation] = [] {
        didSet {
            editRevision += 1
            refreshProvisional()
            requestRender()
        }
    }
    /// Always empty while a zoom area is being edited, so Delete, nudges and other selection commands can't
    /// touch annotations the canvas isn't showing handles for.
    @Published var selection: Set<UUID> = [] {
        didSet {
            if editedZoomArea != nil, !selection.isEmpty { selection = [] }
            if selection != oldValue { styleCoalesceKey = nil }
        }
    }
    @Published private(set) var recordingTime: TimeInterval = 0
    /// Click highlights, cursor emphasis and zoom of a recording; nil (or inert) leaves every frame unchanged.
    var presentation: Presentation? {
        didSet { if presentation != oldValue { requestRender() } }
    }
    /// The zoom area being chosen on the canvas, in source pixels; nil when no zoom area is being edited.
    @Published var editedZoomArea: CGRect? {
        didSet { if editedZoomArea != nil, !selection.isEmpty { selection = [] } }
    }
    /// Called as the canvas moves or resizes `editedZoomArea`; the owner applies the change.
    var onZoomAreaEdit: ((CGRect, ZoomAreaEditPhase) -> Void)?
    /// Shows the whole frame while a zoom area is being chosen; exports always zoom.
    var showsWholeFrame = false {
        didSet { if showsWholeFrame != oldValue { requestRender() } }
    }
    @Published var tool: EditorTool = .select {
        didSet { if tool != oldValue { onBeginEditing?() } }
    }
    @Published var shapeVariant: ShapeVariant = .rectangle
    @Published var arrowIsLine = false
    @Published var redactStyle: RedactionStyle = .solid
    @Published var textSize: TextSizeVariant = .normal
    @Published var magnifierShape: MagnifierShape = .circle
    @Published var magnification: Double = 2
    @Published var magnifierShowsSourceOutline = true
    @Published var magnifierShowsConnector = true
    @Published var defaultStyle: AnnotationStyle
    @Published var editingID: UUID? {
        didSet {
            if editingID != oldValue {
                if editingID != nil { onBeginEditing?() }
                requestRender()
            }
        }
    }
    @Published private(set) var preview: Preview?
    /// Where the capture will sit once composed, so the canvas can show it before the first composed preview
    /// exists. Nil once that preview is published, when no placement can be predicted, and while redaction is pending.
    @Published private(set) var provisional: ProvisionalPreview?
    /// The editor is still running automatic redaction on a capture that hasn't been redacted yet, so nothing drawn
    /// from its pixels is shown or published until that pass finishes.
    @Published private(set) var awaitsRedaction = false
    /// What automatic redaction found in this capture: the capture pipeline's finished answer when the editor reused
    /// it, otherwise the editor's own pass. `pending` while a pass runs, `failed` when recognition failed, and
    /// `cancelled` once the editor closed mid-pass.
    @Published private(set) var redactionAnalysis: RedactionAnalysis = .notRequested
    @Published private(set) var wallpaperProblem: String?
    @Published var presets: [Preset] = []
    @Published var statusMessage: String?
    @Published var ocrLines: [RecognizedLine] = []
    @Published var redactOptions: SensitiveInfoOptions
    @Published var redactColor: RGBAColor
    @Published var isBusy = false
    /// How the image fits the canvas; a tall image starts at Fit Width.
    @Published var canvasZoom: CanvasZoom
    @Published var lastRedactSummary: String?
    @Published var designName: String
    @Published var designMakeDefault = false

    /// Desired preview size in device pixels (set by the canvas).
    var previewTarget = CGSize(width: 1800, height: 1200)

    /// Keeps what a preview, copy or export repeats for this capture, so a change that doesn't touch it doesn't redo it.
    let renderCache: RenderCache
    private let recognizeText: (CGImage) async throws -> [RecognizedLine]
    /// Replaces the default wallpaper lookup, which decodes the file off the main thread. Tests inject one.
    private let wallpaperProvider: (@MainActor () -> Result<CGImage, DesktopWallpaperError>)?
    private let wallpaperURL: @MainActor () -> URL?
    private var wallpaperImage: CGImage?
    /// The wallpaper being decoded off the main thread, and the request that identifies its result.
    private var wallpaperLoad: (request: Int, url: URL?)?
    private var wallpaperRequests = 0
    private var rendering = false
    /// `editor.open`: from this model's creation to its first finished preview.
    private var openSignpost: CaptureSignposts.Interval?
    private var dirty = false
    private var scheduled = false
    /// Cleared once the first composed preview exists or the first render fails.
    private var providesProvisional = false
    private let created = ProcessInfo.processInfo.systemUptime
    /// Seconds from creating the model to each opening milestone reached so far.
    private(set) var milestones: [EditorMilestone: TimeInterval] = [:]
    var onMilestone: ((EditorMilestone, TimeInterval) -> Void)?
    private var interactionBase: [Annotation]?
    private var styleCoalesceKey: String?
    private var styleEditDate = Date.distantPast
    private var autoRedactIDs: Set<UUID> = []
    /// The latest automatic redaction pass, and the one that applies its result: a pass that finds a newer one, or a
    /// closed editor, when its recognition returns discards what it read.
    private var redactionGeneration = 0
    /// The pass started when the editor opened, kept so closing the editor can cancel it.
    private var redactionPass: Task<Void, Never>?
    private var isClosed = false
    /// The text last read from `image`, so redacting again (with other categories) or Detect Text doesn't read the
    /// same pixels twice.
    private var recognition: (image: CGImage, lines: [RecognizedLine])?

    typealias Renderer = @Sendable (_ image: CGImage, _ settings: RenderSettings, _ annotations: [Annotation],
                                    _ backingScale: CGFloat, _ backgroundImage: CGImage?,
                                    _ wallpaper: CGImage?, _ annotationTime: TimeInterval?) throws -> RenderResult
    static let compositorRenderer: Renderer = { image, settings, annotations, scale, background, wallpaper, time in
        try Compositor.renderDetailed(image: image, settings: settings, annotations: annotations, backingScale: scale,
                                      backgroundImage: background, wallpaper: wallpaper, annotationTime: time)
    }
    /// `compositorRenderer` that reuses `cache` between renders of the same capture; pixels are identical.
    static func cachedRenderer(_ cache: RenderCache) -> Renderer {
        { image, settings, annotations, scale, background, wallpaper, time in
            try Compositor.renderDetailed(image: image, settings: settings, annotations: annotations,
                                          backingScale: scale, backgroundImage: background, wallpaper: wallpaper,
                                          annotationTime: time, cache: cache)
        }
    }
    /// Composes previews and final output; replaceable so tests can force render failures.
    var renderer: Renderer

    typealias PresentationRenderer = @Sendable (_ image: CGImage, _ settings: RenderSettings,
                                                _ annotations: [Annotation], _ backingScale: CGFloat,
                                                _ backgroundImage: CGImage?, _ wallpaper: CGImage?,
                                                _ annotationTime: TimeInterval?,
                                                _ presentation: Presentation) throws -> RenderResult
    static let compositorPresentationRenderer: PresentationRenderer = {
        image, settings, annotations, scale, background, wallpaper, time, presentation in
        try Compositor.renderDetailed(image: image, settings: settings, annotations: annotations, backingScale: scale,
                                      backgroundImage: background, wallpaper: wallpaper, annotationTime: time,
                                      presentation: presentation)
    }
    /// Used instead of `renderer` while a recording has presentation effects.
    var presentationRenderer: PresentationRenderer = EditorModel.compositorPresentationRenderer

    /// What the preview draws: no zoom while the area is being chosen.
    private var previewPresentation: Presentation? {
        guard isRecording, var presentation else { return nil }
        if showsWholeFrame { presentation.settings.zooms = [] }
        return presentation.isInert ? nil : presentation
    }

    private var exportPresentation: Presentation? {
        guard isRecording, let presentation, !presentation.isInert else { return nil }
        return presentation
    }

    /// True when exported frames depend on the time they are shown at, not just on the source frame.
    func recordingRendersTimedEffects(in range: ClosedRange<TimeInterval>) -> Bool {
        exportPresentation != nil || annotations.contains { annotation in
            if let timing = annotation.visibleRange, timing.isValid {
                guard timing.end > range.lowerBound, timing.start < range.upperBound else { return false }
                if timing.start > range.lowerBound || timing.end < range.upperBound { return true }
            }
            // Only opaque redactions support tracking. Their cover can move between source frames
            // or switch to a reviewed fixed cover even when all keyframe positions agree.
            guard annotation.isTrackable, let track = annotation.track, let first = track.keyframes.first else {
                return false
            }
            return track.keyframes.contains { $0.rect != first.rect }
                || track.uncertainIntervals.contains { $0.resolution == .fixedCover }
        }
    }

    init(context: EditorContext, preferences: AppPreferences, presetStore: PresetStore, design: PresetDesign? = nil,
         recognizeText: @escaping (CGImage) async throws -> [RecognizedLine] = { try await TextRecognizer.recognize(in: $0) },
         wallpaperProvider: (@MainActor () -> Result<CGImage, DesktopWallpaperError>)? = nil,
         wallpaperURL: @escaping @MainActor () -> URL? = { DesktopWallpaper.currentURL() }) {
        openSignpost = CaptureSignposts.begin("editor.open")
        let cache = RenderCache()
        self.renderCache = cache
        self.renderer = EditorModel.cachedRenderer(cache)
        self.image = context.image
        self.isRecording = context.isRecording
        self.backingScale = max(context.backingScale, 1)
        self.canvasZoom = context.isRecording || design != nil ? .fit : CanvasZoom.initial(for: context.image.pixelSize)
        self.rawURL = context.rawURL
        self.source = context.source
        self.isComposed = context.isComposed
        self.isRestored = context.restored != nil
        self.preferences = preferences
        self.presetStore = presetStore
        self.design = design
        self.designName = design?.name ?? ""
        self.recognizeText = recognizeText
        self.wallpaperProvider = wallpaperProvider
        self.wallpaperURL = wallpaperURL
        var initialSettings = design?.settings ?? context.restored?.settings
            ?? (context.isComposed ? .passThrough : EditorHeadless.initialSettings(preferences: preferences, presetStore: presetStore))
        if context.isRecording { initialSettings.autoBalance = false }
        self.settings = initialSettings
        self.redactOptions = preferences.autoRedactOptions
        self.redactColor = preferences.redactColor
        var style = AnnotationStyle(color: preferences.annotationColor)
        style.strokeWidth = 4 * Double(max(context.backingScale, 1))
        style.fontSize = TextSizeVariant.normal.rawValue * Double(max(context.backingScale, 1))
        style.intensity = 14 * Double(max(context.backingScale, 1))
        self.defaultStyle = style
        self.presets = presetStore.presets
        self.designMakeDefault = designIsDefault
        if design == nil, let restored = context.restored { self.annotations = restored.annotations }
        let reusesRedaction = automaticallyRedacts
            && context.redaction.isReusable(for: RedactionAnalysis.Settings(detector: redactOptions))
        awaitsRedaction = automaticallyRedacts && !reusesRedaction
        if awaitsRedaction {
            redactionAnalysis = .pending
        } else {
            // Nothing is running here, so a `pending` handed in has no pass to finish it.
            redactionAnalysis = context.redaction.isPending ? .notRequested : context.redaction
            if reusesRedaction { lastRedactSummary = context.redaction.summary }
        }
        providesProvisional = design == nil && !isRecording
        refreshProvisional()
        refreshWallpaper()
        requestInitialRender()
        if awaitsRedaction { redactionPass = Task { [weak self] in await self?.runInitialAutoRedact() } }
    }

    deinit { CaptureSignposts.end(openSignpost, .cancelled) }

    // MARK: State helpers

    /// A normal capture is scanned for sensitive information when the editor opens, if the preference is on.
    private var automaticallyRedacts: Bool {
        preferences.autoRedact && design == nil && !isComposed && !isRecording && !isRestored
    }

    /// A normal capture remembers its look for the next one; a preset designer, reopened image or project must not
    /// overwrite it.
    private var remembersSettings: Bool { design == nil && !isComposed && !isRecording && !isRestored }

    /// The editable state to save in a project: the original capture's look and annotations, never flattened.
    func screenshotProjectState() -> ScreenshotProjectState {
        ScreenshotProjectState(settings: settings, annotations: annotations, backingScale: Double(backingScale),
                               source: source)
    }

    var isEditable: Bool {
        settings.tilt.isFlat && settings.rotation == .none && !settings.flipHorizontal && !settings.flipVertical
    }

    var selectedAnnotations: [Annotation] { annotations.filter { selection.contains($0.id) } }

    func isVisible(_ annotation: Annotation) -> Bool {
        !isRecording || annotation.isVisible(at: recordingTime)
    }

    var visibleAnnotations: [Annotation] { annotations.filter { isVisible($0) } }

    var hasTimeLimitedRedactions: Bool {
        isRecording && annotations.contains {
            $0.visibleRange != nil && ($0.isRedaction || $0.isObfuscation)
        }
    }

    private func redactionMode(of annotation: Annotation) -> RedactionStyle? {
        switch annotation.kind {
        case .redact: return .solid
        case .blur: return .blur
        case .pixelate: return .pixelate
        default: return nil
        }
    }

    var activeRedactionModes: Set<RedactionStyle> {
        if selection.isEmpty { return tool == .redact ? [redactStyle] : [] }
        return Set(selectedAnnotations.compactMap { redactionMode(of: $0) })
    }

    var currentRedactStyle: RedactionStyle {
        selectedAnnotations.compactMap { redactionMode(of: $0) }.first ?? redactStyle
    }

    func redactionAppearance(for mode: RedactionStyle) -> AnnotationStyle {
        if let selected = selectedAnnotations.first(where: { redactionMode(of: $0) == mode }) {
            return selected.style
        }
        var style = defaultStyle
        style.color = redactColor
        return style
    }

    var showsObfuscationWarning: Bool {
        activeRedactionModes.contains(.blur)
    }

    var canUndo: Bool { undoManager.canUndo }
    var canRedo: Bool { undoManager.canRedo }

    private var pixelScale: Double { Double(backingScale) }

    /// Called once the raw capture has been written, which can be after the editor opened: reveals Open Raw.
    func rawFileSaved(_ url: URL) {
        rawURL = url
    }

    // MARK: Rendering

    private func refreshWallpaper() {
        wallpaperImage = nil
        wallpaperProblem = nil
        wallpaperLoad = nil
        guard settings.usesDesktopWallpaper else { return }
        if let wallpaperProvider {
            apply(wallpaperProvider())
            return
        }
        // A large wallpaper takes long enough to decode that doing it here would stall the window, so it is read off
        // the main thread. Previews wait for it; an export that needs it sooner decodes it itself.
        wallpaperRequests += 1
        let request = wallpaperRequests, url = wallpaperURL(), files = renderCache.images
        wallpaperLoad = (request, url)
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = DesktopWallpaper.load(url: url, using: files)
            await self?.finishWallpaper(result, request: request)
        }
    }

    private func apply(_ wallpaper: Result<CGImage, DesktopWallpaperError>) {
        switch wallpaper {
        case .success(let image): wallpaperImage = image
        case .failure(let error): wallpaperProblem = error.localizedDescription
        }
    }

    /// A result for a wallpaper that was switched off, requested again or already decoded for an export is ignored.
    private func finishWallpaper(_ result: Result<CGImage, DesktopWallpaperError>, request: Int) {
        guard wallpaperLoad?.request == request else { return }
        wallpaperLoad = nil
        apply(result)
        dirty = true
        kick()
    }

    /// Decodes a wallpaper that is still loading now, from the cache if the other thread just finished it, so an
    /// export never falls back to the plain background.
    private func resolveWallpaperNow() {
        guard let pending = wallpaperLoad else { return }
        wallpaperLoad = nil
        apply(DesktopWallpaper.load(url: pending.url, using: renderCache.images))
        requestRender()
    }

    func chooseBackground(_ background: BackgroundStyle) {
        var updated = settings
        updated.background = background
        updated.usesDesktopWallpaper = false
        settings = updated
    }

    func requestRender() {
        dirty = true
        guard !scheduled else { return }
        scheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000)
            guard let self else { return }
            self.scheduled = false
            self.kick()
        }
    }

    /// The first render doesn't wait out the debounce `requestRender()` adds, since nothing is on screen to coalesce
    /// with. It still hops to a later main-actor turn, so a renderer replaced right after `init` is the one used.
    private func requestInitialRender() {
        dirty = true
        guard !scheduled else { return }
        scheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.kick()
        }
    }

    /// Places the capture on the canvas the way the composed preview will, while that preview is still rendering.
    private func refreshProvisional() {
        guard providesProvisional, preview == nil, !awaitsRedaction,
              let frame = ProvisionalFrame(image: image, settings: settings, annotations: annotations,
                                           backingScale: backingScale) else {
            if provisional != nil { provisional = nil }
            return
        }
        provisional = ProvisionalPreview(frame: frame, mapper: CanvasMapper(region: frame.region,
                                                                            contentRect: frame.layout.contentRect))
    }

    private func runInitialAutoRedact() async {
        await runAutoRedact(announce: false)
    }

    /// Ends the wait for automatic redaction, whether or not it found anything, and renders what it left.
    private func releaseRedactionHold() {
        guard awaitsRedaction else { return }
        awaitsRedaction = false
        refreshProvisional()
        dirty = true
        kick()
    }

    /// Ends this editor's automatic redaction for good. A pass still running is cancelled and what it reads is
    /// discarded, so it can never be applied to a capture that is no longer on screen; the analysis is `cancelled`
    /// and, if the first pass had not finished, the capture stays held back so nothing unredacted is drawn or exported.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        redactionGeneration += 1
        redactionPass?.cancel()
        redactionPass = nil
        if redactionAnalysis.isPending { redactionAnalysis = .cancelled }
        isBusy = false
    }

    private func mark(_ milestone: EditorMilestone) {
        guard milestones[milestone] == nil else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - created
        milestones[milestone] = elapsed
        onMilestone?(milestone, elapsed)
    }

    /// Called by the canvas after it draws an image of the capture, provisional or composed.
    func noteImageDrawn() { mark(.firstImage) }

    private func previewScale() -> CGFloat {
        let size = image.pixelSize
        let est = Compositor.layout(contentSize: size, insetApplied: settings.inset >= 1, settings: settings,
                                    backingScale: backingScale)
        let target = previewTarget
        guard est.canvasSize.width > 0, est.canvasSize.height > 0 else { return 1 }
        let fit = min(target.width / est.canvasSize.width, target.height / est.canvasSize.height)
        return max(0.05, min(1, fit))
    }

    private func backgroundURL(for settings: RenderSettings) -> URL? {
        guard case .image(let path, _) = settings.background else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The background image file, decoded again only when the file changed. Previews read it off the main thread.
    private func backgroundImage(for settings: RenderSettings) -> CGImage? {
        backgroundURL(for: settings).flatMap { renderCache.images.image(at: $0) }
    }

    private func kick() {
        guard !rendering, dirty, !awaitsRedaction, wallpaperLoad == nil else { return }
        dirty = false
        rendering = true
        var s = settings
        s.outputScale = settings.outputScale * Double(previewScale())
        let backgroundFile = backgroundURL(for: settings), files = renderCache.images
        let wallpaper = wallpaperImage
        let img = image, scale = backingScale
        let anns = annotations.filter { $0.id != editingID }
        let time = isRecording ? recordingTime : nil
        let renderer = self.renderer
        let activePresentation = previewPresentation, renderPresentation = self.presentationRenderer
        Task.detached(priority: .userInitiated) { [weak self] in
            let bg = backgroundFile.flatMap { files.image(at: $0) }
            let r: RenderResult
            do {
                r = try CaptureSignposts.measure("editor.render") {
                    if let activePresentation {
                        return try renderPresentation(img, s, anns, scale, bg, wallpaper, time, activePresentation)
                    }
                    return try renderer(img, s, anns, scale, bg, wallpaper, time)
                }
            } catch {
                // Fail closed: never fall back to unannotated pixels; keep the last good preview.
                let message = error.localizedDescription
                await self?.failRender(message)
                return
            }
            let p = Preview(image: r.image, layout: r.layout,
                            mapper: CanvasMapper(region: r.region, contentRect: r.layout.contentRect))
            await self?.finishRender(p)
        }
    }

    private func finishRender(_ p: Preview) {
        CaptureSignposts.end(openSignpost)
        openSignpost = nil
        preview = p
        providesProvisional = false
        if provisional != nil { provisional = nil }
        mark(.composedPreview)
        rendering = false
        if dirty { kick() }
    }

    private func failRender(_ message: String) {
        CaptureSignposts.end(openSignpost, .failed)
        openSignpost = nil
        statusMessage = message
        if preview == nil {
            providesProvisional = false
            if provisional != nil { provisional = nil }
        }
        rendering = false
        if dirty { kick() }
    }

    func updatePreviewTarget(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        let old = previewTarget
        previewTarget = size
        if abs(old.width - size.width) / max(old.width, 1) > 0.1 || abs(old.height - size.height) / max(old.height, 1) > 0.1 {
            requestRender()
        }
    }

    /// Full-resolution output with annotations visible at the current recording time burned in.
    /// Throws (e.g. `RenderError.annotationsNotApplied`) rather than returning unredacted pixels, and throws
    /// `EditorError.redactionPending` while the first automatic redaction pass has not finished.
    func renderFinal() throws -> CGImage {
        try finalRenderer()()
    }

    /// Takes every input `renderFinal` reads now, so the render can run off the main actor while the editor goes on
    /// taking edits: nothing changed after this call alters the image it makes. Like `renderFinal` it throws rather
    /// than returning unredacted pixels, and throws `EditorError.redactionPending` while the first automatic
    /// redaction pass has not finished.
    func finalRenderer() -> @Sendable () throws -> CGImage {
        guard !awaitsRedaction else { return { throw EditorError.redactionPending } }
        let image = image, settings = settings, annotations = annotations, scale = backingScale
        let background = backgroundImage(for: settings)
        // A wallpaper that is still loading is decoded by the render itself, so an export never falls back to the
        // plain background and a render run off the main actor takes the decode with it. The load already under way
        // goes on and updates the preview.
        let loadedWallpaper = wallpaperImage
        let pendingWallpaper = wallpaperLoad.map { (url: $0.url, files: renderCache.images) }
        let time = isRecording ? recordingTime : nil
        let presentation = exportPresentation
        let renderer = renderer, presentationRenderer = presentationRenderer
        return {
            let wallpaper = pendingWallpaper.flatMap { try? DesktopWallpaper.load(url: $0.url, using: $0.files).get() }
                ?? loadedWallpaper
            if let presentation {
                return try presentationRenderer(image, settings, annotations, scale, background, wallpaper, time,
                                                presentation).image
            }
            return try renderer(image, settings, annotations, scale, background, wallpaper, time).image
        }
    }

    /// A frame update is not an edit: it uses the existing latest-dirty preview queue without undo or preference writes.
    func updateRecordingFrame(_ frame: CGImage, at time: TimeInterval) {
        guard isRecording else { return }
        image = frame
        recordingTime = time
        requestRender()
    }

    /// Capture every rendering input now; subsequent edits or wallpaper changes cannot alter an in-flight clip.
    func recordingFrameRenderer() -> RecordingExporter.FrameRenderer {
        resolveWallpaperNow()
        let settings = settings, annotations = annotations, scale = backingScale
        let background = backgroundImage(for: settings), wallpaper = wallpaperImage
        let presentation = exportPresentation
        return { frame, time in
            // A missing background must not be lazily read halfway through the clip if the file reappears.
            if case .image = settings.background, background == nil { throw CocoaError(.fileReadNoSuchFile) }
            // Fails closed even if the export gate was bypassed: an unreviewed tracked frame is never written.
            try RedactionGate.validate(annotations, at: time)
            return try Compositor.render(image: frame, settings: settings, annotations: annotations,
                                         backingScale: scale, backgroundImage: background, wallpaper: wallpaper,
                                         annotationTime: time, presentation: presentation)
        }
    }

    // MARK: Annotation editing

    func setAnnotationBoundary(_ seconds: TimeInterval, isStart: Bool, ids: Set<UUID>,
                               sourceDuration: TimeInterval, live: Bool = false) {
        guard isRecording else { return }
        guard seconds.isFinite, sourceDuration.isFinite, sourceDuration > 0 else {
            statusMessage = "Enter a finite annotation time within the recording."
            return
        }
        let minimum = min(1.0 / 600, sourceDuration)
        let updated = annotations.map { annotation -> Annotation in
            guard ids.contains(annotation.id) else { return annotation }
            var annotation = annotation
            let range = annotation.visibleRange ?? AnnotationTiming(start: 0, end: sourceDuration)
            let start: TimeInterval
            let end: TimeInterval
            if isStart {
                end = min(max(range.end, minimum), sourceDuration)
                start = min(max(seconds, 0), end - minimum)
            } else {
                start = min(max(range.start, 0), sourceDuration - minimum)
                end = min(max(seconds, start + minimum), sourceDuration)
            }
            annotation.visibleRange = start == 0 && end == sourceDuration
                ? nil : AnnotationTiming(start: start, end: end)
            return annotation
        }
        if live { updateLive(updated) }
        else { setAnnotations(updated, actionName: "Change Annotation Timing") }
    }

    func moveAnnotationRange(to seconds: TimeInterval, id: UUID,
                             sourceDuration: TimeInterval, live: Bool = false) {
        guard isRecording else { return }
        guard seconds.isFinite, sourceDuration.isFinite, sourceDuration > 0 else {
            statusMessage = "Enter a finite annotation time within the recording."
            return
        }
        let updated = annotations.map { annotation -> Annotation in
            guard annotation.id == id, let range = annotation.visibleRange else { return annotation }
            let span = min(range.end - range.start, sourceDuration)
            let start = min(max(seconds, 0), sourceDuration - span)
            var annotation = annotation
            annotation.visibleRange = span == sourceDuration ? nil : AnnotationTiming(start: start, end: start + span)
            return annotation
        }
        if live { updateLive(updated) }
        else { setAnnotations(updated, actionName: "Move Annotation Timing") }
    }

    func showAnnotationsThroughout(_ ids: Set<UUID>) {
        guard isRecording else { return }
        setAnnotations(annotations.map { annotation in
            var annotation = annotation
            if ids.contains(annotation.id) { annotation.visibleRange = nil }
            return annotation
        }, actionName: "Show Throughout Recording")
    }

    private func nextZ() -> Int { (annotations.map(\.z).max() ?? -1) + 1 }

    func setAnnotations(_ new: [Annotation], actionName: String?) {
        let old = annotations
        guard old != new else { return }
        onBeginEditing?()
        styleCoalesceKey = nil
        // Mid-interaction, this change undoes back to the interaction's start; see rebaseInteraction.
        let undoState = rebaseInteraction(from: old, to: new) ?? old
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.setAnnotations(undoState, actionName: actionName) }
        }
        if let actionName, !undoManager.isUndoing, !undoManager.isRedoing { undoManager.setActionName(actionName) }
        annotations = new
        selection = selection.filter { id in new.contains { $0.id == id } }
        objectWillChange.send()
    }

    /// Applies a change made during a drag or edit (e.g. auto-redact finishing) to the interaction's starting state
    /// too, so ending, cancelling or undoing the interaction keeps it. Annotations the interaction itself changed or
    /// created stay as they were at its start. Returns the previous starting state, or nil outside an interaction.
    private func rebaseInteraction(from old: [Annotation], to new: [Annotation]) -> [Annotation]? {
        guard let base = interactionBase else { return nil }
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let newByID = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let baseIDs = Set(base.map(\.id))
        var rebased = base.compactMap { b -> Annotation? in
            guard let n = newByID[b.id] else { return oldByID[b.id] == nil ? b : nil }
            return oldByID[b.id] == b ? n : b
        }
        rebased += new.filter { !baseIDs.contains($0.id) && oldByID[$0.id] == nil }
        interactionBase = rebased
        return base
    }

    func beginInteraction() {
        // A drag or inline text edit can still be in progress when a copy finishes.
        editRevision += 1
        onBeginEditing?()
        interactionBase = annotations
    }

    /// Applies a live (non-undoable) change during a drag.
    func updateLive(_ new: [Annotation]) { annotations = absorbingTrackedEdits(new) }

    func endInteraction(actionName: String) {
        guard let base = interactionBase else { return }
        interactionBase = nil
        let final = annotations
        guard final != base else { return }
        annotations = base
        setAnnotations(final, actionName: actionName)
    }

    func cancelInteraction() {
        if let base = interactionBase { annotations = base }
        interactionBase = nil
    }

    func makeAnnotation(_ kind: AnnotationKind) -> Annotation {
        var style = defaultStyle
        let k = pixelScale
        switch kind {
        case .highlighter:
            style.color = RGBAColor(r: 1, g: 0.86, b: 0.1)
            style.strokeWidth = 22 * k
            style.opacity = 0.5
        case .redact, .pixelate:
            style.color = redactColor.with(alpha: 1)
            style.redactionSecondaryColor = style.redactionSecondaryColor.with(alpha: 1)
            style.opacity = 1
            style.cornerRadius = 0
        case .text:
            style.fontSize = defaultStyle.fontSize
        case .counter:
            style.fontSize = max(defaultStyle.fontSize * 0.65, 18 * k)
        case .rectangle where shapeVariant == .rounded && tool == .shape:
            style.cornerRadius = 16 * k
        default: break
        }
        return Annotation(z: nextZ(), kind: kind, style: style)
    }

    func append(_ a: Annotation) { annotations.append(a) }

    func replace(_ a: Annotation) {
        guard let i = annotations.firstIndex(where: { $0.id == a.id }) else { return }
        annotations[i] = isRecording ? Self.absorbTrackedEdit(a, current: annotations[i], at: recordingTime) : a
    }

    func nextCounterNumber() -> Int {
        let nums = annotations.compactMap { a -> Int? in if case .counter(_, let n) = a.kind { return n }; return nil }
        return (nums.max() ?? 0) + 1
    }

    func deleteSelected() {
        guard !selection.isEmpty else { return }
        setAnnotations(annotations.filter { !selection.contains($0.id) }, actionName: "Delete")
        selection = []
    }

    func duplicateSelected() {
        let copies = selectedAnnotations.map { a -> Annotation in
            var c = a.translated(by: CGSize(width: 20 * pixelScale, height: 20 * pixelScale))
            c.id = UUID()
            return c
        }
        guard !copies.isEmpty else { return }
        var all = annotations
        var z = nextZ()
        var placed: [Annotation] = []
        for var c in copies { c.z = z; z += 1; placed.append(c) }
        all.append(contentsOf: placed)
        setAnnotations(all, actionName: "Duplicate")
        selection = Set(placed.map(\.id))
    }

    func selectAll() { selection = Set(annotations.map(\.id)) }

    func nudge(dx: CGFloat, dy: CGFloat) {
        guard !selection.isEmpty else { return }
        let d = CGSize(width: dx, height: dy)
        // A lone magnifier nudges its inset; its source stays on the detail it magnifies.
        let part: MagnifierPart? = selection.count == 1 ? .inset : nil
        let moved = annotations.map {
            selection.contains($0.id) ? AnnotationGeometry.moved(editingView($0), part: part, by: d) : $0
        }
        setAnnotations(absorbingTrackedEdits(moved), actionName: "Move")
    }

    func reorder(_ move: ZOrderMove) {
        guard !selection.isEmpty else { return }
        var arr = annotations.sorted { $0.z < $1.z }
        let sel = selection
        switch move {
        case .front:
            arr = arr.filter { !sel.contains($0.id) } + arr.filter { sel.contains($0.id) }
        case .back:
            arr = arr.filter { sel.contains($0.id) } + arr.filter { !sel.contains($0.id) }
        case .forward:
            if arr.count > 1 { for i in stride(from: arr.count - 2, through: 0, by: -1) where sel.contains(arr[i].id) && !sel.contains(arr[i + 1].id) { arr.swapAt(i, i + 1) } }
        case .backward:
            if arr.count > 1 { for i in 1..<arr.count where sel.contains(arr[i].id) && !sel.contains(arr[i - 1].id) { arr.swapAt(i, i - 1) } }
        }
        for i in arr.indices { arr[i].z = i }
        setAnnotations(arr, actionName: "Arrange")
    }

    /// Edits style of the selection (or only the defaults when nothing is selected).
    func updateStyle(key: String, _ change: (inout AnnotationStyle) -> Void) {
        change(&defaultStyle)
        if key == "color", !selectedAnnotations.contains(where: { $0.isRedaction || $0.isObfuscation }) {
            preferences.annotationColor = defaultStyle.color
        }
        guard !selection.isEmpty else { return }
        var new = annotations
        for i in new.indices where selection.contains(new[i].id) { change(&new[i].style) }
        let coalesce = styleCoalesceKey == key && Date().timeIntervalSince(styleEditDate) < 1
        if coalesce { annotations = new } else { setAnnotations(new, actionName: "Change Style") }
        styleCoalesceKey = key
        styleEditDate = Date()
    }

    func setRedactColor(_ c: RGBAColor) {
        let opaque = c.with(alpha: 1)
        redactColor = opaque
        preferences.redactColor = opaque
        updateRedactionAppearance(actionName: "Change Redaction Colour", matching: { $0.isRedaction }) {
            $0.color = opaque
        }
    }

    private func updateRedactionAppearance(actionName: String, matching: (Annotation) -> Bool,
                                           _ change: (inout AnnotationStyle) -> Void) {
        var updated = annotations
        for i in updated.indices where selection.contains(updated[i].id) && matching(updated[i]) {
            change(&updated[i].style)
        }
        setAnnotations(updated, actionName: actionName)
    }

    func setRedactPattern(_ pattern: RedactionPattern) {
        defaultStyle.redactionPattern = pattern
        updateRedactionAppearance(actionName: "Change Redaction Pattern", matching: { redactionMode(of: $0) == .solid }) {
            $0.redactionPattern = pattern
        }
    }

    func setRedactSecondaryColor(_ color: RGBAColor) {
        let opaque = color.with(alpha: 1)
        defaultStyle.redactionSecondaryColor = opaque
        updateRedactionAppearance(actionName: "Change Checkerboard Colour", matching: { redactionMode(of: $0) == .solid }) {
            $0.redactionSecondaryColor = opaque
        }
    }

    func setPixelateHighlight(_ enabled: Bool) {
        defaultStyle.pixelateHighlight = enabled
        updateRedactionAppearance(actionName: "Change Pixelate Highlight", matching: { redactionMode(of: $0) == .pixelate }) {
            $0.pixelateHighlight = enabled
        }
    }

    func setRedactCellSize(_ size: Double) {
        guard size.isFinite else { return }
        let size = min(max(size, 2 * pixelScale), 60 * pixelScale)
        defaultStyle.intensity = size
        updateRedactionAppearance(actionName: "Change Redaction Cell Size", matching: {
            self.redactionMode(of: $0) == .pixelate
                || (self.redactionMode(of: $0) == .solid && $0.style.redactionPattern == .checkerboard)
        }) { $0.intensity = size }
    }

    func setBlurIntensity(_ intensity: Double) {
        guard intensity.isFinite else { return }
        let intensity = min(max(intensity, 2 * pixelScale), 60 * pixelScale)
        defaultStyle.intensity = intensity
        updateRedactionAppearance(actionName: "Change Blur Intensity", matching: { redactionMode(of: $0) == .blur }) {
            $0.intensity = intensity
        }
    }

    func setRedactStyle(_ mode: RedactionStyle) {
        redactStyle = mode
        let skipsTracked = mode == .blur && selectionHasTrackedRedaction
        if skipsTracked { statusMessage = "Tracked redactions can't use Blur. Remove tracking first." }
        let updated = annotations.map { annotation -> Annotation in
            guard selection.contains(annotation.id), redactionMode(of: annotation) != nil else { return annotation }
            if mode == .blur, annotation.track != nil { return annotation }
            var annotation = annotation
            let rect = annotation.boundingBox
            if annotation.isObfuscation && mode != .blur { annotation.style.color = redactColor }
            switch mode {
            case .solid: annotation.kind = .redact(rect)
            case .blur: annotation.kind = .blur(rect)
            case .pixelate: annotation.kind = .pixelate(rect)
            }
            if mode != .blur {
                annotation.style.color = annotation.style.color.with(alpha: 1)
                annotation.style.redactionSecondaryColor = annotation.style.redactionSecondaryColor.with(alpha: 1)
                annotation.style.opacity = 1
                annotation.style.cornerRadius = 0
            }
            return annotation
        }
        setAnnotations(updated, actionName: "Change Redaction Mode")
    }

    // MARK: Magnifier

    var selectedMagnifiers: [Magnifier] {
        selectedAnnotations.compactMap { if case .magnify(let m) = $0.kind { return m }; return nil }
    }

    /// Whether the inspector shows zoom controls: for selected magnifiers, or the defaults while the Zoom tool is active.
    var showsMagnifierControls: Bool { selection.isEmpty ? tool == .zoom : !selectedMagnifiers.isEmpty }

    var currentMagnifierShape: MagnifierShape { selectedMagnifiers.first?.shape ?? magnifierShape }
    var currentMagnification: Double { selectedMagnifiers.first?.magnification ?? magnification }
    var currentMagnifierShowsSourceOutline: Bool { selectedMagnifiers.first?.showsSourceOutline ?? magnifierShowsSourceOutline }
    var currentMagnifierShowsConnector: Bool { selectedMagnifiers.first?.showsConnector ?? magnifierShowsConnector }

    /// Inset for a new magnifier of `source`: magnified beside it inside the image when there is room, otherwise
    /// to the right outside the image (the canvas grows to fit).
    static func magnifierInset(for source: CGRect, magnification: Double, imageSize: CGSize, gap: CGFloat) -> CGRect {
        let source = source.standardized
        let longest = max(source.width, source.height, 1)
        let limit = 0.6 * max(imageSize.width, imageSize.height) / longest
        let m = CGFloat(max(min(AnnotationGeometry.clampedMagnification(magnification), Double(limit)),
                            AnnotationGeometry.magnificationRange.lowerBound))
        let size = CGSize(width: source.width * m, height: source.height * m)
        let image = CGRect(origin: .zero, size: imageSize)
        func centredY(_ x: CGFloat) -> CGRect {
            let y = min(max(source.midY - size.height / 2, 0), max(imageSize.height - size.height, 0))
            return CGRect(x: x, y: y, width: size.width, height: size.height)
        }
        func centredX(_ y: CGFloat) -> CGRect {
            let x = min(max(source.midX - size.width / 2, 0), max(imageSize.width - size.width, 0))
            return CGRect(x: x, y: y, width: size.width, height: size.height)
        }
        let candidates = [centredY(source.maxX + gap), centredY(source.minX - gap - size.width),
                          centredX(source.maxY + gap), centredX(source.minY - gap - size.height)]
        if let fit = candidates.first(where: { image.contains($0) }) { return fit }
        let outside = centredY(max(source.maxX, imageSize.width) + gap)
        return outside.height <= imageSize.height ? outside : outside.offsetBy(dx: 0, dy: source.midY - outside.midY)
    }

    /// Adds a magnifier of `source` (clamped to the image) as one undo step, selects it and returns to Select.
    @discardableResult
    func addMagnifier(source: CGRect) -> Annotation? {
        let source = source.standardized.intersection(CGRect(origin: .zero, size: image.pixelSize))
        guard !source.isNull, source.width >= 1, source.height >= 1 else { return nil }
        let inset = Self.magnifierInset(for: source, magnification: magnification, imageSize: image.pixelSize,
                                        gap: 24 * pixelScale)
        let a = makeAnnotation(.magnify(Magnifier(source: source, inset: inset, shape: magnifierShape,
                                                  showsSourceOutline: magnifierShowsSourceOutline,
                                                  showsConnector: magnifierShowsConnector)))
        setAnnotations(annotations + [a], actionName: "Add Zoom")
        selection = [a.id]
        tool = .select
        return a
    }

    private func updateSelectedMagnifiers(actionName: String, coalesceKey: String? = nil, _ change: (inout Magnifier) -> Void) {
        var updated = annotations
        for i in updated.indices where selection.contains(updated[i].id) {
            guard case .magnify(var m) = updated[i].kind else { continue }
            change(&m)
            updated[i].kind = .magnify(m)
        }
        guard updated != annotations else { return }
        if let coalesceKey, styleCoalesceKey == coalesceKey, Date().timeIntervalSince(styleEditDate) < 1 {
            annotations = updated
        } else {
            setAnnotations(updated, actionName: actionName)
        }
        styleCoalesceKey = coalesceKey
        styleEditDate = Date()
    }

    func setMagnifierShape(_ shape: MagnifierShape) {
        magnifierShape = shape
        updateSelectedMagnifiers(actionName: "Change Zoom Shape") { $0.shape = shape }
    }

    /// Resizes the inset of each selected magnifier about its centre; slider drags coalesce into one undo step.
    func setMagnification(_ value: Double) {
        let m = AnnotationGeometry.clampedMagnification(value)
        magnification = m
        updateSelectedMagnifiers(actionName: "Change Magnification", coalesceKey: "magnification") {
            $0.inset = AnnotationGeometry.inset($0.inset.standardized, resizedFor: $0.source.standardized, magnification: m)
        }
    }

    func setMagnifierShowsSourceOutline(_ shows: Bool) {
        magnifierShowsSourceOutline = shows
        updateSelectedMagnifiers(actionName: "Change Source Outline") { $0.showsSourceOutline = shows }
    }

    func setMagnifierShowsConnector(_ shows: Bool) {
        magnifierShowsConnector = shows
        updateSelectedMagnifiers(actionName: "Change Zoom Connector") { $0.showsConnector = shows }
    }

    // MARK: Tools

    func pressToolKey(_ tool: EditorTool) {
        if self.tool == tool {
            switch tool {
            case .text: textSize = textSize.next; defaultStyle.fontSize = textSize.rawValue * pixelScale
            case .arrow: arrowIsLine.toggle()
            case .shape: shapeVariant = shapeVariant.next
            case .zoom: magnifierShape = magnifierShape == .circle ? .rectangle : .circle
            default: break
            }
        } else {
            self.tool = tool
            if tool != .select { selection = [] }
        }
    }

    func variantDescription() -> String? {
        switch tool {
        case .text: return "\(Int(textSize.rawValue)) pt"
        case .arrow: return arrowIsLine ? "Line" : "Arrow"
        case .shape: return shapeVariant.rawValue.capitalized
        case .zoom: return magnifierShape.rawValue.capitalized
        case .redact: return currentRedactStyle.displayName
        default: return nil
        }
    }

    // MARK: Transform

    func rotate(clockwise: Bool) {
        settings.rotation = clockwise ? settings.rotation.rotatedClockwise : settings.rotation.rotatedCounterClockwise
    }

    // MARK: Presets

    func refreshPresets() { presets = presetStore.presets }

    func applyPreset(_ p: Preset) {
        var s = p.settings
        s.autoBalance = settings.autoBalance
        settings = s
    }

    func savePreset(named name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        presetStore.add(name: n, settings: settings)
        persistPresets()
    }

    func renamePreset(_ p: Preset, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        if preferences.defaultPresetName == p.name { preferences.defaultPresetName = n }
        presetStore.rename(id: p.id, to: n)
        persistPresets()
    }

    func deletePreset(_ p: Preset) {
        if preferences.defaultPresetName == p.name { preferences.defaultPresetName = nil }
        presetStore.delete(id: p.id)
        persistPresets()
    }

    func setDefaultPreset(_ p: Preset) {
        presetStore.setDefault(id: p.id)
        preferences.defaultPresetName = p.name
        persistPresets()
    }

    var defaultPresetID: UUID? { presetStore.defaultPresetID }

    private func persistPresets() {
        try? presetStore.save()
        refreshPresets()
    }

    // MARK: OCR / redaction

    func runAutoRedact(announce: Bool = true) async {
        guard !isRecording else {
            lastRedactSummary = "Automatic redaction is unavailable for recordings. Manual annotations stay fixed across the whole clip; review every frame before sharing."
            return
        }
        guard !isClosed else { return }
        redactionGeneration += 1
        let pass = redactionGeneration
        let source = image
        redactionAnalysis = .pending
        isBusy = true
        defer { if pass == redactionGeneration { isBusy = false } }
        preferences.autoRedactOptions = redactOptions
        let lines: [RecognizedLine]
        do {
            lines = try await recognizedLines(in: source)
        } catch {
            guard isCurrent(pass, reading: source) else { return }
            redactionAnalysis = .failed("Text recognition failed.")
            lastRedactSummary = redactionAnalysis.summary
            releaseRedactionHold()
            return
        }
        guard isCurrent(pass, reading: source) else { return }
        ocrLines = lines
        let options = AutoRedactOptions(detector: redactOptions, color: redactColor, backingScale: backingScale)
        let outcome = AutoRedact.analyse(lines, options: options, imageSize: source.pixelSize)
        var made = outcome.annotations
        var z = nextZ()
        for i in made.indices { made[i].z = z; z += 1 }
        redactionAnalysis = outcome.analysis
        lastRedactSummary = outcome.analysis.summary

        var all = annotations.filter { !autoRedactIDs.contains($0.id) }
        all.append(contentsOf: made)
        autoRedactIDs = Set(made.map(\.id))
        setAnnotations(all, actionName: "Auto-Redact")
        releaseRedactionHold()
        if announce, made.isEmpty { NSSound.beep() }
    }

    /// True while `pass` is still the latest automatic redaction and this editor still shows `source`; a result for
    /// anything else must not be applied.
    private func isCurrent(_ pass: Int, reading source: CGImage) -> Bool {
        pass == redactionGeneration && !isClosed && image === source
    }

    /// The text of `source`, read once: asking again for the same pixels returns what was read.
    private func recognizedLines(in source: CGImage) async throws -> [RecognizedLine] {
        if let held = recognition, held.image === source { return held.lines }
        let lines = try await recognizeText(source)
        recognition = (source, lines)
        return lines
    }

    func detectText() async {
        isBusy = true
        defer { isBusy = false }
        ocrLines = (try? await recognizedLines(in: image)) ?? []
        statusMessage = ocrLines.isEmpty ? "No text detected." : "Detected \(ocrLines.count) lines."
    }

    func copyText(_ text: String? = nil) {
        let string = text ?? ocrLines.map(\.text).joined(separator: "\n")
        guard !string.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        statusMessage = "Text copied."
    }
}
