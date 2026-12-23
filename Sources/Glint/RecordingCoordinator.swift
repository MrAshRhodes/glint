import AppKit
import Foundation
import GlintCapture
import GlintCore
import GlintEditor

/// The slice of `ScreenRecordingSession` the app shell drives; a protocol so tests never record the screen.
@MainActor
protocol RecordingSessioning: AnyObject {
    var onPhaseChanged: ((RecordingPhase) -> Void)? { get set }
    /// Why the recording ended; nil until it has.
    var stopReason: RecordingStopReason? { get }
    func run() async throws -> RecordedVideo
    func stop()
    func cancel()
}

extension ScreenRecordingSession: RecordingSessioning {}

/// Menu/hotkey entry point for screen recording: select a region, record, then open the recording editor.
@MainActor
final class RecordingCoordinator {
    struct Services {
        var makeSession: @MainActor (_ snapToEdges: Bool) -> any RecordingSessioning = {
            ScreenRecordingSession(snapToEdges: $0, showsCursor: true)
        }
        /// Opens the editor for a finished recording. The returned object is kept alive until `onClose` fires.
        var presentEditor: @MainActor (RecordedVideo, @escaping @MainActor () -> Void) -> AnyObject = { video, onClose in
            Services.openEditor(video, preferences: AppPreferences(), presetStore: PresetStore(), onClose: onClose)
        }
        var notify: @MainActor (String, String) -> Void = { Notifier.post(title: $0, body: $1) }
        /// A failure the user must not miss, even with notifications off: see `FailureFeedback`.
        var fail: @MainActor (String, String) -> Void = { Notifier.postFailure(title: $0, body: $1) }
        var showPermissions: @MainActor () -> Void = { PermissionsWindow.shared.show() }
        var beep: @MainActor () -> Void = { NSSound.beep() }
        /// Keeps finished recordings for Reopen Last Video and expires them. Nil keeps nothing, so a coordinator built
        /// without it behaves exactly as it did before recordings could be reopened.
        var retention: RecordingRetention?

        @MainActor
        static func openEditor(_ video: RecordedVideo, preferences: AppPreferences, presetStore: PresetStore,
                               onClose: @escaping @MainActor () -> Void) -> AnyObject {
            let controller = RecordingEditorWindowController(recording: video, preferences: preferences,
                                                             presetStore: presetStore)
            controller.onClose = { MainActor.assumeIsolated { onClose() } }
            controller.onProjectSaved = { RecentFiles.add($0) }
            controller.onProjectSaveFailed = { url, error in
                Notifier.post(title: "Project not saved", body: "\(url.lastPathComponent): \(error.localizedDescription)")
            }
            NSApp.activate(ignoringOtherApps: true)
            controller.showEditor()
            return controller
        }
    }

    private let services: Services
    private var retention: RecordingRetention? { services.retention }
    private let snapToEdges: () -> Bool
    private let isCaptureBusy: () -> Bool
    private var session: (any RecordingSessioning)?
    private var editors: [ObjectIdentifier: AnyObject] = [:]
    private(set) var phase: RecordingPhase = .idle
    /// Copies of finished recordings into the Output folder, one at a time and in order.
    private let keepQueue = RetentionQueue(priority: .userInitiated)
    /// Recordings that finished but were not kept since launch: the copy failed, or keeping was turned off while it
    /// waited. Only the editor that opened for such a recording holds it.
    private(set) var unkeptRecordings = 0
    private var reportedCleanupFailures: Set<String> = []
    private var availabilityRequest = UUID()
    private var isReopening = false
    /// Whether a kept recording can be reopened. A cache: asking the disk happens off the main thread.
    private(set) var canReopenLastVideo = false
    /// Called when `canReopenLastVideo` changes, so menus that are already open follow it.
    var onReopenAvailabilityChanged: ((Bool) -> Void)?

    /// Mirrors the phase into the menu bar title (nil clears it).
    var onStatusTitle: ((String?) -> Void)?

    init(services: Services = Services(), snapToEdges: @escaping () -> Bool, isCaptureBusy: @escaping () -> Bool) {
        self.services = services
        self.snapToEdges = snapToEdges
        self.isCaptureBusy = isCaptureBusy
    }

