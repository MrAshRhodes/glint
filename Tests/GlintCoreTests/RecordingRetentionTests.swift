import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import GlintCore

private struct TrashRefused: LocalizedError {
    var errorDescription: String? { "Trash refused" }
}

private enum FixtureError: Error { case unreadable(URL), notInTheTrash(URL) }

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&value) } }
}

/// A clock the tests move by hand.
private final class TestClock: @unchecked Sendable {
    private let date = Box(Date(timeIntervalSince1970: 1_790_000_000))
    var now: Date { date.withValue { $0 } }
    func advance(_ seconds: TimeInterval) { date.withValue { $0 = $0.addingTimeInterval(seconds) } }
}

/// Stands in for the Trash: moves files into a fixture folder, or refuses on request. Never touches the real Trash.
private final class FakeTrash: @unchecked Sendable {
    private struct State {
        var refused: Set<String> = []
        var moved: [URL] = []
    }

    private let folder: URL
    private let state = Box(State())

    init(folder: URL) { self.folder = folder }

    var trashed: [URL] { state.withValue { $0.moved } }
    func refuse(_ name: String) { state.withValue { _ = $0.refused.insert(name) } }
    func allow(_ name: String) { state.withValue { _ = $0.refused.remove(name) } }

    /// The bytes of the file that was moved here from a file called `name`.
    func contents(named name: String) -> Data? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.first { $0.hasSuffix("-\(name)") }.flatMap { try? Data(contentsOf: folder.appendingPathComponent($0)) }
    }

    private func stored(_ original: URL) throws -> URL {
        guard let count = state.withValue({ $0.moved.lastIndex(of: original) }) else { throw FixtureError.notInTheTrash(original) }
        return folder.appendingPathComponent("\(count)-\(original.lastPathComponent)")
    }

    /// Puts back what was moved here from `original`, as Finder's Put Back does: the very same file, renamed back to
    /// where it came from. Fails, like Put Back, when something is there already.
    func putBack(_ original: URL) throws {
        try FileManager.default.moveItem(at: try stored(original), to: original)
    }

    /// Restores a copy of it instead: the same bytes and modification time to the nanosecond, but a file of its own.
    func copyBack(_ original: URL) throws {
        let source = try stored(original)
        try FileManager.default.copyItem(at: source, to: original)
        var info = stat()
        guard lstat(source.path, &info) == 0 else { throw FixtureError.unreadable(source) }
        utimensat(AT_FDCWD, original.path, [info.st_atimespec, info.st_mtimespec], 0)
    }

    func move(_ url: URL) throws {
        let (isRefused, count) = state.withValue { ($0.refused.contains(url.lastPathComponent), $0.moved.count) }
        if isRefused { throw TrashRefused() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("\(count)-\(url.lastPathComponent)"))
        state.withValue { $0.moved.append(url) }
    }
}

/// Runs `body` on a thread of its own, so a busy dispatch pool can't keep it from starting.
private final class BackgroundThread: @unchecked Sendable {
    private let group = DispatchGroup()

    init(_ body: @escaping @Sendable () -> Void) {
        let group = group
        group.enter()
        Thread {
            body()
            group.leave()
        }.start()
    }

    func finishes(within seconds: Double = 20) -> Bool { group.wait(timeout: .now() + seconds) == .success }
}

/// A file manager that notes whether `watched` was claimed in `active` whenever it is asked about that path.
private final class ClaimWitness: FileManager, @unchecked Sendable {
    private let active: OutputActiveFiles
    private let watched: URL
    private let seen = Box<[Bool]>([])

    init(active: OutputActiveFiles, watched: URL) {
        self.active = active
        self.watched = watched
        super.init()
    }

    var claimedWhenAsked: [Bool] { seen.withValue { $0 } }

    override func fileExists(atPath path: String) -> Bool {
        if path == watched.path { seen.withValue { $0.append(active.contains(watched)) } }
        return super.fileExists(atPath: path)
    }
}

/// A file manager that stops the first time it is asked whether `watched` exists, which is where an export looks at the
/// file it is about to write, until the test lets it go on.
private final class PausingFileManager: FileManager, @unchecked Sendable {
    private let watched: URL
    private let paused = Box(false)
    let reached = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)

    init(watched: URL) {
        self.watched = watched
        super.init()
    }

    override func fileExists(atPath path: String) -> Bool {
        if path == watched.path, !paused.withValue({ let was = $0; $0 = true; return was }) {
            reached.signal()
            _ = proceed.wait(timeout: .now() + 20)
        }
        return super.fileExists(atPath: path)
    }
}

/// A settings change the user can make while a recording is still being stored.
private enum RecordingRevocation: CaseIterable {
    case keepingTurnedOff, historyTurnedOff, outputFolderChanged
}

/// A history folder, preferences suite, clock and fake Trash that live under `.build/TestFixtures`.
private final class RecordingFixture {
    let root: URL
    let history: URL
    let defaults: UserDefaults
    let preferences: AppPreferences
    let clock: TestClock
    let trash: FakeTrash
    let active: OutputActiveFiles
    let retention: RecordingRetention
    private let suite: String

    /// A nil `keep` or `period` leaves that preference at its default.
    init(keep: Bool? = true, period: OutputRetentionPeriod? = nil) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/TestFixtures/\(UUID().uuidString)")
        let history = root.appendingPathComponent("History")
        let suite = "glint.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let preferences = AppPreferences(defaults: defaults)
        preferences.historyDirectory = history
        preferences.saveDirectory = root.appendingPathComponent("Manual")
        if let keep { preferences.keepRecordings = keep }
        if let period { preferences.outputRetention = period }
        let clock = TestClock()
        let trash = FakeTrash(folder: root.appendingPathComponent("FakeTrash"))
        let active = OutputActiveFiles()
        self.root = root
        self.history = history
        self.suite = suite
        self.defaults = defaults
        self.preferences = preferences
        self.clock = clock
        self.trash = trash
        self.active = active
        retention = RecordingRetention(preferences: preferences, now: { clock.now }, moveToTrash: { try trash.move($0) },
                                       activeFiles: active, workingDirectory: root.appendingPathComponent("Working"))
    }

    var output: URL { history.appendingPathComponent("Output") }
    var working: URL { root.appendingPathComponent("Working") }
    var elsewhere: URL { root.appendingPathComponent("Elsewhere") }
    var indexURL: URL { RecordingRetention.indexURL(in: output) }
    var entries: [RecordingRetention.Entry] { RecordingRetention.readIndex(in: output).entries }
    var entryNames: [String] { entries.map(\.fileName) }
    /// The recordings in the Trash that Glint remembers.
    var tombstones: [RecordingRetention.Trashed] { RecordingRetention.readIndex(in: output).trashed }

    /// Everything directly in Output except the index, hidden sidecars included.
    var outputFiles: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? []
        return names.filter { $0 != RecordingRetention.indexFileName }.sorted()
    }

    var workingFiles: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: working.path)) ?? []).sorted() }

    /// Another retention over the same preferences, clock, Trash and in-use list.
    func makeRetention(workingDirectory: URL? = nil) -> RecordingRetention {
        let clock = clock, trash = trash
        return RecordingRetention(preferences: preferences, now: { clock.now }, moveToTrash: { try trash.move($0) },
                                  activeFiles: active, workingDirectory: workingDirectory ?? working)
    }

    func makeImageRetention() -> OutputRetention {
        let clock = clock, trash = trash
        return OutputRetention(preferences: preferences, now: { clock.now }, moveToTrash: { try trash.move($0) },
                               activeFiles: active)
    }

    /// A real, playable clip outside the history folder, like the temporary file a recording ends up in.
    func video(frames: Int = 10, size: CGSize = CGSize(width: 160, height: 90),
               presentation: PresentationCapture? = nil) async throws -> RecordedVideo {
        let folder = root.appendingPathComponent("Source")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Glint Recording \(UUID().uuidString).mp4")
        try await SyntheticVideo.write(to: url, frames: frames, size: size)
        let measured = try #require(try await RecordingRetention.measure(url))
        return RecordedVideo(url: url, duration: measured.duration, pixelSize: measured.pixelSize, presentation: presentation)
    }

    func age(days: Double) -> Date { clock.now.addingTimeInterval(-days * 86_400) }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// What the Trash calls the pointer data that was kept with `clip`.
    func pointerDataName(of clip: URL) -> String { "\((clip.lastPathComponent as NSString).deletingPathExtension) pointer data.json" }

    /// The pointer data that went to the Trash for `clip`, if it did.
    func trashedPointerData(of clip: URL) -> PresentationCapture? {
        trash.contents(named: pointerDataName(of: clip)).flatMap { try? JSONDecoder().decode(PresentationCapture.self, from: $0) }
    }

    func isRegularFile(_ url: URL) -> Bool {
        if case .present(let stamp) = OutputRetention.probe(url) { return stamp.isRegularFile }
        return false
    }

    /// Writes a file Glint knows nothing about.
    @discardableResult
    func plant(_ name: String, in folder: URL? = nil, bytes: Int = 8, modified: Date? = nil) throws -> URL {
        let directory = folder ?? output
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0x33, count: bytes).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }

    /// Writes a file and lists it in the index as Glint would have, without needing it to be a real video.
    @discardableResult
    func track(_ name: String, at date: Date, bytes: Int = 16) throws -> URL {
        let url = try plant(name, bytes: bytes)
        guard case .present(let stamp) = OutputRetention.probe(url) else { throw FixtureError.unreadable(url) }
        var index = RecordingRetention.readIndex(in: output)
        index.entries.removeAll { $0.fileName == name }
        index.entries.append(RecordingRetention.Entry(id: UUID(), fileName: name, date: date, duration: 2, width: 160, height: 90,
                                                      size: stamp.size, modified: stamp.modified, hasPresentation: false))
        try RecordingRetention.writeIndex(index, in: output)
        return url
    }

    func writeRawIndex(_ text: String) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: indexURL)
    }

    func apply(_ change: RetentionChange, to url: URL) throws {
        let fileManager = FileManager.default
        switch change {
        case .grown:
            try (try Data(contentsOf: url) + Data([0])).write(to: url)
        case .touched:
            try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: url.path)
        case .deleted:
            try fileManager.removeItem(at: url)
        case .symlinked:
            let target = try plant("target.bin", in: root.appendingPathComponent("Outside"))
            try fileManager.removeItem(at: url)
            try fileManager.createSymbolicLink(at: url, withDestinationURL: target)
        case .directory:
            try fileManager.removeItem(at: url)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
        }
    }

    /// Makes `change` happen when called.
    func revocation(_ change: RecordingRevocation) -> @Sendable () -> Void {
        let preferences = preferences, elsewhere = elsewhere
        return {
            switch change {
            case .keepingTurnedOff: preferences.keepRecordings = false
            case .historyTurnedOff: preferences.saveHistory = false
            case .outputFolderChanged: preferences.historyDirectory = elsewhere
            }
        }
    }

    func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private let samplePresentation = PresentationCapture(
    pointer: PointerTrack(samples: [PointerSample(time: 0, position: CGPoint(x: 10, y: 20)),
                                    PointerSample(time: 0.5, position: CGPoint(x: 100, y: 50))]),
    clicks: [ClickEvent(time: 0.25, position: CGPoint(x: 40, y: 30), button: .right)],
    pointerIsBaked: false, pointerScale: 2)

