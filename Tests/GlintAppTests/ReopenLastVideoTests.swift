import AppKit
import AVFoundation
import GlintCapture
@testable import GlintCore
@testable import GlintEditor
import Testing
@testable import Glint

// MARK: - Test doubles

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    var snapshot: Value { lock.withLock { value } }

    func withValue<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}

/// The clock Output retention sees, moved by hand.
private final class StepClock: @unchecked Sendable {
    private let date = Box(Date(timeIntervalSince1970: 1_790_000_000))

    var now: Date { date.snapshot }

    func advance(days: Double) {
        date.withValue { $0 = $0.addingTimeInterval(days * 86_400) }
    }
}

private struct TrashRefused: LocalizedError {
    var errorDescription: String? { "Trash refused" }
}

private struct NotInTheTrash: Error {}

/// Stands in for the Trash: moves files into a fixture folder, or refuses on request. The real Trash is never touched.
private final class FakeTrash: @unchecked Sendable {
    private struct State {
        var refused: Set<String> = []
        var moved: [URL] = []
    }

    private let folder: URL
    private let state = Box(State())

    init(folder: URL) { self.folder = folder }

    var trashed: [URL] { state.snapshot.moved }
    func refuse(_ name: String) { state.withValue { _ = $0.refused.insert(name) } }
    func allow(_ name: String) { state.withValue { _ = $0.refused.remove(name) } }

    func move(_ url: URL) throws {
        let (refused, count) = state.withValue { ($0.refused.contains(url.lastPathComponent), $0.moved.count) }
        if refused { throw TrashRefused() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("\(count)-\(url.lastPathComponent)"))
        state.withValue { $0.moved.append(url) }
    }

    /// Puts back what was moved here from `original`, as Finder's Put Back does: the same file, renamed back.
    func putBack(_ original: URL) throws {
        guard let count = state.snapshot.moved.lastIndex(of: original) else { throw NotInTheTrash() }
        try FileManager.default.moveItem(at: folder.appendingPathComponent("\(count)-\(original.lastPathComponent)"), to: original)
    }
}

/// A recording session that never touches the screen: it ends when the test says so.
@MainActor
private final class StubSession: RecordingSessioning {
    var onPhaseChanged: ((RecordingPhase) -> Void)?
    var stopReason: RecordingStopReason?
    private(set) var isRunning = false
    private var continuation: CheckedContinuation<RecordedVideo, Error>?

    func run() async throws -> RecordedVideo {
        try await withCheckedThrowingContinuation {
            continuation = $0
            isRunning = true
        }
    }

    func finish(_ video: RecordedVideo) {
        continuation?.resume(returning: video)
        continuation = nil
    }

    func stop() {}

    func cancel() {
        continuation?.resume(throwing: CaptureError.cancelled)
        continuation = nil
    }

    func waitUntilRunning() async {
        while !isRunning { await Task.yield() }
    }
}

/// Holds a lock every kept-file index is guarded by (the kept recordings' by default), so a copy that is already staged
/// waits at a known point.
@MainActor
private final class IndexLockHold {
    private let lock: NSRecursiveLock
    private var isHeld = false

    init(_ lock: NSRecursiveLock = RecordingRetention.lock) { self.lock = lock }

    func acquire() {
        guard !isHeld else { return }
        lock.lock()
        isHeld = true
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        lock.unlock()
    }
}

/// A tiny real MP4, so a kept recording can be measured, copied and opened like a real one.
private enum SyntheticClip {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func write(to url: URL, frames: Int = 5, fps: Int32 = 10, size: CGSize = CGSize(width: 160, height: 90)) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let width = Int(size.width), height = Int(size.height)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw Failure(description: "startWriting: \(String(describing: writer.error))") }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw Failure(description: "no pixel buffer pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw Failure(description: "no pixel buffer") }
            fill(buffer, step: index)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: fps)) else {
                throw Failure(description: "append failed: \(String(describing: writer.error))")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(description: "finish: \(String(describing: writer.error))") }
    }

    private static func fill(_ buffer: CVPixelBuffer, step: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * stride + x * 4
                p[0] = 80
                p[1] = UInt8((step * 40) % 256)
                p[2] = UInt8((x * 255) / max(width - 1, 1))
                p[3] = 255
            }
        }
    }
}