    /// True from the moment a recording is requested until its editor opens or it is cancelled.
    var isActive: Bool { session != nil }

    /// True once frames may already be written, so quitting would lose footage.
    var isCapturing: Bool {
        switch phase {
        case .recording, .finishing: return true
        case .idle, .selecting, .ready, .countdown: return false
        }
    }

    var openEditorCount: Int { editors.count }

    static var timeLimitMessage: String {
        let minutes = Int(ScreenRecordingSession.maximumDuration / 60)
        return "Recording stopped at the \(minutes)-minute limit. Your clip is open in the editor."
    }

    static func statusTitle(for phase: RecordingPhase) -> String? {
        switch phase {
        case .idle, .selecting, .ready: return nil
        case .countdown(let remaining): return remaining > 0 ? " \(remaining)" : nil
        case .recording: return " ● REC"
        case .finishing: return " …"
        }
    }

    /// Hotkey and menu behaviour: start when idle, otherwise stop (while recording) or cancel (before recording).
    func toggle() {
        if let session {
            switch phase {
            case .recording: session.stop()
            case .finishing: services.beep()
            case .idle, .selecting, .ready, .countdown: session.cancel()
            }
        } else {
            start()
        }
    }

    func start() {
        guard session == nil else { return }
        guard !isCaptureBusy() else {
            services.beep()
            return
        }
        let session = services.makeSession(snapToEdges())
        self.session = session
        session.onPhaseChanged = { [weak self] phase in self?.apply(phase) }
        Task { @MainActor in
            do {
                let video = try await session.run()
                let reason = session.stopReason
                finish(session)
                if reason == .timeLimit {
                    services.notify("Recording stopped", Self.timeLimitMessage)
                }
                keepThenPresent(video)
            } catch CaptureError.cancelled {
                finish(session)
            } catch CaptureError.permissionDenied {
                finish(session)
                services.showPermissions()
            } catch {
                finish(session)
                services.fail("Recording failed", error.localizedDescription)
            }
        }
    }

    /// Discards the current recording, if any (used when the app quits).
    func cancel() { session?.cancel() }

    private func apply(_ phase: RecordingPhase) {
        guard session != nil else { return }
        self.phase = phase
        onStatusTitle?(Self.statusTitle(for: phase))
    }

    private func finish(_ finished: any RecordingSessioning) {
        guard session === finished else { return }
        finished.onPhaseChanged = nil
        session = nil
        phase = .idle
        onStatusTitle?(nil)
    }

    private func present(_ video: RecordedVideo) {
        var token: AnyObject?
        var closed = false
        token = services.presentEditor(video) { [weak self] in
            closed = true
            guard let self, let token else { return }
            self.editors[ObjectIdentifier(token)] = nil
        }
        if let token, !closed { editors[ObjectIdentifier(token)] = token }
    }

    // MARK: kept recordings

    /// Opens the editor for a finished recording. When recordings are kept, the clip is copied to the Output folder first
    /// (off the main thread), before anything can edit or discard it. The editor opens either way, whatever happens
    /// to the copy.
    private func keepThenPresent(_ video: RecordedVideo) {
        guard let retention, retention.retainsRecordings else {
            present(video)
            return
        }
        keepQueue.enqueue({ Result { try retention.retain(video) } }, completion: { [weak self] result in
            guard let self else { return }
            finishKeeping(result)
            present(video)
        })
    }

    private func finishKeeping(_ result: Result<RetainedRecording, Error>) {
        defer { Task { await refreshReopenAvailability() } }
        guard case .failure(let error) = result else { return }
        unkeptRecordings += 1
        // Turned off while the copy waited: nothing to report.
        if let error = error as? RecordingRetentionError, error == .disabled { return }
        services.notify("Recording not kept for reopening",
                        "\(error.localizedDescription)\nThe recording still opens in the editor.")
    }

    /// True while a finished recording is still being copied to the Output folder.
    var isKeepingRecording: Bool { !keepQueue.isIdle }

    /// How waiting for the copies of finished recordings ended.
    enum KeepingOutcome: Equatable {
        /// Every copy finished and every recording was kept.
        case kept
        /// Every copy finished, but a recording was not kept. It exists only in the editor that opened for it.
        case notKept
        /// The time ran out before the copies finished.
        case timedOut
    }