/// A recording that was kept, aged out of the Output folder and moved to the fake Trash with its pointer data.
private struct Expired {
    let kept: RetainedRecording
    /// What the clip held while it was kept.
    let bytes: Data
    /// Where Put Back returns the pointer data to, when the recording had some.
    let pointerData: URL
}

/// Keeps a recording, lets it expire (the fixture needs a retention period) and checks that it went to the Trash.
private func expireARecording(_ f: RecordingFixture,
                              presentation: PresentationCapture? = samplePresentation) async throws -> Expired {
    let kept = try f.retention.retain(try await f.video(presentation: presentation))
    let bytes = try Data(contentsOf: kept.url)
    f.clock.advance(8 * 86_400)
    let report = f.retention.cleanUp()
    #expect(report.removed == [kept.url] && report.failures.isEmpty)
    #expect(f.outputFiles.isEmpty)
    return Expired(kept: kept, bytes: bytes, pointerData: f.output.appendingPathComponent(f.pointerDataName(of: kept.url)))
}

/// What `retainWhileHoldingTheIndexLock` saw.
private struct HeldRetain {
    let result: Result<RetainedRecording, any Error>
    /// The copy `retain` staged before it waited for the lock.
    let staged: URL
}

/// An index that cannot be saved.
private struct IndexRefused: LocalizedError {
    var errorDescription: String? { "Index refused" }
}

/// What the Output folder and the index looked like when the index was about to be saved.
private struct SaveSeen: Equatable {
    var clipThere: Bool
    var pointerDataThere: Bool
    var rememberedAsTrashed: Bool
    var pointerDataName: String?
}

/// Another retention over the fixture whose saves of the index fail from the `first` one (counting from 1) on.
private func refusingIndexSaves(_ f: RecordingFixture, from first: Int) -> RecordingRetention {
    let retention = f.makeRetention()
    let saves = Box(0)
    retention.beforeIndexWrite = { _ in
        let count = saves.withValue { (saved: inout Int) -> Int in
            saved += 1
            return saved
        }
        if count >= first { throw IndexRefused() }
    }
    return retention
}