@MainActor
private func eventually(timeout: Duration = .seconds(120), _ condition: @MainActor () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func samePath(_ a: URL, _ b: URL) -> Bool {
    a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
}

private let samplePresentation = PresentationCapture(
    pointer: PointerTrack(samples: [PointerSample(time: 0, position: CGPoint(x: 10, y: 20)),
                                    PointerSample(time: 0.25, position: CGPoint(x: 100, y: 50))]),
    clicks: [ClickEvent(time: 0.2, position: CGPoint(x: 40, y: 30), button: .right)],
    pointerIsBaked: false, pointerScale: 2)

// MARK: - Fixture

/// A recording coordinator (and, for the independence checks, a capture pipeline) over its own preferences, Output
/// folder, clock and fake Trash, all under `.build/TestFixtures`. Nothing here records the screen or opens a window.
@MainActor
private final class VideoFixture {
    let suite = "glint.reopenvideo.tests.\(UUID().uuidString)"
    let directory: URL
    let preferences: AppPreferences
    let presets: PresetStore
    let clock = StepClock()
    let trash: FakeTrash
    let activeFiles = OutputActiveFiles()
    var sessions: [StubSession] = []
    var presented: [RecordedVideo] = []
    var notifications: [(title: String, body: String)] = []
    var failures: [(title: String, body: String)] = []
    /// Where each copy of a finished recording was staged, as the copy reached the point of waiting for the index.
    let stagedCopies = Box<[URL]>([])
    /// Runs when an editor is asked to open, before it is listed in `presented`.
    var onPresent: ((RecordedVideo) -> Void)?
    lazy var retention = makeRetention()
    lazy var coordinator = makeCoordinator()
    lazy var pipeline = makePipeline()

    var historyDirectory: URL { directory.appendingPathComponent("History", isDirectory: true) }
    var outputDirectory: URL { historyDirectory.appendingPathComponent("Output", isDirectory: true) }
    var workingDirectory: URL { directory.appendingPathComponent("Working", isDirectory: true) }
    var stagedFolders: [URL] { stagedCopies.snapshot.map { $0.deletingLastPathComponent() } }

    /// Recording is kept only when `keepRecordings` asks for it; otherwise the preference keeps its default.
    init(keepRecordings: Bool = true) throws {
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/TestFixtures/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        trash = FakeTrash(folder: directory.appendingPathComponent("Trash"))
        let defaults = try #require(UserDefaults(suiteName: suite))
        preferences = AppPreferences(defaults: defaults)
        preferences.saveDirectory = directory.appendingPathComponent("Manual")
        preferences.historyDirectory = directory.appendingPathComponent("History")
        preferences.saveHistory = true
        preferences.openEditorAfterCapture = false
        preferences.autoBalance = false
        preferences.autoRedact = false
        preferences.saveRaw = false
        preferences.saveOutput = false
        preferences.copyToClipboardAfterCapture = false
        preferences.exportFormat = .plainPNG
        preferences.exportScale = .original
        if keepRecordings { preferences.keepRecordings = true }
        defaults.set(false, forKey: ShellKey.quickAccess)
        presets = PresetStore(url: directory.appendingPathComponent("presets.json"))
        let preset = presets.add(name: "Test", settings: RenderSettings(
            padding: 0, cornerRadius: 0, shadow: .none, background: .transparent
        ))
        presets.setDefault(id: preset.id)
    }

    private func makeRetention() -> RecordingRetention {
        let retention = RecordingRetention(preferences: preferences, now: { [clock] in clock.now },
                                           moveToTrash: { [trash] in try trash.move($0) }, activeFiles: activeFiles,
                                           workingDirectory: workingDirectory)
        retention.afterStaging = { [stagedCopies] url in stagedCopies.withValue { $0.append(url) } }
        return retention
    }

    private func makeCoordinator() -> RecordingCoordinator {
        var services = RecordingCoordinator.Services()
        services.makeSession = { [self] _ in
            let session = StubSession()
            sessions.append(session)
            return session
        }
        services.presentEditor = { [self] video, _ in
            onPresent?(video)
            presented.append(video)
            return NSObject()
        }
        services.notify = { [self] in notifications.append(($0, $1)) }
        services.fail = { [self] in failures.append(($0, $1)) }
        services.showPermissions = {}
        services.beep = {}
        services.retention = retention
        return RecordingCoordinator(services: services, snapToEdges: { false }, isCaptureBusy: { false })
    }

    private func makePipeline() -> CapturePipeline {
        var services = CapturePipeline.Services()
        services.copy = { _, _, _ in true }
        services.notify = { _, _, _ in }
        services.fail = { _, _, _ in }
        services.requestRetry = { _, _ in false }
        services.addRecent = { _ in }
        services.removeRecent = { _ in }
        services.sound = {}
        services.presentEditor = { _ in }
        services.presentRecordingEditor = { _ in }
        services.retention = { [clock, trash, activeFiles] in
            OutputRetention(preferences: $0, now: { clock.now }, moveToTrash: { try trash.move($0) },
                            activeFiles: activeFiles)
        }
        return CapturePipeline(prefs: preferences, presetStore: presets, services: services)
    }

    func makeDelegate(menu: NSMenu = NSMenu()) -> AppDelegate {
        let delegate = AppDelegate(prefs: preferences, menu: menu)
        delegate.pipeline = pipeline
        delegate.recorder = coordinator
        return delegate
    }

    /// A real, playable clip in a temporary folder, like the one a finished recording is.
    func makeVideo(presentation: PresentationCapture? = nil) async throws -> RecordedVideo {
        let folder = directory.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Glint Recording \(UUID().uuidString).mp4")
        try await SyntheticClip.write(to: url)
        let measured = try #require(try await RecordingRetention.measure(url))
        return RecordedVideo(url: url, duration: measured.duration, pixelSize: measured.pixelSize, presentation: presentation)
    }

    /// Ends a recording with `video`, without waiting for the copy into the Output folder.
    func finishRecording(_ video: RecordedVideo) async throws {
        coordinator.start()
        let session = try #require(sessions.last)
        await session.waitUntilRunning()
        session.finish(video)
        let handled = await eventually { !coordinator.isActive }
        #expect(handled, "The recording did not finish")
    }

    /// Waits until the copy into the Output folder (if any) is done and the menu cache has caught up.
    @discardableResult
    func settle() async -> RecordingCoordinator.KeepingOutcome {
        let outcome = await coordinator.waitForKeeping(timeout: .seconds(120))
        #expect(outcome != .timedOut, "Keeping the recording did not finish")
        await coordinator.refreshReopenAvailability()
        return outcome
    }

    func record(_ video: RecordedVideo) async throws {
        try await finishRecording(video)
        await settle()
    }

    /// Copies an image to the clipboard, the way a clipboard-only capture does, without waiting for it to be kept.
    func startCopyingImage() async {
        await pipeline.handle(image: solidImage(), scale: 2, source: "test", rawURL: nil, saveRaw: false,
                              clipboardOnly: true)
    }

    /// Copies an image to the clipboard, the way a clipboard-only capture does. It is kept when screenshots are.
    func copyImage() async {
        await startCopyingImage()
        let idle = await pipeline.waitForRetention(timeout: .seconds(120))
        #expect(idle, "Retention work did not finish")
        await pipeline.refreshReopenAvailability()
    }

    func keepImage() async {
        preferences.keepCopiedImages = true
        await copyImage()
    }

    private func solidImage(width: Int = 100, height: Int = 40) -> CGImage {
        guard let context = GlintBitmap.makeContext(width: width, height: height) else { fatalError("No bitmap context") }
        context.setFillColor(RGBAColor(r: 0.2, g: 0.6, b: 0.9).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { fatalError("No test image") }
        return image
    }

    /// Everything directly in the Output folder, hidden bookkeeping files included.
    func outputNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: outputDirectory.path)) ?? []).sorted()
    }

    func keptClips() -> [String] { outputNames().filter { $0.hasSuffix(".mp4") } }

    func workingCopies() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: workingDirectory.path)) ?? []).sorted()
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func cleanUp() {
        preferences.defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Tests

@Suite("Reopen last video and kept recordings")
@MainActor
struct ReopenLastVideoTests {
    // MARK: keeping

    @Test func recordingIsKeptBeforeTheEditorOpens() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let video = try await f.makeVideo()
        let keptWhenOpened = Box<RetainedRecording?>(nil)
        f.onPresent = { [retention = f.retention] _ in keptWhenOpened.withValue { $0 = retention.latest() } }
        try await f.record(video)

        let kept = try #require(keptWhenOpened.snapshot, "The copy was not in place when the editor opened")
        #expect(f.presented == [video] && f.exists(video.url))
        #expect(samePath(kept.url.deletingLastPathComponent(), f.outputDirectory) && kept.url.pathExtension == "mp4")
        #expect(kept.pixelSize == video.pixelSize && abs(kept.duration - video.duration) < 0.01)
        #expect(f.coordinator.canReopenLastVideo && !f.coordinator.isKeepingRecording)
        #expect(f.notifications.isEmpty && f.failures.isEmpty)
    }

    @Test func recordingsAreNotKeptUnlessTurnedOn() async throws {
        let f = try VideoFixture(keepRecordings: false); defer { f.cleanUp() }
        #expect(!f.preferences.keepRecordings)
        let video = try await f.makeVideo()
        try await f.finishRecording(video)
        // Nothing waits for a copy: the editor opens at once.
        #expect(f.presented == [video] && !f.coordinator.isKeepingRecording)
        await f.settle()
        #expect(f.outputNames().isEmpty && !f.coordinator.canReopenLastVideo)
        #expect(f.notifications.isEmpty && f.failures.isEmpty)
    }

    @Test func nothingIsKeptWhileHistoryIsOff() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        f.preferences.saveHistory = false
        let video = try await f.makeVideo()
        try await f.record(video)
        #expect(f.presented == [video] && f.outputNames().isEmpty)
        #expect(!f.coordinator.canReopenLastVideo && f.notifications.isEmpty && f.failures.isEmpty)
    }

    @Test func aRecordingThatCannotBeKeptStillOpensTheEditorAndSaysSo() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        // A file where the history folder should be, so the Output folder can't be created in it.
        try Data("x".utf8).write(to: f.historyDirectory)
        let video = try await f.makeVideo()
        try await f.record(video)

        #expect(f.presented == [video] && f.exists(video.url))
        #expect(f.notifications.map(\.title) == ["Recording not kept for reopening"])
        #expect(f.notifications.first?.body.hasSuffix("\nThe recording still opens in the editor.") == true)
        #expect(!f.coordinator.canReopenLastVideo && f.failures.isEmpty)
    }

    @Test func turningKeepingOffWhileTheCopyWaitsKeepsNothingAndStaysQuiet() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let video = try await f.makeVideo()
        let hold = IndexLockHold(); defer { hold.release() }
        hold.acquire()
        try await f.finishRecording(video)
        #expect(f.coordinator.isKeepingRecording && f.presented.isEmpty)
        let staged = await eventually { !f.stagedCopies.snapshot.isEmpty }
        #expect(staged, "The copy never reached the point of waiting for the Output folder's index")

        f.preferences.keepRecordings = false
        hold.release()
        await f.settle()

        #expect(f.presented == [video])
        // Neither the clip nor the folder its copy was staged in is left behind.
        #expect(f.outputNames().isEmpty && f.stagedFolders.count == 1 && f.stagedFolders.allSatisfy { !f.exists($0) })
        #expect(!f.coordinator.canReopenLastVideo && f.notifications.isEmpty && f.failures.isEmpty)
    }

    @Test func recordingsKeptEarlierStayReopenableAfterKeepingIsTurnedOff() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        try await f.record(try await f.makeVideo())
        let kept = try #require(f.retention.latest())

        f.preferences.keepRecordings = false
        try await f.record(try await f.makeVideo())
        #expect(f.keptClips() == [kept.url.lastPathComponent])
        #expect(f.retention.latest() == kept && f.coordinator.canReopenLastVideo)

        await f.coordinator.reopenLastVideo()
        #expect(f.presented.count == 3 && f.failures.isEmpty)

        // They still expire like any other kept recording.
        f.preferences.outputRetention = .sevenDays
        f.clock.advance(days: 8)
        await f.coordinator.runRetentionCleanup()
        #expect(f.trash.trashed.count == 1 && !f.exists(kept.url) && !f.coordinator.canReopenLastVideo)
    }

    // MARK: quitting

    @Test func quitWaitsForARecordingThatIsStillBeingKept() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let delegate = f.makeDelegate()
        delegate.terminationGrace = .seconds(300)
        let replies = Box<[Bool]>([])
        delegate.replyToTermination = { reply in replies.withValue { $0.append(reply) } }
        let video = try await f.makeVideo()
        let hold = IndexLockHold(); defer { hold.release() }
        hold.acquire()
        try await f.finishRecording(video)

        #expect(f.coordinator.isKeepingRecording)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        for _ in 0..<3 { await Task.yield() }
        #expect(replies.snapshot.isEmpty)
        hold.release()
        let replied = await eventually { replies.snapshot == [true] }
        #expect(replied)
        await f.settle()
        #expect(f.keptClips().count == 1 && f.coordinator.canReopenLastVideo)
    }

    @Test func quitIsCancelledAfterTheGraceTimeWithoutLosingTheRecording() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let delegate = f.makeDelegate()
        delegate.terminationGrace = .milliseconds(100)
        let replies = Box<[Bool]>([])
        delegate.replyToTermination = { reply in replies.withValue { $0.append(reply) } }
        let video = try await f.makeVideo()
        let hold = IndexLockHold(); defer { hold.release() }
        hold.acquire()
        try await f.finishRecording(video)

        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        let replied = await eventually { replies.snapshot == [false] }
        #expect(replied)
        #expect(f.coordinator.isKeepingRecording)
        #expect(f.notifications.last?.title == "Recording is still being saved")
        hold.release()
        await f.settle()
        #expect(replies.snapshot == [false])
        #expect(f.keptClips().count == 1 && f.coordinator.canReopenLastVideo)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    }

    /// What can stop a copy that quitting is waiting for.
    private enum KeepFailure: CaseIterable {
        case indexCannotBeWritten, keepingTurnedOff
    }

    @Test func quitIsHeldWhenTheRecordingCannotBeKeptWhileItWaits() async throws {
        for failure in KeepFailure.allCases {
            let f = try VideoFixture(); defer { f.cleanUp() }
            let delegate = f.makeDelegate()
            delegate.terminationGrace = .seconds(300)
            let replies = Box<[Bool]>([])
            delegate.replyToTermination = { reply in replies.withValue { $0.append(reply) } }
            let video = try await f.makeVideo()
            let hold = IndexLockHold(); defer { hold.release() }
            hold.acquire()
            try await f.finishRecording(video)
            let staged = await eventually { !f.stagedCopies.snapshot.isEmpty }
            #expect(staged, "\(failure)")
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)

            switch failure {
            case .indexCannotBeWritten:
                try FileManager.default.createDirectory(at: RecordingRetention.indexURL(in: f.outputDirectory),
                                                        withIntermediateDirectories: true)
            case .keepingTurnedOff:
                f.preferences.keepRecordings = false
            }
            hold.release()

            // The editor that opens for the recording is the one place it exists: quitting would lose it, so Glint
            // stays open and says why.
            let held = await eventually { replies.snapshot == [false] }
            #expect(held, "\(failure)")
            #expect(f.failures.map(\.title) == ["Your recording was not kept"], "\(failure)")
            #expect(f.presented == [video] && f.exists(video.url), "\(failure)")
            #expect(f.keptClips().isEmpty && !f.coordinator.canReopenLastVideo, "\(failure)")
            #expect(f.stagedFolders.count == 1 && f.stagedFolders.allSatisfy { !f.exists($0) }, "\(failure)")
            let reported = failure == .indexCannotBeWritten ? ["Recording not kept for reopening"] : []
            #expect(f.notifications.map(\.title) == reported, "\(failure)")
            // Asked again, once the user has been told, it quits.
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow, "\(failure)")
        }
    }

    @Test func aCopyThatFailsBeforeAnyoneWaitsForItStillCountsAgainstTheQuit() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let video = try await f.makeVideo()
        let hold = IndexLockHold(); defer { hold.release() }
        hold.acquire()
        try await f.finishRecording(video)
        let staged = await eventually { !f.stagedCopies.snapshot.isEmpty }
        #expect(staged)

        // Quitting is asked for while the copy waits; then the copy fails before the wait for it has even begun.
        let asked = f.coordinator.unkeptRecordings
        try FileManager.default.createDirectory(at: RecordingRetention.indexURL(in: f.outputDirectory),
                                                withIntermediateDirectories: true)
        hold.release()
        let failed = await eventually { !f.coordinator.isKeepingRecording }
        #expect(failed && f.coordinator.unkeptRecordings == asked + 1)

        #expect(await f.coordinator.waitForKeeping(timeout: .seconds(1), since: asked) == .notKept)
        // A wait that is only asked for now has no way to know about it.
        #expect(await f.coordinator.waitForKeeping(timeout: .seconds(1)) == .kept)
    }

    @Test func quitIsHeldWhenARecordingFailsWhileTheQuitWaitsForScreenshots() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let delegate = f.makeDelegate()
        delegate.terminationGrace = .seconds(300)
        let replies = Box<[Bool]>([])
        delegate.replyToTermination = { reply in replies.withValue { $0.append(reply) } }
        f.preferences.keepCopiedImages = true
        let screenshotHold = IndexLockHold(OutputRetention.lock); defer { screenshotHold.release() }
        let recordingHold = IndexLockHold(); defer { recordingHold.release() }
        screenshotHold.acquire()
        recordingHold.acquire()
        await f.startCopyingImage()
        try await f.finishRecording(try await f.makeVideo())
        let staged = await eventually { !f.stagedCopies.snapshot.isEmpty }
        #expect(staged && f.pipeline.isKeepingScreenshots && f.coordinator.isKeepingRecording)

        // Quitting waits for the screenshot first. While it does, the recording's copy fails, so by the time the quit
        // starts waiting for the recording there is nothing left to wait for: it still has to count.
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try FileManager.default.createDirectory(at: RecordingRetention.indexURL(in: f.outputDirectory),
                                                withIntermediateDirectories: true)
        recordingHold.release()
        let failed = await eventually { !f.coordinator.isKeepingRecording }
        #expect(failed && replies.snapshot.isEmpty)
        screenshotHold.release()

        let held = await eventually { replies.snapshot == [false] }
        #expect(held)
        #expect(f.failures.map(\.title) == ["Your recording was not kept"])
        #expect(f.presented.count == 1 && f.keptClips().isEmpty)
    }

    // MARK: reopening

    @Test func reopeningOpensAPrivateCopyAndLeavesTheKeptRecordingAlone() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let video = try await f.makeVideo(presentation: samplePresentation)
        try await f.record(video)
        let kept = try #require(f.retention.latest())
        let keptBytes = try Data(contentsOf: kept.url)

        await f.coordinator.reopenLastVideo()

        #expect(f.presented.count == 2 && f.failures.isEmpty && f.notifications.isEmpty)
        let reopened = try #require(f.presented.last)
        #expect(reopened.url != kept.url && samePath(reopened.url.deletingLastPathComponent(), f.workingDirectory))
        #expect(reopened.deletesFileOnClose && reopened.presentation == samplePresentation)
        #expect(reopened.pixelSize == video.pixelSize && abs(reopened.duration - video.duration) < 0.1)
        #expect(try Data(contentsOf: reopened.url) == keptBytes)
        #expect(try Data(contentsOf: kept.url) == keptBytes && f.retention.latest() == kept)
        #expect(f.coordinator.canReopenLastVideo)
    }

    @Test func reopeningWithNothingKeptSaysSo() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        await f.coordinator.reopenLastVideo()
        #expect(f.presented.isEmpty && f.failures.isEmpty)
        #expect(f.notifications.map(\.title) == ["No recording to reopen"])
        #expect(f.workingCopies().isEmpty)
    }

    @Test func aKeptFileThatIsNoLongerAVideoIsReportedAndLeftInPlace() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        try await f.record(try await f.makeVideo())
        let kept = try #require(f.retention.latest())
        let junk = Data("not a video".utf8)
        try junk.write(to: kept.url)

        await f.coordinator.reopenLastVideo()

        #expect(f.presented.count == 1)
        #expect(f.failures.map(\.title) == ["Cannot reopen recording"])
        #expect(f.failures.first?.body.contains(kept.url.lastPathComponent) == true)
        #expect(try Data(contentsOf: kept.url) == junk)
        #expect(f.workingCopies().isEmpty && f.notifications.isEmpty)
        #expect(!f.coordinator.canReopenLastVideo && f.retention.latest() == nil)
    }

    @Test func onlyOneReopenRunsAtATime() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        try await f.record(try await f.makeVideo())
        let hold = IndexLockHold(); defer { hold.release() }
        hold.acquire()
        let first = Task { await f.coordinator.reopenLastVideo() }
        let second = Task { await f.coordinator.reopenLastVideo() }
        // Both have started by now: the first is waiting for the index and the second has to give up at once.
        for _ in 0..<10 { await Task.yield() }
        hold.release()
        await first.value
        await second.value

        #expect(f.presented.count == 2 && f.workingCopies().count == 1)
        #expect(f.failures.isEmpty && f.notifications.isEmpty)
    }

    @Test func closingAReopenedRecordingRemovesOnlyItsPrivateCopy() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        try await f.record(try await f.makeVideo())
        let kept = try #require(f.retention.latest())
        await f.coordinator.reopenLastVideo()
        let reopened = try #require(f.presented.last)
        #expect(f.exists(reopened.url))

        let controller = RecordingEditorWindowController(recording: reopened, preferences: f.preferences,
                                                         presetStore: f.presets)
        let closed = Box(false)
        controller.onClose = { closed.withValue { $0 = true } }
        controller.window?.close()

        #expect(await eventually { closed.snapshot })
        #expect(!f.exists(reopened.url) && f.workingCopies().isEmpty)
        #expect(f.exists(kept.url) && f.retention.latest() == kept)
    }

    // MARK: expiring

    @Test func recordingsThatCannotBeRemovedAreReportedOncePerChange() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        f.preferences.outputRetention = .sevenDays
        try await f.record(try await f.makeVideo())
        let name = try #require(f.retention.latest()).url.lastPathComponent
        f.trash.refuse(name)
        f.clock.advance(days: 8)

        await f.coordinator.runRetentionCleanup()
        #expect(f.notifications.map(\.title) == ["Old recordings could not be removed"])
        #expect(f.notifications.first?.body.contains(name) == true)
        #expect(f.coordinator.canReopenLastVideo && f.trash.trashed.isEmpty)

        await f.coordinator.runRetentionCleanup()
        #expect(f.notifications.count == 1)

        f.trash.allow(name)
        await f.coordinator.runRetentionCleanup()
        #expect(f.notifications.count == 1 && f.trash.trashed.count == 1 && !f.coordinator.canReopenLastVideo)
    }

    @Test func outputCleanupExpiresScreenshotsAndRecordingsTogether() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        f.preferences.outputRetention = .sevenDays
        await f.keepImage()
        try await f.record(try await f.makeVideo())
        let image = try #require(f.pipeline.retention.latest()).url
        let recording = try #require(f.retention.latest()).url
        #expect(f.pipeline.canReopenLastImage && f.coordinator.canReopenLastVideo)

        f.clock.advance(days: 8)
        await f.makeDelegate().runOutputCleanup()

        #expect(!f.exists(image) && !f.exists(recording) && f.trash.trashed.count == 2)
        #expect(!f.pipeline.canReopenLastImage && !f.coordinator.canReopenLastVideo)
    }

    @Test func aRecordingPutBackFromTheTrashCanBeReopenedAgainWithItsPointerData() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        f.preferences.outputRetention = .sevenDays
        try await f.record(try await f.makeVideo(presentation: samplePresentation))
        let kept = try #require(f.retention.latest())
        let keptBytes = try Data(contentsOf: kept.url)
        let pointerName = "\((kept.url.lastPathComponent as NSString).deletingPathExtension) pointer data.json"
        let pointerData = f.outputDirectory.appendingPathComponent(pointerName)

        f.clock.advance(days: 8)
        await f.coordinator.runRetentionCleanup()
        #expect(f.trash.trashed.map(\.lastPathComponent) == [kept.url.lastPathComponent, pointerName])
        #expect(!f.coordinator.canReopenLastVideo && f.keptClips().isEmpty)

        // Put Back returns both files. Opening the menu asks again whether there is a recording to reopen.
        try f.trash.putBack(kept.url)
        try f.trash.putBack(pointerData)
        await f.coordinator.refreshReopenAvailability()
        #expect(f.coordinator.canReopenLastVideo)

        let editors = f.presented.count
        await f.coordinator.reopenLastVideo()
        #expect(f.presented.count == editors + 1 && f.failures.isEmpty && f.notifications.isEmpty)
        let reopened = try #require(f.presented.last)
        #expect(reopened.presentation == samplePresentation && reopened.deletesFileOnClose)
        #expect(try Data(contentsOf: reopened.url) == keptBytes && Data(contentsOf: kept.url) == keptBytes)
    }

    @Test func appServicesKeepRecordingsUnderTheAppPreferences() throws {
        let f = try VideoFixture(keepRecordings: false); defer { f.cleanUp() }
        let services = RecordingCoordinator.Services(preferences: f.preferences, presetStore: f.presets)
        let retention = try #require(services.retention)
        #expect(!retention.retainsRecordings)
        f.preferences.keepRecordings = true
        #expect(retention.retainsRecordings)
        f.preferences.saveHistory = false
        #expect(!retention.retainsRecordings)
    }

    // MARK: menus

    @Test func statusMenuListsReopenLastVideoRightAfterReopenLastImage() throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let menu = NSMenu()
        let delegate = f.makeDelegate(menu: menu)
        delegate.menuNeedsUpdate(menu)
        let image = menu.indexOfItem(withTitle: "Reopen Last Image")
        let video = try #require(menu.item(withTitle: "Reopen Last Video"))
        #expect(image > 0 && menu.index(of: video) == image + 1)
        #expect(menu.item(at: image + 2)?.title == "Show Output Folder")
        #expect(video.target === delegate && video.action != nil && video.keyEquivalent.isEmpty)
    }

    @Test func reopenVideoMenuItemIsEnabledOnlyWhileARecordingIsKept() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let menu = NSMenu(), file = NSMenu(title: "File")
        let delegate = f.makeDelegate(menu: menu)
        delegate.populateFileMenu(file)
        delegate.menuNeedsUpdate(menu)
        menu.update()
        file.update()
        let statusItem = try #require(menu.item(withTitle: "Reopen Last Video"))
        let fileItem = try #require(file.item(withTitle: "Reopen Last Video"))
        #expect(!delegate.validateMenuItem(statusItem) && !statusItem.isEnabled && !fileItem.isEnabled)

        try await f.record(try await f.makeVideo())
        #expect(await eventually { statusItem.isEnabled && fileItem.isEnabled })
        #expect(delegate.validateMenuItem(statusItem))

        f.preferences.outputRetention = .oneDay
        f.clock.advance(days: 2)
        await delegate.runOutputCleanup()
        #expect(!delegate.validateMenuItem(statusItem) && !statusItem.isEnabled && !fileItem.isEnabled)
    }

    @Test func preferenceChangesRefreshTheVideoMenuItems() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        try await f.record(try await f.makeVideo())
        let menu = NSMenu(), file = NSMenu(title: "File")
        let delegate = f.makeDelegate(menu: menu)
        delegate.cleanupScheduler = OutputCleanupScheduler(schedule: { _, _ in {} }) {}
        delegate.populateFileMenu(file)
        delegate.menuNeedsUpdate(menu)
        delegate.startOutputCleanup()
        defer { delegate.stopOutputCleanup() }
        let statusItem = try #require(menu.item(withTitle: "Reopen Last Video"))
        let fileItem = try #require(file.item(withTitle: "Reopen Last Video"))
        #expect(await eventually { statusItem.isEnabled && fileItem.isEnabled })

        f.preferences.saveHistory = false
        NotificationCenter.default.post(name: .glintPreferencesChanged, object: nil)
        #expect(await eventually { !statusItem.isEnabled && !fileItem.isEnabled })
        f.preferences.saveHistory = true
        NotificationCenter.default.post(name: .glintPreferencesChanged, object: nil)
        #expect(await eventually { statusItem.isEnabled && fileItem.isEnabled })
    }

    @Test func choosingReopenLastVideoOpensTheEditor() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        let menu = NSMenu()
        let delegate = f.makeDelegate(menu: menu)
        try await f.record(try await f.makeVideo())
        delegate.menuNeedsUpdate(menu)
        let item = try #require(menu.item(withTitle: "Reopen Last Video"))
        _ = delegate.perform(item.action)
        #expect(await eventually { f.presented.count == 2 })
        #expect(f.presented.last?.deletesFileOnClose == true && f.presented.last?.url != f.presented.first?.url)
    }

    @Test func keepingScreenshotsDoesNotKeepRecordings() async throws {
        let f = try VideoFixture(keepRecordings: false); defer { f.cleanUp() }
        await f.keepImage()
        try await f.record(try await f.makeVideo())

        let menu = NSMenu()
        let delegate = f.makeDelegate(menu: menu)
        delegate.menuNeedsUpdate(menu)
        let image = try #require(menu.item(withTitle: "Reopen Last Image"))
        let video = try #require(menu.item(withTitle: "Reopen Last Video"))
        #expect(delegate.validateMenuItem(image) && !delegate.validateMenuItem(video))
        #expect(f.keptClips().isEmpty && f.retention.latest() == nil)
    }

    @Test func keepingRecordingsDoesNotKeepScreenshots() async throws {
        let f = try VideoFixture(); defer { f.cleanUp() }
        #expect(!f.preferences.keepCopiedImages)
        await f.copyImage()
        try await f.record(try await f.makeVideo())

        let menu = NSMenu()
        let delegate = f.makeDelegate(menu: menu)
        delegate.menuNeedsUpdate(menu)
        let image = try #require(menu.item(withTitle: "Reopen Last Image"))
        let video = try #require(menu.item(withTitle: "Reopen Last Video"))
        #expect(delegate.validateMenuItem(video) && !delegate.validateMenuItem(image))
        #expect(f.keptClips().count == 1 && f.outputNames().filter { $0.hasSuffix(".png") }.isEmpty)
    }
}