    /// Waits for pending copies, and tells apart a queue that drained because the copies succeeded from one that drained
    /// because they failed. `unkept` is `unkeptRecordings` as it was when the wait was asked for; failures after that
    /// count, even those that happen before this starts to wait.
    func waitForKeeping(timeout: Duration? = nil, since unkept: Int? = nil) async -> KeepingOutcome {
        let before = unkept ?? unkeptRecordings
        guard await keepQueue.waitUntilIdle(timeout: timeout) else { return .timedOut }
        return unkeptRecordings > before ? .notKept : .kept
    }

    func notifyKeepingPreventedQuit() {
        services.notify("Recording is still being saved",
                        "Glint stayed open to finish keeping your recording. Please try quitting again when saving finishes.")
    }

    /// Quitting is held when a recording could not be kept while Glint waited for it: the editor that opened for it is the
    /// only place it exists, and quitting would lose it. It is a failure the user must not miss.
    func notifyUnkeptRecordingPreventedQuit() {
        services.fail("Your recording was not kept",
                      "Glint stayed open so the recording is not lost. It is open in the editor: save or export it, then quit again.")
    }

    /// Opens the newest kept recording in the editor, as it was recorded. The editor works on a private copy, so the
    /// kept original is never opened, changed or deleted. One that is missing or can't be read is reported.
    func reopenLastVideo() async {
        guard let retention, !isReopening else { return }
        isReopening = true
        defer { isReopening = false }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<RecordedVideo, Error> in
            do { return .success(try await retention.reopen()) } catch { return .failure(error) }
        }.value
        switch result {
        case .success(let video): present(video)
        case .failure(let error): reportReopenFailure(error)
        }
        await refreshReopenAvailability()
    }

    private func reportReopenFailure(_ error: Error) {
        if let error = error as? RecordingRetentionError, error == .nothingKept {
            services.notify("No recording to reopen", error.localizedDescription)
        } else {
            services.fail("Cannot reopen recording", error.localizedDescription)
        }
    }

    /// Refreshes the cached menu availability without waiting for the index or a Trash operation on the UI thread.
    @discardableResult
    func refreshReopenAvailability() async -> RetainedRecording? {
        guard let retention else { return nil }
        let request = UUID()
        availabilityRequest = request
        let recording = await Task.detached(priority: .utility) { retention.latest() }.value
        if availabilityRequest == request {
            canReopenLastVideo = recording != nil
            onReopenAvailabilityChanged?(canReopenLastVideo)
        }
        return recording
    }

    /// One cleanup pass: moves expired kept recordings to the Trash off the main thread and reports problems. Does
    /// nothing unless history is on and a retention period is set.
    func runRetentionCleanup() async {
        guard let retention, retention.cleansUp else {
            await refreshReopenAvailability()
            return
        }
        let report = await Task.detached(priority: .utility) { retention.cleanUp() }.value
        reportCleanupFailures(report.failures)
        await refreshReopenAvailability()
    }

    /// At most one notification per pass, and none while the same files keep failing.
    private func reportCleanupFailures(_ failures: [String]) {
        let current = Set(failures)
        guard !current.isEmpty else {
            reportedCleanupFailures = []
            return
        }
        guard current != reportedCleanupFailures else { return }
        reportedCleanupFailures = current
        let shown = failures.prefix(3).joined(separator: "\n")
        let more = failures.count > 3 ? "\n…and \(failures.count - 3) more." : ""
        services.notify("Old recordings could not be removed",
                        "\(shown)\(more)\nThey stay in the Output folder and Glint will try again later.")
    }
}

extension RecordingCoordinator.Services {
    /// Opens recordings in an editor that shares the app's preferences and presets, like the screenshot editor, and
    /// keeps them for reopening when the preferences ask for it.
    init(preferences: AppPreferences, presetStore: PresetStore) {
        self.init()
        retention = RecordingRetention(preferences: preferences)
        makeSession = { snapToEdges in
            ScreenRecordingSession(snapToEdges: snapToEdges, showsCursor: !preferences.recordingEditablePointer)
        }
        presentEditor = { video, onClose in
            Self.openEditor(video, preferences: preferences, presetStore: presetStore, onClose: onClose)
        }
    }
}