/// Runs `retain` on another thread and holds the index lock on this one until `revoke` has run. The retain is
/// waiting for the lock by then: its copy is staged and it has passed every check made before it needs the lock.
private func retainWhileHoldingTheIndexLock(_ f: RecordingFixture, _ video: RecordedVideo,
                                            revoking revoke: @Sendable () -> Void) throws -> HeldRetain {
    let retention = f.retention
    let outcome = Box<Result<RetainedRecording, any Error>?>(nil)
    let stagedCopy = Box<URL?>(nil)
    let staged = DispatchSemaphore(value: 0)
    retention.afterStaging = { url in
        stagedCopy.withValue { $0 = url }
        staged.signal()
    }
    RecordingRetention.lock.lock()
    let thread = BackgroundThread { outcome.withValue { $0 = Result { try retention.retain(video) } } }
    let reachedTheLock = staged.wait(timeout: .now() + 20) == .success
    revoke()
    RecordingRetention.lock.unlock()
    try #require(reachedTheLock)
    try #require(thread.finishes())
    return HeldRetain(result: try #require(outcome.withValue { $0 }), staged: try #require(stagedCopy.withValue { $0 }))
}

@Suite("Recording retention")
struct RecordingRetentionTests {
    // MARK: - Opt-in switches

    @Test func isOffAndSideEffectFreeByDefault() async throws {
        let f = try RecordingFixture(keep: nil); defer { f.tearDown() }
        let video = try await f.video()
        #expect(!f.preferences.keepRecordings && f.preferences.outputRetention == .forever)
        #expect(!f.retention.retainsRecordings && !f.retention.cleansUp)

        #expect(throws: RecordingRetentionError.disabled) { try f.retention.retain(video) }
        #expect(f.retention.latest() == nil)
        #expect(f.retention.cleanUp().isEmpty)
        await #expect(throws: RecordingRetentionError.nothingKept) { try await f.retention.reopen() }
        #expect(!FileManager.default.fileExists(atPath: f.history.path))
        #expect(f.defaults.object(forKey: AppPreferences.Key.keepRecordings) == nil)
        #expect(f.defaults.object(forKey: AppPreferences.Key.keepCopiedImages) == nil)
    }

    @Test func switchesFollowThePreferencesAndStayApartFromScreenshots() throws {
        let f = try RecordingFixture(keep: nil); defer { f.tearDown() }
        for history in [true, false] {
            f.preferences.saveHistory = history
            for keep in [true, false] {
                f.preferences.keepRecordings = keep
                #expect(f.retention.retainsRecordings == (history && keep))
            }
            for period in OutputRetentionPeriod.allCases {
                f.preferences.outputRetention = period
                #expect(f.retention.cleansUp == (history && period != .forever))
            }
        }

        f.preferences.saveHistory = true
        f.preferences.keepCopiedImages = true
        f.preferences.keepRecordings = false
        #expect(!f.retention.retainsRecordings)
        f.preferences.keepCopiedImages = false
        f.preferences.keepRecordings = true
        #expect(f.retention.retainsRecordings && !f.makeImageRetention().retainsCopies)
    }

    @Test func resetToDefaultsTurnsKeepingOff() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        #expect(f.preferences.keepRecordings)
        f.preferences.resetToDefaults()
        #expect(!f.preferences.keepRecordings)
        #expect(f.defaults.object(forKey: AppPreferences.Key.keepRecordings) == nil)
    }

    // MARK: - Keeping

    @Test func keepsACopyAndLeavesTheOriginalAlone() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video()
        let original = try Data(contentsOf: video.url)
        let before = OutputRetention.probe(video.url)

        let kept = try f.retention.retain(video)
        #expect(kept.url.deletingLastPathComponent().standardizedFileURL == f.output.standardizedFileURL)
        #expect(kept.url.pathExtension == "mp4" && kept.url.lastPathComponent.hasPrefix("Glint-"))
        #expect(kept.date == f.clock.now && kept.duration == video.duration && kept.pixelSize == video.pixelSize)
        #expect(!kept.hasPointerData)
        #expect(f.isRegularFile(kept.url))
        #expect(try Data(contentsOf: kept.url) == original)
        #expect(try Data(contentsOf: video.url) == original && OutputRetention.probe(video.url) == before)
        #expect(f.entryNames == [kept.url.lastPathComponent])
        #expect(f.outputFiles == [kept.url.lastPathComponent])
        #expect(f.retention.latest() == kept)
    }

    @Test func keepsPointerDataNextToTheClip() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let entry = try #require(f.entries.first)
        #expect(kept.hasPointerData && entry.hasPresentation)
        #expect(f.exists(RecordingRetention.presentationURL(id: entry.id, in: f.output)))
        #expect(RecordingRetention.readPresentation(of: entry, in: f.output) == samplePresentation)
        #expect(f.outputFiles.count == 2 && f.outputFiles.allSatisfy { $0.hasSuffix(".mp4") || $0.hasPrefix(".glint-") })
    }

    @Test func keepsASymlinkedClipAsARealFile() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video()
        let link = video.url.deletingLastPathComponent().appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: video.url)

        let kept = try f.retention.retain(RecordedVideo(url: link, duration: video.duration, pixelSize: video.pixelSize))
        #expect(f.isRegularFile(kept.url))
        #expect(try Data(contentsOf: kept.url) == Data(contentsOf: video.url))
    }

    @Test func keepsEveryRecordingAndRemembersTheNewest() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        var urls: [URL] = []
        for _ in 0..<3 {
            urls.append(try f.retention.retain(try await f.video()).url)
            f.clock.advance(60)
        }
        #expect(Set(f.entryNames) == Set(urls.map(\.lastPathComponent)) && f.entries.count == 3)
        #expect(f.retention.latest()?.url == urls[2])

        // Forgetting the newest leaves its file alone and promotes the one before it.
        f.retention.discard(urls[2])
        #expect(f.retention.latest()?.url == urls[1])
        #expect(f.exists(urls[2]) && f.entries.count == 2)
    }

    @Test func neverReplacesAnExistingFile() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let first = try f.retention.retain(try await f.video(frames: 10))
        let second = try f.retention.retain(try await f.video(frames: 5))
        #expect(first.url != second.url && second.url.lastPathComponent.hasSuffix("-2.mp4"))
        #expect(try Data(contentsOf: first.url) != Data(contentsOf: second.url))
        #expect(f.entries.count == 2)

        // A file somebody else put there first is not replaced either.
        let planted = try f.plant("Glint-\(FileNaming.datetime(f.clock.now.addingTimeInterval(60))).mp4")
        f.clock.advance(60)
        let third = try f.retention.retain(try await f.video())
        #expect(third.url != planted)
        #expect(try Data(contentsOf: planted) == Data(repeating: 0x33, count: 8))
    }

    @Test func survivesARestart() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))

        let restarted = f.makeRetention()
        #expect(restarted.latest() == kept)
        let reopened = try await restarted.reopen()
        #expect(reopened.presentation == samplePresentation)
    }

    @Test func stopsWhenKeepingIsRevokedMidStore() async throws {
        for change in RecordingRevocation.allCases {
            let f = try RecordingFixture(); defer { f.tearDown() }
            let video = try await f.video(presentation: samplePresentation)
            let held = try retainWhileHoldingTheIndexLock(f, video, revoking: f.revocation(change))
            guard case .failure(let error) = held.result else {
                Issue.record("Expected the store to stop after \(change)")
                continue
            }
            #expect(error as? RecordingRetentionError == .disabled, "\(change)")
            #expect(f.outputFiles.isEmpty && f.entries.isEmpty, "\(change)")
            #expect(!FileManager.default.fileExists(atPath: f.elsewhere.path), "\(change)")
            #expect(!f.exists(held.staged.deletingLastPathComponent()), "\(change)")
            #expect(f.exists(video.url))
        }
    }

    @Test func reportsAndCleansUpAfterStoreFailures() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video(presentation: samplePresentation)

        // The recording is gone, or is not something Glint could open again.
        let missing = RecordedVideo(url: f.root.appendingPathComponent("gone.mp4"), duration: video.duration, pixelSize: video.pixelSize)
        #expect(throws: (any Error).self) { try f.retention.retain(missing) }
        let unsized = RecordedVideo(url: video.url, duration: video.duration, pixelSize: .zero)
        #expect(throws: (any Error).self) { try f.retention.retain(unsized) }
        let empty = RecordedVideo(url: video.url, duration: 0, pixelSize: video.pixelSize)
        #expect(throws: (any Error).self) { try f.retention.retain(empty) }
        #expect(f.outputFiles.isEmpty)

        // The index can't be written: nothing may be left that could never be reopened or expire, in the Output
        // folder or in the folder the copy was staged in.
        try FileManager.default.createDirectory(at: f.indexURL, withIntermediateDirectories: true)
        let staged = Box<URL?>(nil)
        f.retention.afterStaging = { url in staged.withValue { $0 = url } }
        do {
            _ = try f.retention.retain(video)
            Issue.record("Expected the store to fail")
        } catch let error as RecordingRetentionError {
            guard case .writeFailed = error else { Issue.record("Unexpected \(error)"); return }
        }
        #expect(f.outputFiles.isEmpty)
        #expect(f.exists(video.url))
        let stagedFolder = try #require(staged.withValue { $0 }).deletingLastPathComponent()
        #expect(!f.exists(stagedFolder))
    }

    @Test func failsWhenTheOutputFolderCannotBeMade() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video()
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        try Data("not a folder".utf8).write(to: f.history)
        do {
            _ = try f.retention.retain(video)
            Issue.record("Expected the store to fail")
        } catch let error as RecordingRetentionError {
            guard case .writeFailed = error else { Issue.record("Unexpected \(error)"); return }
        }
        #expect(f.exists(video.url))
    }

    @Test func neverDeletesAFileBecauseOfItsName() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let longAgo = Date(timeIntervalSince1970: 1_000_000_000)
        // Files that look like what Glint's own copies, pointer data and indexes are called, long unchanged.
        let lookalikes = try [".glint-recording-staging-OLD.tmp", ".glint-recording-staging-OLD.mp4", ".glint-other.tmp",
                              "\(RecordingRetention.presentationPrefix)OLD.json", OutputRetention.indexFileName, "notes.txt"]
            .map { try f.plant($0, modified: longAgo) }

        let kept = try f.retention.retain(try await f.video())
        #expect(lookalikes.allSatisfy(f.exists))
        #expect(Set(f.outputFiles) == Set(lookalikes.map(\.lastPathComponent)).union([kept.url.lastPathComponent]))
    }

    @Test func stagesItsCopyOnTheOutputVolumeAwayFromTheFolderAndRemovesItAfterwards() async throws {
        struct Staged: Sendable {
            var url: URL
            var bytes: Data?
            var folderDevice: Int64?
            var outputDevice: Int64?
        }
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video()
        let output = f.output
        let seen = Box<[Staged]>([])
        f.retention.afterStaging = { url in
            let folder = url.deletingLastPathComponent()
            seen.withValue {
                $0.append(Staged(url: url, bytes: try? Data(contentsOf: url),
                                 folderDevice: RecordingRetention.identity(of: folder)?.device,
                                 outputDevice: RecordingRetention.identity(of: output)?.device))
            }
        }

        let kept = try f.retention.retain(video)
        let original = try Data(contentsOf: video.url)
        let staged = try #require(seen.withValue { $0 }.first)
        #expect(seen.withValue { $0.count } == 1)
        #expect(staged.bytes == original)
        // On the Output folder's volume, so putting it in place is a rename, but not in the folder itself.
        #expect(staged.folderDevice != nil && staged.folderDevice == staged.outputDevice)
        #expect(!OutputRetention.isSameFolder(staged.url.deletingLastPathComponent(), output))
        #expect(!staged.url.resolvingSymlinksInPath().path.hasPrefix(output.resolvingSymlinksInPath().path + "/"))
        #expect(!f.exists(staged.url.deletingLastPathComponent()))
        #expect(f.outputFiles == [kept.url.lastPathComponent])
    }

    // MARK: - Latest

    @Test func fallsBackWhenTheNewestIsGone() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let older = try f.retention.retain(try await f.video())
        f.clock.advance(60)
        let newer = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let sidecar = RecordingRetention.presentationURL(id: try #require(f.entries.last).id, in: f.output)
        #expect(f.exists(sidecar))

        try FileManager.default.removeItem(at: newer.url)
        #expect(f.retention.latest()?.url == older.url)
        #expect(f.entryNames == [older.url.lastPathComponent])
        // The pointer data of the recording that is gone goes to the Trash, named after it, never deleted.
        #expect(!f.exists(sidecar))
        #expect(f.trash.trashed.map(\.lastPathComponent) == [f.pointerDataName(of: newer.url)])
        #expect(f.trashedPointerData(of: newer.url) == samplePresentation)
    }

    @Test(arguments: [RetentionChange.symlinked, .directory])
    func ignoresWhatIsNoLongerARegularFile(_ change: RetentionChange) async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let older = try f.retention.retain(try await f.video())
        f.clock.advance(60)
        let newer = try f.retention.retain(try await f.video())
        try f.apply(change, to: newer.url)

        #expect(f.retention.latest()?.url == older.url)
        let reopened = try await f.retention.reopen()
        #expect(try Data(contentsOf: reopened.url) == Data(contentsOf: older.url))
    }

    @Test func pausesWithHistoryAndResumesWithIt() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video())

        f.preferences.saveHistory = false
        #expect(f.retention.latest() == nil)
        await #expect(throws: RecordingRetentionError.nothingKept) { try await f.retention.reopen() }
        #expect(f.exists(kept.url))

        f.preferences.saveHistory = true
        #expect(f.retention.latest() == kept)
    }

    @Test func turningKeepingOffStopsNewRecordingsButKeepsOldOnes() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video())

        f.preferences.keepRecordings = false
        let another = try await f.video()
        #expect(throws: RecordingRetentionError.disabled) { try f.retention.retain(another) }
        #expect(f.retention.latest() == kept)
        _ = try await f.retention.reopen()

        // What was kept still expires.
        f.preferences.outputRetention = .oneDay
        f.clock.advance(2 * 86_400)
        #expect(f.retention.cleanUp().removed == [kept.url])
    }

    // MARK: - Damaged or hostile indexes

    @Test(arguments: ["", "not json", "{}", "[]", #"{"version":1,"entries":"x"}"#, #"{"version":2,"entries":[]}"#,
                      #"{"version":"1","entries":[]}"#])
    func neverTrustsADamagedIndex(_ text: String) async throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let planted = try f.plant("Glint-old.mp4", modified: Date(timeIntervalSince1970: 1_000_000_000))
        try f.writeRawIndex(text)

        #expect(f.retention.latest() == nil)
        #expect(f.retention.cleanUp().isEmpty && f.trash.trashed.isEmpty)
        await #expect(throws: RecordingRetentionError.nothingKept) { try await f.retention.reopen() }
        #expect(f.exists(planted))

        // The next recording starts a fresh index.
        let kept = try f.retention.retain(try await f.video())
        #expect(f.retention.latest() == kept && f.entries.count == 1)
    }

    @Test func dropsEntriesThatCouldReachOtherFiles() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let old = f.age(days: 30)
        let good = try f.track("Glint-good.mp4", at: old)
        let escape = try f.plant("escape.mp4", in: f.history)
        let bystanders = try [f.plant("notes.txt"), f.plant("Glint-picture.png"), f.plant(OutputRetention.indexFileName),
                              f.plant("\(RecordingRetention.presentationPrefix)X.mp4"), f.plant("sub.mp4")]
        var index = RecordingRetention.readIndex(in: f.output)
        for name in ["../escape.mp4", "/etc/hosts", "sub/../sub.mp4", "notes.txt", "Glint-picture.png", "", ".", "..",
                     RecordingRetention.indexFileName, OutputRetention.indexFileName,
                     "\(RecordingRetention.presentationPrefix)X.mp4"] {
            index.entries.append(RecordingRetention.Entry(id: UUID(), fileName: name, date: old, duration: 2, width: 160,
                                                          height: 90, size: 8, modified: 0, hasPresentation: false))
        }
        try RecordingRetention.writeIndex(index, in: f.output)

        #expect(f.entryNames == ["Glint-good.mp4"])
        let report = f.retention.cleanUp()
        #expect(report.removed == [good] && report.failures.isEmpty)
        #expect(f.exists(escape) && bystanders.allSatisfy(f.exists))
    }

    @Test func oneDamagedEntryDoesNotHideTheOthers() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let first = try f.track("Glint-first.mp4", at: f.age(days: 2))
        let second = try f.track("Glint-second.mp4", at: f.age(days: 1))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.indexURL)) as? [String: Any])
        var entries = try #require(json["entries"] as? [[String: Any]])
        entries[0]["duration"] = "long"
        entries.append(["fileName": 5])
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: f.indexURL)

        #expect(f.entryNames == ["Glint-second.mp4"])
        #expect(f.retention.latest()?.url == second)
        #expect(f.exists(first))
    }

    @Test func listsAFileAndAnIdOnlyOnce() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        try f.track("Glint-twice.mp4", at: f.age(days: 2))
        var index = RecordingRetention.readIndex(in: f.output)
        let first = try #require(index.entries.first)
        var newer = first
        newer.id = UUID()
        newer.date = f.age(days: 1)
        var sameID = first
        sameID.fileName = "Glint-sameid.mp4"
        index.entries = [first, newer, sameID]
        try RecordingRetention.writeIndex(index, in: f.output)

        // The later entry wins for a name listed twice and for an id listed twice, so a pointer data file
        // can never belong to two recordings.
        #expect(f.entryNames == ["Glint-twice.mp4", "Glint-sameid.mp4"])
        #expect(f.entries[0].date == newer.date && Set(f.entries.map(\.id)).count == 2)
    }

    // MARK: - Expiry

    @Test func movesExpiredRecordingsToTheTrash() throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try f.track("expired.mp4", at: f.age(days: 8))
        let fresh = try f.track("fresh.mp4", at: f.age(days: 6))
        let atCutoff = try f.track("cutoff.mp4", at: f.age(days: 7))

        let report = f.retention.cleanUp()
        #expect(report.removed == [expired] && report.skippedActive.isEmpty && report.untracked.isEmpty && report.failures.isEmpty)
        #expect(f.trash.trashed == [expired] && !f.exists(expired))
        #expect(f.exists(fresh) && f.exists(atCutoff))
        #expect(Set(f.entryNames) == ["fresh.mp4", "cutoff.mp4"])
        // Only the one that went to the Trash is remembered there.
        #expect(f.tombstones.map(\.entry.fileName) == ["expired.mp4"])
    }

    @Test func movesPointerDataToTheTrashWithTheRecording() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        f.clock.advance(8 * 86_400)

        let report = f.retention.cleanUp()
        #expect(report.removed == [kept.url] && report.failures.isEmpty)
        #expect(f.outputFiles.isEmpty && f.entries.isEmpty)
        // Nothing is deleted outright: the pointer data goes to the Trash after the clip, named after it.
        #expect(f.trash.trashed.map(\.lastPathComponent) == [kept.url.lastPathComponent, f.pointerDataName(of: kept.url)])
        #expect(f.trashedPointerData(of: kept.url) == samplePresentation)
    }

    @Test func keepsTrackOfPointerDataThatCouldNotBeMovedToTheTrash() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let sidecar = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        f.trash.refuse(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)

        // The clip is gone, but its pointer data could not go with it: it is back where it was. The recording is
        // remembered as being in the Trash, with its pointer data still to follow.
        let first = f.retention.cleanUp()
        #expect(first.removed == [kept.url] && first.failures.count == 1 && first.failures[0].contains("pointer data"))
        #expect(!f.exists(kept.url) && f.exists(sidecar) && f.outputFiles == [sidecar.lastPathComponent])
        #expect(f.entries.isEmpty && f.tombstones.count == 1 && f.tombstones.first?.isPointerPending == true)
        #expect(f.trash.trashed.map(\.lastPathComponent) == [kept.url.lastPathComponent])

        // The next pass tries again, and reports it again while it still fails.
        let stillStuck = f.retention.cleanUp()
        #expect(stillStuck.failures.count == 1 && f.exists(sidecar) && f.tombstones.first?.isPointerPending == true)

        f.trash.allow(f.pointerDataName(of: kept.url))
        let second = f.retention.cleanUp()
        #expect(second.failures.isEmpty && second.removed.isEmpty)
        #expect(f.outputFiles.isEmpty && f.entries.isEmpty)
        #expect(f.tombstones.count == 1 && f.tombstones.first?.isPointerPending == false)
        #expect(f.tombstones.first?.pointer?.trashedAs == f.pointerDataName(of: kept.url))
        #expect(f.trashedPointerData(of: kept.url) == samplePresentation)
    }

    @Test func aChangedClipIsLeftAloneAndItsPointerDataGoesToTheTrash() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        try f.apply(.grown, to: kept.url)
        f.clock.advance(8 * 86_400)

        let report = f.retention.cleanUp()
        #expect(report.untracked == [kept.url] && report.removed.isEmpty && report.failures.isEmpty)
        #expect(f.exists(kept.url) && f.entries.isEmpty && f.outputFiles == [kept.url.lastPathComponent])
        #expect(f.trash.trashed.map(\.lastPathComponent) == [f.pointerDataName(of: kept.url)])
        #expect(f.trashedPointerData(of: kept.url) == samplePresentation)
        // The clip never went to the Trash, so there is nothing to recognise if its pointer data is put back.
        #expect(f.tombstones.isEmpty)
    }

    @Test func forgettingARecordingMovesItsPointerDataToTheTrash() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))

        f.retention.discard(kept.url)
        #expect(f.exists(kept.url) && f.entries.isEmpty && f.outputFiles == [kept.url.lastPathComponent])
        #expect(f.trash.trashed.map(\.lastPathComponent) == [f.pointerDataName(of: kept.url)])
        #expect(f.trashedPointerData(of: kept.url) == samplePresentation)
    }

    @Test func neverTrashesAFileThatWasSwappedAfterCleanupLookedAtIt() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let url = try f.track("swapped.mp4", at: f.age(days: 3))
        let entry = try #require(f.entries.first)
        let replacement = Data(repeating: 0x7A, count: Int(entry.size))
        let seconds = Int(entry.modified / 1_000_000_000), nanoseconds = Int(entry.modified % 1_000_000_000)
        let spare = f.root.appendingPathComponent("spare.mp4")
        f.retention.beforeRemoval = { file in
            // Another file takes the name, as an export that replaces it would, with the same size and the same
            // modification time to the nanosecond: only which file it is tells the two apart.
            try? replacement.write(to: spare)
            _ = try? FileManager.default.replaceItemAt(file, withItemAt: spare)
            let time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
            utimensat(AT_FDCWD, file.path, [time, time], 0)
        }

        let report = f.retention.cleanUp()
        let swapped = OutputRetention.FileStamp(size: entry.size, modified: entry.modified, isRegularFile: true)
        #expect(OutputRetention.probe(url) == .present(swapped))
        #expect(f.trash.trashed.isEmpty && report.removed.isEmpty && report.failures.isEmpty)
        #expect(report.untracked == [url] && f.entries.isEmpty && f.tombstones.isEmpty)
        #expect(try Data(contentsOf: url) == replacement)
    }

    @Test func removesNothingForeignOrWhenCleanupIsOff() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let planted = try [f.plant("Manual.mp4"), f.plant("Glint-picture.png"), f.plant("Glint-old.mp4", in: f.root.appendingPathComponent("Manual"))]
        let rawFolder = f.history.appendingPathComponent("Raw")
        let raw = try f.plant("Glint-raw.mp4", in: rawFolder)
        let tracked = try f.track("tracked.mp4", at: f.age(days: 30))
        for url in planted + [raw] {
            try FileManager.default.setAttributes([.modificationDate: f.age(days: 400)], ofItemAtPath: url.path)
        }

        f.preferences.outputRetention = .forever
        #expect(f.retention.cleanUp().isEmpty)
        f.preferences.outputRetention = .oneDay
        f.preferences.saveHistory = false
        #expect(f.retention.cleanUp().isEmpty)
        #expect(f.trash.trashed.isEmpty && f.exists(tracked))

        f.preferences.saveHistory = true
        #expect(f.retention.cleanUp().removed == [tracked])
        #expect((planted + [raw]).allSatisfy(f.exists))
    }

    @Test(arguments: RetentionChange.allCases)
    func neverDeletesAFileThatChangedAfterItWasKept(_ change: RetentionChange) throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let url = try f.track("changed.mp4", at: f.age(days: 3))
        try f.apply(change, to: url)

        let report = f.retention.cleanUp()
        #expect(f.trash.trashed.isEmpty && report.removed.isEmpty && report.failures.isEmpty)
        #expect(f.entries.isEmpty, "\(change)")
        #expect(change == .deleted ? report.untracked.isEmpty : report.untracked == [url])
        #expect(f.exists(url) == (change != .deleted), "\(change)")
    }

    @Test func leavesRecordingsInUseAlone() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let url = try f.track("busy.mp4", at: f.age(days: 3))

        f.active.begin(url)
        let first = f.retention.cleanUp()
        #expect(first.skippedActive == [url] && first.removed.isEmpty && f.exists(url) && f.entries.count == 1)

        f.active.end(url)
        #expect(f.retention.cleanUp().removed == [url])
    }

    @Test func reportsTrashFailuresAndTriesAgain() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let stuck = try f.track("stuck.mp4", at: f.age(days: 3))
        let fine = try f.track("fine.mp4", at: f.age(days: 3))
        f.trash.refuse("stuck.mp4")

        let first = f.retention.cleanUp()
        #expect(first.removed == [fine] && first.failures.count == 1 && first.failures[0].contains("stuck.mp4"))
        #expect(f.exists(stuck) && f.entryNames == ["stuck.mp4"])
        // Only what really went to the Trash is remembered there.
        #expect(f.tombstones.map(\.entry.fileName) == ["fine.mp4"])

        f.trash.allow("stuck.mp4")
        #expect(f.retention.cleanUp().removed == [stuck])
        #expect(Set(f.tombstones.map(\.entry.fileName)) == ["fine.mp4", "stuck.mp4"])
    }

    @Test func expiresRecordingsAndScreenshotsIndependently() async throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        f.preferences.keepCopiedImages = true
        let screenshots = f.makeImageRetention()
        let image = TestImages.solid(24, 16, RGBAColor(red8: 1, green8: 2, blue8: 3))

        let shot = try screenshots.retain(image, source: .copied, backingScale: 2)
        let clip = try f.retention.retain(try await f.video())
        #expect(screenshots.latest()?.url == shot.url && f.retention.latest()?.url == clip.url)
        #expect(f.entryNames == [clip.url.lastPathComponent])
        #expect(OutputRetention.readIndex(in: f.output).entries.map(\.fileName) == [shot.url.lastPathComponent])

        // Forgetting one never touches the other.
        f.retention.discard(clip.url)
        #expect(f.retention.latest() == nil && screenshots.latest()?.url == shot.url)
        let clipAgain = try f.retention.retain(try await f.video())
        screenshots.discard(shot.url)
        #expect(screenshots.latest() == nil && f.retention.latest()?.url == clipAgain.url)
        _ = try screenshots.retain(image, source: .copied, backingScale: 2)

        // Both age out under the same period, each by its own cleanup.
        f.clock.advance(2 * 86_400)
        let recordingReport = f.retention.cleanUp()
        #expect(recordingReport.removed == [clipAgain.url] && f.exists(shot.url))
        let screenshotReport = screenshots.cleanUp()
        #expect(screenshotReport.removed.count == 1 && screenshotReport.removed.allSatisfy { $0.pathExtension == "png" })
        #expect(f.exists(clip.url))
    }

    // MARK: - Putting recordings back from the Trash

    @Test func aRecordingPutBackFromTheTrashIsKeptAgainWithItsPointerData() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)
        let kept = expired.kept
        #expect(f.retention.latest() == nil && f.entries.isEmpty && f.tombstones.count == 1)

        // Put Back returns both files to where they were, as the same files. Glint finds them again, even after a restart.
        try f.trash.putBack(kept.url)
        try f.trash.putBack(expired.pointerData)
        f.clock.advance(60)
        let restarted = f.makeRetention()
        let back = try #require(restarted.latest())
        #expect(back.url == kept.url && back.hasPointerData && back.duration == kept.duration && back.pixelSize == kept.pixelSize)
        // It counts as kept from the moment it came back.
        #expect(back.date == f.clock.now)
        #expect(f.tombstones.isEmpty && f.entryNames == [kept.url.lastPathComponent])
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        #expect(f.outputFiles == [kept.url.lastPathComponent, hidden.lastPathComponent].sorted())

        // Reopening gives the original pointer and clicks back, and the file is as it was.
        let reopened = try await restarted.reopen()
        #expect(reopened.presentation == samplePresentation)
        #expect(try Data(contentsOf: kept.url) == expired.bytes)
        #expect(f.trash.trashed.count == 2)

        // Expiry starts over: not taken again at once, only when the period has passed once more.
        #expect(f.retention.cleanUp().isEmpty)
        f.clock.advance(8 * 86_400)
        #expect(f.retention.cleanUp().removed == [kept.url])
    }

    @Test func aRecordingWithoutPointerDataComesBackWithJustItsClip() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f, presentation: nil)
        #expect(f.trash.trashed == [expired.kept.url])

        try f.trash.putBack(expired.kept.url)
        let back = try #require(f.retention.latest())
        #expect(back.url == expired.kept.url && !back.hasPointerData)
        #expect(try await f.retention.reopen().presentation == nil)
        #expect(f.tombstones.isEmpty && f.outputFiles == [expired.kept.url.lastPathComponent])
    }

    @Test(arguments: [true, false])
    func aRecordingWaitsUntilEverythingThatWentToTheTrashIsBack(clipFirst: Bool) async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)
        let (first, second) = clipFirst ? (expired.kept.url, expired.pointerData) : (expired.pointerData, expired.kept.url)

        // Half of it back is not enough: nothing is tracked, taken to the Trash again or moved.
        try f.trash.putBack(first)
        #expect(f.retention.latest() == nil && f.entries.isEmpty && f.tombstones.count == 1)
        #expect(f.retention.cleanUp().isEmpty)
        #expect(f.outputFiles == [first.lastPathComponent] && f.tombstones.count == 1)

        try f.trash.putBack(second)
        let back = try #require(f.retention.latest())
        #expect(back.url == expired.kept.url && back.hasPointerData)
        #expect(try await f.retention.reopen().presentation == samplePresentation)
        #expect(try Data(contentsOf: back.url) == expired.bytes)
    }

    @Test(arguments: [true, false])
    func aCopyOfWhatWentToTheTrashIsNeverTakenForIt(theClip: Bool) async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)
        let copied = theClip ? expired.kept.url : expired.pointerData
        let movedBack = theClip ? expired.pointerData : expired.kept.url
        let id = try #require(f.tombstones.first).entry.id

        // Same name, bytes, size and modification time to the nanosecond, but not the file that went to the Trash.
        try f.trash.copyBack(copied)
        try f.trash.putBack(movedBack)
        #expect(f.retention.latest() == nil && f.entries.isEmpty && f.tombstones.count == 1)
        #expect(f.retention.cleanUp().isEmpty)
        #expect(f.exists(copied) && f.exists(movedBack) && !f.exists(RecordingRetention.presentationURL(id: id, in: f.output)))
        #expect(f.trash.trashed.count == 2)
    }

    @Test func aClipPutBackWhileItsPointerDataIsStillWaitingToGoToTheTrashComesBackWithIt() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let bytes = try Data(contentsOf: kept.url)
        f.trash.refuse(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)
        let report = f.retention.cleanUp()
        #expect(report.removed == [kept.url] && report.failures.count == 1)
        #expect(f.tombstones.first?.isPointerPending == true)

        try f.trash.putBack(kept.url)
        let back = try #require(f.retention.latest())
        #expect(back.url == kept.url && back.hasPointerData)
        #expect(try await f.retention.reopen().presentation == samplePresentation)
        // The pointer data never left, and is not taken to the Trash behind the recording's back afterwards.
        f.trash.allow(f.pointerDataName(of: kept.url))
        f.clock.advance(60)
        #expect(f.retention.cleanUp().isEmpty)
        #expect(try Data(contentsOf: kept.url) == bytes && f.trash.trashed == [kept.url] && f.tombstones.isEmpty)
        #expect(try await f.retention.reopen().presentation == samplePresentation)
    }

    @Test func aClipPutBackComesBackWithoutPointerDataThatIsGone() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        f.trash.refuse(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)
        #expect(f.retention.cleanUp().removed == [kept.url])
        try FileManager.default.removeItem(at: hidden)

        // Pointer data that is not there is nothing to move to the Trash, and what is remembered about it stays.
        #expect(f.retention.cleanUp().isEmpty && f.tombstones.first?.isPointerPending == true)

        // There is nothing left to wait for, so the clip alone is what comes back.
        try f.trash.putBack(kept.url)
        let back = try #require(f.retention.latest())
        #expect(back.url == kept.url && !back.hasPointerData)
        #expect(try await f.retention.reopen().presentation == nil)
        #expect(f.tombstones.isEmpty)
    }

    @Test func ofSeveralRecordingsPutBackTogetherTheNewestIsTheOneReopened() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let older = try f.retention.retain(try await f.video())
        f.clock.advance(60)
        let newer = try f.retention.retain(try await f.video())
        f.clock.advance(8 * 86_400)
        #expect(Set(f.retention.cleanUp().removed) == [older.url, newer.url])

        try f.trash.putBack(newer.url)
        try f.trash.putBack(older.url)
        #expect(f.retention.latest()?.url == newer.url)
        #expect(Set(f.entryNames) == [older.url.lastPathComponent, newer.url.lastPathComponent] && f.tombstones.isEmpty)
    }

    @Test func rememberedRecordingsSurviveOtherChangesToTheIndex() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)

        // Keeping and forgetting other recordings rewrites the index.
        let other = try f.retention.retain(try await f.video())
        f.retention.discard(other.url)
        let another = try f.retention.retain(try await f.video())
        #expect(f.tombstones.map(\.entry.fileName) == [expired.kept.url.lastPathComponent])

        try f.trash.putBack(expired.kept.url)
        try f.trash.putBack(expired.pointerData)
        _ = f.retention.latest()
        #expect(Set(f.entryNames) == [expired.kept.url.lastPathComponent, another.url.lastPathComponent])
    }

    @Test func remembersOnlyTheNewestRecordingsInTheTrashAndNeverForgetsPointerDataThatIsStillWaiting() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        func tombstone(_ number: Int, pending: Bool = false) -> RecordingRetention.Trashed {
            let date = Date(timeIntervalSince1970: 1_000_000_000 + Double(number))
            let entry = RecordingRetention.Entry(id: UUID(), fileName: "r\(number).mp4", date: date, duration: 2, width: 160,
                                                 height: 90, size: 8, modified: 0, hasPresentation: pending)
            let identity = RecordingRetention.FileIdentity(device: 1, inode: UInt64(number))
            return RecordingRetention.Trashed(entry: entry, clip: identity,
                                              pointer: pending ? .init(identity: identity, trashedAs: nil) : nil, date: date)
        }
        // The oldest of all is waiting for its pointer data to go to the Trash.
        let all = (0..<(RecordingRetention.maxTrashed + 5)).map { tombstone($0, pending: $0 == 0) }
        let expected = ["r0.mp4"] + (5..<(RecordingRetention.maxTrashed + 5)).map { "r\($0).mp4" }
        #expect(RecordingRetention.pruned(all).map(\.entry.fileName) == expected)

        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        try RecordingRetention.writeIndex(RecordingRetention.Index(trashed: all), in: f.output)
        #expect(f.tombstones.map(\.entry.fileName) == expected)
    }

    @Test func dropsRememberedRecordingsThatCouldReachOtherFiles() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let identity = RecordingRetention.FileIdentity(device: 1, inode: 2)
        func tombstone(_ name: String, pointerName: String? = nil, id: UUID = UUID()) -> RecordingRetention.Trashed {
            let entry = RecordingRetention.Entry(id: id, fileName: name, date: f.clock.now, duration: 2, width: 160, height: 90,
                                                 size: 8, modified: 0, hasPresentation: pointerName != nil)
            return RecordingRetention.Trashed(entry: entry, clip: identity,
                                              pointer: pointerName.map { .init(identity: identity, trashedAs: $0) }, date: f.clock.now)
        }
        let clips = ["../escape.mp4", "/etc/hosts", "notes.txt", "", ".", "..", RecordingRetention.indexFileName,
                     "\(RecordingRetention.presentationPrefix)X.mp4"]
        // Nor can one claim the pointer data of another recording, which has the hidden name of its own.
        let others = "\(RecordingRetention.presentationPrefix)\(UUID().uuidString).json"
        let pointers = ["../escape.json", "/etc/hosts", "sub/data.json", "photo.png", RecordingRetention.indexFileName, "",
                        OutputRetention.indexFileName, others]
        let twin = UUID(), hiddenOwner = UUID()
        let hidden = "\(RecordingRetention.presentationPrefix)\(hiddenOwner.uuidString).json"
        var index = RecordingRetention.Index(trashed: [tombstone("good.mp4", pointerName: "good pointer data.json"),
                                                       tombstone("hidden.mp4", pointerName: hidden, id: hiddenOwner),
                                                       tombstone("twin.mp4", id: twin), tombstone("twin 2.mp4", id: twin)])
        index.trashed += clips.map { tombstone($0) } + pointers.map { tombstone("other.mp4", pointerName: $0) }
        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        try RecordingRetention.writeIndex(index, in: f.output)
        // A recording is remembered once, as the last one listed. One whose pointer data was trashed under its hidden
        // name, because it could not be renamed first, is fine.
        #expect(f.tombstones.map(\.entry.fileName) == ["good.mp4", "hidden.mp4", "twin 2.mp4"])
    }

    @Test func damagedRememberedRecordingsNeverHideTheKeptOnes() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        try f.track("kept.mp4", at: f.age(days: 1))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.indexURL)) as? [String: Any])
        for damaged: Any in ["damaged", [1, "x", ["entry": 3]], NSNull()] {
            json["trashed"] = damaged
            try JSONSerialization.data(withJSONObject: json).write(to: f.indexURL)
            #expect(f.entryNames == ["kept.mp4"] && f.tombstones.isEmpty)
        }
    }

    // MARK: - When the index cannot be saved

    @Test func whatIsToBeRememberedIsSavedBeforeAnythingMoves() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        f.clock.advance(8 * 86_400)
        let clip = kept.url
        let seen = Box<[SaveSeen]>([])
        let retention = f.makeRetention()
        retention.beforeIndexWrite = { index in
            let fileManager = FileManager.default
            let look = SaveSeen(clipThere: fileManager.fileExists(atPath: clip.path),
                                pointerDataThere: fileManager.fileExists(atPath: hidden.path),
                                rememberedAsTrashed: !index.trashed.isEmpty, pointerDataName: index.trashed.first?.pointer?.trashedAs)
            seen.withValue { $0.append(look) }
        }

        let report = retention.cleanUp()
        #expect(report.removed == [kept.url] && report.failures.isEmpty)
        // The recording is remembered while its clip is still where it was kept. The name its pointer data is to have
        // in the Trash is saved while that is still where it was kept too.
        #expect(seen.withValue { $0 } == [
            SaveSeen(clipThere: true, pointerDataThere: true, rememberedAsTrashed: true, pointerDataName: nil),
            SaveSeen(clipThere: false, pointerDataThere: true, rememberedAsTrashed: true, pointerDataName: f.pointerDataName(of: kept.url))])
    }

    @Test func aClipStaysWhereItIsWhenItsRecordCannotBeSaved() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let bytes = try Data(contentsOf: kept.url)
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        let pointerData = f.output.appendingPathComponent(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)

        // Nothing moves, and the pass says so: the clip and its pointer data are where they were, and still tracked.
        let report = refusingIndexSaves(f, from: 1).cleanUp()
        #expect(report.removed.isEmpty && report.failures.count == 1)
        let failure = try #require(report.failures.first)
        #expect(failure.contains(kept.url.lastPathComponent) && failure.contains("Index refused"))
        #expect(f.trash.trashed.isEmpty && f.exists(kept.url) && f.exists(hidden))
        #expect(f.entryNames == [kept.url.lastPathComponent] && f.tombstones.isEmpty)

        // Nothing is lost: the next pass, with the index saving again, takes it to the Trash as usual, and after a
        // restart putting both back brings the recording back with its pointer data.
        let next = f.retention.cleanUp()
        #expect(next.removed == [kept.url] && next.failures.isEmpty)
        try f.trash.putBack(kept.url)
        try f.trash.putBack(pointerData)
        let restarted = f.makeRetention()
        let back = try #require(restarted.latest())
        #expect(back.url == kept.url && back.hasPointerData)
        #expect(try await restarted.reopen().presentation == samplePresentation)
        #expect(try Data(contentsOf: kept.url) == bytes)
    }

    @Test func aClipThatCouldNotGoToTheTrashIsTakenBackFromItsFilesWhenItsRecordCannotBeRestored() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        f.trash.refuse(kept.url.lastPathComponent)
        f.clock.advance(8 * 86_400)

        // The recording is remembered before the Trash is asked. The Trash says no, and undoing that is refused too.
        let report = refusingIndexSaves(f, from: 2).cleanUp()
        #expect(report.removed.isEmpty && report.failures.count == 2)
        #expect(f.exists(kept.url) && f.exists(hidden) && f.trash.trashed.isEmpty)
        #expect(f.entries.isEmpty && f.tombstones.count == 1)

        // The files say what happened. Even before anything looks at them the clip counts as a kept recording...
        #expect(throws: RecordingExportError.self) { _ = try RecordingExportFiles.makeStagingDirectory(forDestination: kept.url) }
        // ...and then it is taken back, with its pointer data, as a recording that was just kept.
        let restarted = f.makeRetention()
        let back = try #require(restarted.latest())
        #expect(back.url == kept.url && back.hasPointerData && back.date == f.clock.now)
        #expect(f.tombstones.isEmpty && f.entryNames == [kept.url.lastPathComponent])
        #expect(try await restarted.reopen().presentation == samplePresentation)
    }

    @Test(arguments: [true, false])
    func pointerDataStaysWhereItIsWhenItsRecordCannotBeSaved(thenTrashedAgain: Bool) async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let bytes = try Data(contentsOf: kept.url)
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        let pointerData = f.output.appendingPathComponent(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)

        // The clip is remembered and goes to the Trash. Saving the name its pointer data is to have is refused, so
        // that stays where it is and the pass says so.
        let report = refusingIndexSaves(f, from: 2).cleanUp()
        #expect(report.removed == [kept.url] && report.failures.count == 1)
        #expect(report.failures.first?.contains("pointer data") == true)
        #expect(f.trash.trashed == [kept.url] && f.exists(hidden) && f.outputFiles == [hidden.lastPathComponent])
        #expect(f.entries.isEmpty && f.tombstones.first?.isPointerPending == true)

        if thenTrashedAgain {
            // With the index saving again the next pass finishes the job, and remembers where it went.
            #expect(f.retention.cleanUp().failures.isEmpty)
            #expect(f.trash.trashed.map(\.lastPathComponent) == [kept.url.lastPathComponent, pointerData.lastPathComponent])
            try f.trash.putBack(pointerData)
        }
        try f.trash.putBack(kept.url)
        let restarted = f.makeRetention()
        let back = try #require(restarted.latest())
        #expect(back.url == kept.url && back.hasPointerData)
        #expect(try await restarted.reopen().presentation == samplePresentation)
        #expect(try Data(contentsOf: kept.url) == bytes)
    }

    @Test func pointerDataThatCouldNotBeMovedKeepsTheNameItWasSavedUnder() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        let pointerData = f.output.appendingPathComponent(f.pointerDataName(of: kept.url))
        f.trash.refuse(pointerData.lastPathComponent)
        f.clock.advance(8 * 86_400)

        // Saved: the recording, then the name its pointer data is to have. The Trash says no to the pointer data, and
        // saving that it is waiting again is refused.
        let report = refusingIndexSaves(f, from: 3).cleanUp()
        #expect(report.removed == [kept.url] && report.failures.count == 2)
        #expect(f.exists(hidden) && f.trash.trashed == [kept.url])
        #expect(f.tombstones.first?.pointer?.trashedAs == pointerData.lastPathComponent)

        // Where it is and where it was going are both known, so putting the clip back brings the recording back.
        try f.trash.putBack(kept.url)
        let restarted = f.makeRetention()
        #expect(try #require(restarted.latest()).hasPointerData)
        #expect(try await restarted.reopen().presentation == samplePresentation)
    }

    @Test func pointerDataThatWentToTheTrashDespiteAnErrorIsNeverForgotten() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let bytes = try Data(contentsOf: kept.url)
        let hidden = RecordingRetention.presentationURL(id: try #require(f.entries.first).id, in: f.output)
        let pointerData = f.output.appendingPathComponent(f.pointerDataName(of: kept.url))
        f.clock.advance(8 * 86_400)

        // A Trash that takes the pointer data and then says it could not.
        let clock = f.clock, trash = f.trash
        let flaky = RecordingRetention(preferences: f.preferences, now: { clock.now }, moveToTrash: { url in
            try trash.move(url)
            if url.lastPathComponent == pointerData.lastPathComponent { throw TrashRefused() }
        }, activeFiles: f.active, workingDirectory: f.working)
        let report = flaky.cleanUp()
        #expect(report.removed == [kept.url] && report.failures.count == 1 && report.failures[0].contains("pointer data"))
        #expect(f.trash.trashed.map(\.lastPathComponent) == [kept.url.lastPathComponent, pointerData.lastPathComponent])
        #expect(!f.exists(hidden) && !f.exists(pointerData))

        // It is not where it was kept, which is no reason to forget what it was or where it went, now or later.
        #expect(f.tombstones.first?.pointer?.trashedAs == pointerData.lastPathComponent)
        #expect(f.makeRetention().cleanUp().isEmpty)
        #expect(f.tombstones.first?.pointer?.trashedAs == pointerData.lastPathComponent)

        try f.trash.putBack(kept.url)
        try f.trash.putBack(pointerData)
        let restarted = f.makeRetention()
        #expect(try #require(restarted.latest()).hasPointerData)
        #expect(try await restarted.reopen().presentation == samplePresentation)
        #expect(try Data(contentsOf: kept.url) == bytes)
    }

    @Test func aChangedClipIsStillUntrackedAfterTheIndexCouldNotBeSavedOnce() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        try f.apply(.grown, to: kept.url)
        f.clock.advance(8 * 86_400)

        let report = refusingIndexSaves(f, from: 1).cleanUp()
        #expect(report.untracked.isEmpty && report.removed.isEmpty && report.failures.count == 1)
        #expect(f.entryNames == [kept.url.lastPathComponent] && f.exists(kept.url))

        // Its pointer data is in the Trash already, so all the next pass has to do is forget the recording.
        let next = f.retention.cleanUp()
        #expect(next.untracked == [kept.url] && next.failures.isEmpty && f.entries.isEmpty)
        #expect(f.trash.trashed.map(\.lastPathComponent) == [f.pointerDataName(of: kept.url)])
        #expect(f.trashedPointerData(of: kept.url) == samplePresentation)
    }

    // MARK: - Exporting beside and over kept recordings

    /// A file in a folder of its own, like the staged result of an export.
    private func stagedExport(_ f: RecordingFixture, _ name: String = "export.mp4", bytes: Int = 24) throws -> URL {
        try f.plant("\(UUID().uuidString)-\(name)", in: f.root.appendingPathComponent("Staging"), bytes: bytes)
    }

    @Test func anExportWaitsForCleanupThatIsTakingTheSameFileToTheTrash() throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let url = try f.track("expired.mp4", at: f.age(days: 3))
        let keptBytes = try Data(contentsOf: url)
        let inTheTrash = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let clock = f.clock, trash = f.trash, active = f.active
        // A Trash that is slow to take the file, so the export arrives while cleanup is moving it.
        let slow = RecordingRetention(preferences: f.preferences, now: { clock.now }, moveToTrash: { file in
            inTheTrash.signal()
            _ = release.wait(timeout: .now() + 20)
            try trash.move(file)
        }, activeFiles: active, workingDirectory: f.working)
        let report = Box<OutputCleanupReport?>(nil)
        let cleanup = BackgroundThread { report.withValue { $0 = slow.cleanUp() } }
        try #require(inTheTrash.wait(timeout: .now() + 20) == .success)

        let staged = try stagedExport(f)
        let exported = try Data(contentsOf: staged)
        let failure = Box<(any Error)?>(nil)
        let export = BackgroundThread {
            do { try RecordingExportFiles.commit(staged, to: url, activeFiles: active) } catch { failure.withValue { $0 = error } }
        }
        #expect(!export.finishes(within: 0.5), "The export went ahead while cleanup was taking the file")

        release.signal()
        try #require(cleanup.finishes() && export.finishes())
        // The clip went to the Trash first; only then did the export take the name, so it cannot be lost with it.
        #expect(report.withValue { $0 }?.removed == [url])
        #expect(failure.withValue { $0 } == nil)
        #expect(try Data(contentsOf: url) == exported)
        #expect(f.trash.trashed == [url] && f.trash.contents(named: "expired.mp4") == keptBytes)
        #expect(f.entries.isEmpty)
    }

    @Test func anExportHoldsAClaimOnItsDestinationWhileItIsWritten() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let destination = f.elsewhere.appendingPathComponent("Export.mp4")
        let witness = ClaimWitness(active: f.active, watched: destination)

        try RecordingExportFiles.commit(try stagedExport(f), to: destination, fileManager: witness, activeFiles: f.active)
        #expect(!witness.claimedWhenAsked.isEmpty && witness.claimedWhenAsked.allSatisfy { $0 })
        #expect(f.exists(destination) && !f.active.contains(destination))
    }

    @Test func aRecordingBeingKeptCannotTakeTheNameAnExportIsAboutToWrite() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video()
        let sourceBytes = try Data(contentsOf: video.url)
        // The unused name the recording being kept would be given, and the export is writing to.
        let destination = try #require(f.preferences.outputPaths.recordingURL(date: f.clock.now))
        let witness = PausingFileManager(watched: destination)
        let staged = try stagedExport(f)
        let exported = try Data(contentsOf: staged)
        let active = f.active
        let exportFailure = Box<(any Error)?>(nil)
        let export = BackgroundThread {
            do {
                try RecordingExportFiles.commit(staged, to: destination, fileManager: witness, activeFiles: active)
            } catch {
                exportFailure.withValue { $0 = error }
            }
        }
        try #require(witness.reached.wait(timeout: .now() + 20) == .success)

        // The export has found nothing at the name and is about to write it. Keeping the recording has to wait for
        // that, not put the recording there first.
        let retention = f.retention
        let keeping = Box<Result<RetainedRecording, any Error>?>(nil)
        let keep = BackgroundThread { keeping.withValue { $0 = Result { try retention.retain(video) } } }
        #expect(!keep.finishes(within: 1), "The recording was kept while an export was about to write its name")

        witness.proceed.signal()
        try #require(export.finishes() && keep.finishes())
        #expect(exportFailure.withValue { $0 } == nil)
        let retained = try #require(keeping.withValue { $0 }).get()
        // The export has the name, the kept recording took the next one, and both are intact.
        #expect(try Data(contentsOf: destination) == exported)
        #expect(retained.url != destination
                && retained.url.lastPathComponent.hasPrefix(destination.deletingPathExtension().lastPathComponent))
        #expect(try Data(contentsOf: retained.url) == sourceBytes)
        #expect(f.entryNames == [retained.url.lastPathComponent] && f.retention.latest() == retained)
    }

    @Test func anExportCanNeverReplaceAKeptRecordingByAnyPath() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let fileManager = FileManager.default
        let kept = try f.retention.retain(try await f.video())
        let original = try Data(contentsOf: kept.url)
        try fileManager.createDirectory(at: f.elsewhere, withIntermediateDirectories: true)

        let link = f.elsewhere.appendingPathComponent("link.mp4")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: kept.url)
        let folderLink = f.elsewhere.appendingPathComponent("Folder")
        try fileManager.createSymbolicLink(at: folderLink, withDestinationURL: f.output)
        let hardLink = f.output.appendingPathComponent("Hard link.mp4")
        try fileManager.linkItem(at: kept.url, to: hardLink)
        var paths: [(String, URL)] = [("itself", kept.url), ("a symlink to it", link),
                                      ("a symlinked folder", folderLink.appendingPathComponent(kept.url.lastPathComponent)),
                                      ("a hard link beside it", hardLink)]
        // On a volume that ignores case, another spelling of the name is the same file.
        let shouting = f.output.appendingPathComponent(kept.url.lastPathComponent.uppercased())
        if f.exists(shouting) { paths.append(("another spelling of its name", shouting)) }

        let staged = try stagedExport(f)
        for (how, destination) in paths {
            do {
                try RecordingExportFiles.commit(staged, to: destination, activeFiles: f.active)
                Issue.record("The export replaced the kept recording through \(how)")
            } catch RecordingExportError.writeFailed(let reason) {
                #expect(reason.contains("keeps for Reopen Last Video"), "\(how)")
            }
            #expect(throws: RecordingExportError.self, "\(how)") {
                _ = try RecordingExportFiles.makeStagingDirectory(forDestination: destination)
            }
            #expect(!f.active.contains(destination), "\(how)")
        }

        #expect(try Data(contentsOf: kept.url) == original && Data(contentsOf: hardLink) == original)
        #expect(f.exists(staged) && f.entryNames == [kept.url.lastPathComponent])
        #expect(f.retention.latest() == kept)
    }

    @Test func anExportCannotTakeTheNameOfARecordingGlintStillTracks() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let url = try f.track("gone.mp4", at: f.age(days: 1))
        try FileManager.default.removeItem(at: url)

        // The file is gone, but until Glint lets go of the name it is still a kept recording's.
        let staged = try stagedExport(f)
        #expect(throws: RecordingExportError.self) { try RecordingExportFiles.commit(staged, to: url, activeFiles: f.active) }
        #expect(f.exists(staged) && !f.exists(url))

        #expect(f.retention.latest() == nil && f.entries.isEmpty)
        try RecordingExportFiles.commit(staged, to: url, activeFiles: f.active)
        #expect(f.exists(url) && !f.exists(staged))
    }

    @Test func anExportCannotReplaceARecordingPutBackFromTheTrashByAnyPathBeforeGlintTakesItBack() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let fileManager = FileManager.default
        let expired = try await expireARecording(f)
        let kept = expired.kept

        // Only the clip is back, and nothing has looked at it since: Glint still knows it only as a recording in the
        // Trash, with its pointer data still to come.
        try f.trash.putBack(kept.url)
        try fileManager.createDirectory(at: f.elsewhere, withIntermediateDirectories: true)
        let link = f.elsewhere.appendingPathComponent("link.mp4")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: kept.url)
        let folderLink = f.elsewhere.appendingPathComponent("Folder")
        try fileManager.createSymbolicLink(at: folderLink, withDestinationURL: f.output)
        let hardLink = f.output.appendingPathComponent("Hard link.mp4")
        try fileManager.linkItem(at: kept.url, to: hardLink)
        var paths: [(String, URL)] = [("itself", kept.url), ("a symlink to it", link),
                                      ("a symlinked folder", folderLink.appendingPathComponent(kept.url.lastPathComponent)),
                                      ("a hard link beside it", hardLink)]
        let shouting = f.output.appendingPathComponent(kept.url.lastPathComponent.uppercased())
        if f.exists(shouting) { paths.append(("another spelling of its name", shouting)) }

        let staged = try stagedExport(f)
        for (how, destination) in paths {
            #expect(throws: RecordingExportError.self, "\(how)") {
                _ = try RecordingExportFiles.makeStagingDirectory(forDestination: destination)
            }
            do {
                try RecordingExportFiles.commit(staged, to: destination, activeFiles: f.active)
                Issue.record("The export replaced the recording that was put back through \(how)")
            } catch RecordingExportError.writeFailed(let reason) {
                #expect(reason.contains("keeps for Reopen Last Video"), "\(how)")
            }
        }
        #expect(try Data(contentsOf: kept.url) == expired.bytes && Data(contentsOf: hardLink) == expired.bytes)
        #expect(f.exists(staged))
        // No refresh has happened in between: it is still only a remembered recording.
        #expect(f.entries.isEmpty && f.tombstones.count == 1)

        // It is the same recording when Glint does take it back, with its pointer data.
        try f.trash.putBack(expired.pointerData)
        let back = try #require(f.makeRetention().latest())
        #expect(back.url == kept.url && back.hasPointerData)
        #expect(try await f.retention.reopen().presentation == samplePresentation)
    }

    @Test func aRecordingPutBackAndChangedSinceIsStillNotReplacedByAnExport() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)
        let clip = try #require(f.tombstones.first).clip

        // Still the file that went to the Trash, though it is no longer what Glint kept, so it is never taken back.
        try f.trash.putBack(expired.kept.url)
        try f.apply(.grown, to: expired.kept.url)
        #expect(RecordingRetention.identity(of: expired.kept.url) == clip)
        let staged = try stagedExport(f)
        #expect(throws: RecordingExportError.self) {
            try RecordingExportFiles.commit(staged, to: expired.kept.url, activeFiles: f.active)
        }
        #expect(f.exists(staged) && f.retention.latest() == nil)
    }

    @Test func anExportMayTakeTheNameOfARecordingInTheTrashOrOfAnotherFileThatIsThere() async throws {
        let f = try RecordingFixture(period: .sevenDays); defer { f.tearDown() }
        let expired = try await expireARecording(f)
        let name = expired.kept.url

        // The recording is in the Trash, so its name is nobody's.
        try RecordingExportFiles.commit(try stagedExport(f, bytes: 24), to: name, activeFiles: f.active)
        #expect(try Data(contentsOf: name).count == 24)

        // Another file under the name, however it got there, is not the recording. Writing over it is fine.
        let directory = try RecordingExportFiles.makeStagingDirectory(forDestination: name)
        try? FileManager.default.removeItem(at: directory)
        try RecordingExportFiles.commit(try stagedExport(f, bytes: 25), to: name, activeFiles: f.active)
        #expect(try Data(contentsOf: name).count == 25)

        // Nor is a copy of the clip: the same bytes and modification time, but not the file that went to the Trash.
        try FileManager.default.removeItem(at: name)
        try f.trash.copyBack(name)
        try RecordingExportFiles.commit(try stagedExport(f, bytes: 26), to: name, activeFiles: f.active)
        #expect(try Data(contentsOf: name).count == 26)

        // None of it was taken for the recording.
        #expect(f.entries.isEmpty && f.tombstones.count == 1 && f.retention.latest() == nil)
    }

    @Test func anOrdinaryExportBesideAKeptRecordingIsWrittenAndNeverExpires() async throws {
        let f = try RecordingFixture(period: .oneDay); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video())
        let original = try Data(contentsOf: kept.url)
        let outside = f.elsewhere.appendingPathComponent("My Export.mp4")
        let inside = f.output.appendingPathComponent("My Export.mp4")

        // Somewhere else, and in the Output folder under another name; writing over an earlier export is fine.
        try RecordingExportFiles.commit(try stagedExport(f, bytes: 24), to: outside, activeFiles: f.active)
        try RecordingExportFiles.commit(try stagedExport(f, bytes: 25), to: inside, activeFiles: f.active)
        let last = try stagedExport(f, bytes: 26)
        let lastBytes = try Data(contentsOf: last)
        let directory = try RecordingExportFiles.makeStagingDirectory(forDestination: inside)
        try? FileManager.default.removeItem(at: directory)
        try RecordingExportFiles.commit(last, to: inside, activeFiles: f.active)
        #expect(try Data(contentsOf: outside).count == 24)
        #expect(try Data(contentsOf: inside) == lastBytes)
        #expect(try Data(contentsOf: kept.url) == original && f.entryNames == [kept.url.lastPathComponent])

        // Only the kept recording ages out.
        f.clock.advance(2 * 86_400)
        #expect(f.retention.cleanUp().removed == [kept.url])
        #expect(f.exists(outside) && f.exists(inside) && !f.exists(kept.url))
        #expect(f.trash.trashed == [kept.url])
    }

    // MARK: - Reopening

    @Test func reopeningOpensAPrivateCopyAndNeverTouchesTheOriginal() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let video = try await f.video(presentation: samplePresentation)
        let kept = try f.retention.retain(video)
        let original = try Data(contentsOf: kept.url)
        let stamp = OutputRetention.probe(kept.url)

        let reopened = try await f.retention.reopen()
        #expect(reopened.url != kept.url && reopened.url.pathExtension == "mp4")
        #expect(reopened.url.deletingLastPathComponent().standardizedFileURL == f.working.standardizedFileURL)
        #expect(reopened.url.lastPathComponent.hasPrefix("Glint Recording "))
        #expect(reopened.deletesFileOnClose)
        #expect(abs(reopened.duration - video.duration) < 0.01 && reopened.pixelSize == video.pixelSize)
        #expect(reopened.presentation == samplePresentation)
        #expect(try Data(contentsOf: reopened.url) == original)

        // Whatever the editor does to its copy, the original stays as it was.
        let handle = try FileHandle(forWritingTo: reopened.url)
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        #expect(try Data(contentsOf: kept.url) == original)
        try FileManager.default.removeItem(at: reopened.url)
        #expect(try Data(contentsOf: kept.url) == original && OutputRetention.probe(kept.url) == stamp)
        #expect(f.retention.latest() == kept && !f.active.contains(kept.url))
        #expect(f.entries.count == 1)
    }

    @Test func everyReopenGetsItsOwnCopy() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        _ = try f.retention.retain(try await f.video())
        let first = try await f.retention.reopen()
        let second = try await f.retention.reopen()
        #expect(first.url != second.url && f.workingFiles.count == 2)
    }

    @Test func reopeningFallsBackWhenTheNewestIsMissing() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let older = try f.retention.retain(try await f.video(frames: 10))
        f.clock.advance(60)
        let newer = try f.retention.retain(try await f.video(frames: 5))
        try FileManager.default.removeItem(at: newer.url)

        let reopened = try await f.retention.reopen()
        #expect(try Data(contentsOf: reopened.url) == Data(contentsOf: older.url))
        try FileManager.default.removeItem(at: older.url)
        await #expect(throws: RecordingRetentionError.nothingKept) { try await f.retention.reopen() }
        #expect(f.entries.isEmpty)
    }

    @Test func reopeningSomethingThatIsNotAVideoForgetsItButKeepsTheFile() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        try Data(repeating: 0x41, count: 4096).write(to: kept.url)

        await #expect(throws: RecordingRetentionError.unavailable(kept.url.lastPathComponent)) {
            try await f.retention.reopen()
        }
        #expect(f.exists(kept.url))
        #expect(f.entries.isEmpty && f.workingFiles.isEmpty && !f.active.contains(kept.url))
        #expect(f.outputFiles == [kept.url.lastPathComponent])
        await #expect(throws: RecordingRetentionError.nothingKept) { try await f.retention.reopen() }
    }

    @Test func reopeningAChangedClipOpensItAsItIsNow() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let replacement = try await f.video(frames: 5, size: CGSize(width: 64, height: 48))
        try FileManager.default.removeItem(at: kept.url)
        try FileManager.default.copyItem(at: replacement.url, to: kept.url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                                              ofItemAtPath: kept.url.path)

        let reopened = try await f.retention.reopen()
        #expect(reopened.pixelSize == CGSize(width: 64, height: 48))
        #expect(abs(reopened.duration - replacement.duration) < 0.01)
        // The pointer data belonged to the footage that was replaced.
        #expect(reopened.presentation == nil)
        #expect(f.entries.count == 1)
    }

    @Test func reopeningWithDamagedPointerDataStillOpens() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        _ = try f.retention.retain(try await f.video(presentation: samplePresentation))
        let entry = try #require(f.entries.first)
        try Data("{".utf8).write(to: RecordingRetention.presentationURL(id: entry.id, in: f.output))

        let reopened = try await f.retention.reopen()
        #expect(reopened.presentation == nil && f.isRegularFile(reopened.url))
    }

    @Test func aFailedCopyKeepsTheRecordingTracked() async throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let kept = try f.retention.retain(try await f.video())
        let blocked = f.root.appendingPathComponent("blocked")
        try Data("a file where a folder should be".utf8).write(to: blocked)
        let stuck = f.makeRetention(workingDirectory: blocked)

        do {
            _ = try await stuck.reopen()
            Issue.record("Expected the copy to fail")
        } catch let error as RecordingRetentionError {
            guard case .copyFailed = error else { Issue.record("Unexpected \(error)"); return }
        }
        #expect(f.retention.latest() == kept && f.exists(kept.url) && !f.active.contains(kept.url))
        _ = try await f.retention.reopen()
    }

    // MARK: - Names

    @Test func recordingNamesFollowTheOutputTemplate() throws {
        let f = try RecordingFixture(); defer { f.tearDown() }
        let utc = try #require(TimeZone(identifier: "UTC"))
        let paths = OutputPaths(historyDirectory: f.history, saveDirectory: f.root.appendingPathComponent("Manual"),
                                fileNameTemplate: "Clip {datetime}", timeZone: utc)
        let date = Date(timeIntervalSince1970: 1_790_000_000)

        let first = try #require(paths.recordingURL(date: date))
        #expect(first.lastPathComponent == "Clip \(FileNaming.datetime(date, timeZone: utc)).mp4")
        #expect(first.deletingLastPathComponent().lastPathComponent == "Output")
        try Data().write(to: first)
        #expect(try #require(paths.recordingURL(date: date)).lastPathComponent.hasSuffix("-2.mp4"))
        #expect(OutputPaths(historyDirectory: nil, saveDirectory: f.root).recordingURL() == nil)
    }
}
