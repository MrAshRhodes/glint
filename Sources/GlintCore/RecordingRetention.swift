import AVFoundation
import CoreGraphics
import Foundation

/// A screen recording Glint kept in the Output folder.
public struct RetainedRecording: Equatable, Sendable {
    public let url: URL
    /// When the clip was kept; cleanup ages it from here.
    public let date: Date
    public let duration: TimeInterval
    public let pixelSize: CGSize
    /// Whether the pointer path and clicks recorded with the clip were kept next to it.
    public let hasPointerData: Bool

    public init(url: URL, date: Date, duration: TimeInterval, pixelSize: CGSize, hasPointerData: Bool) {
        self.url = url; self.date = date; self.duration = duration; self.pixelSize = pixelSize
        self.hasPointerData = hasPointerData
    }
}

public enum RecordingRetentionError: Error, Equatable, LocalizedError {
    /// Keeping recordings is off, or history is. Also thrown when either is turned off, or the Output folder
    /// changes, while a recording is still being stored; nothing is kept then.
    case disabled
    /// The recording could not be stored in the Output folder; nothing was kept.
    case writeFailed(String)
    /// No kept recording is left to reopen.
    case nothingKept
    /// The newest kept recording is gone or is no longer a playable video. Glint stopped tracking it and left the
    /// file alone.
    case unavailable(String)
    /// A working copy could not be made. The kept recording stays where it is and stays tracked.
    case copyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .disabled: return "Keeping screen recordings is turned off."
        case .writeFailed(let reason): return reason
        case .nothingKept: return "Glint has no kept recording left to reopen."
        case .unavailable(let name):
            return "\(name) is missing or is no longer a playable video, so Glint removed it from your kept recordings."
        case .copyFailed(let reason): return "A working copy of the recording could not be made: \(reason)"
        }
    }
}

extension OutputPaths {
    /// Unused URL for a kept screen recording in `Output/`: named like the screenshots there, ending in `.mp4`.
    /// Creates the directory.
    public func recordingURL(date: Date = Date()) -> URL? {
        guard let dir = outputDirectory else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = FileNaming.fileName(template: fileNameTemplate, date: date, timeZone: timeZone)
        return FileNaming.uniqueURL(directory: dir, baseName: name, ext: RecordingRetention.fileExtension)
    }
}

/// Keeps finished screen recordings reopenable, and expires the ones Glint kept itself.
///
/// This is the recording counterpart of `OutputRetention` and follows the same rules. Keeping is opt-in
/// (`AppPreferences.keepRecordings`) and needs `AppPreferences.saveHistory`. Kept clips go to the Output folder and
/// age out under the same `outputRetention` period as screenshots. They are tracked by their own hidden index,
/// `.glint-recording-index.json`, so only files listed there are reopened or removed: files you saved or exported
/// yourself, screenshots, `Raw/` captures and anything that was in the folder before you opted in are never touched.
/// A missing, corrupt or newer-versioned index reads as empty and is never used to delete anything.
///
/// What is kept is the original clip as it finished recording, before any trimming or styling, plus the pointer path
/// and clicks recorded with it (in a hidden `.glint-recording-presentation-<id>.json` next to the clip) so a pointer
/// that was recorded separately from the frames still shows when the clip is opened again.
///
/// Nothing Glint keeps is ever deleted outright. An expired clip goes to the Trash together with its pointer data
/// (a file named after the clip), and a copy in progress is staged in a folder the system provides on the Output
/// folder's volume, which the copy makes and removes itself: no file is ever removed because its name looks like
/// something Glint made.
///
/// Putting a clip and its pointer data back from the Trash (Finder's Put Back) brings the recording back. The index
/// remembers each recording that went to the Trash with which files its clip and pointer data were, by device and
/// inode, which a move to the Trash and back keeps. A recording is taken back, tracked as if it had just been kept,
/// only when those very files are back under their names (see `adoptRestored`). A copy, a file that merely looks like
/// the clip, or a clip put back without its pointer data is left alone; it waits for the rest. What is to be
/// remembered is saved before a file moves, and if that cannot be saved the file stays where it is. A clip that is put
/// back is protected from export at once (see `isKeptRecording(at:)`), before it is taken back.
///
/// Reopening never hands out the kept file: it opens a private copy (an instant clone on APFS) that the editor
/// owns and deletes when it closes, so editing, discarding or closing can never change or remove the kept original.
/// Exporting cannot replace it either: `RecordingExportFiles` refuses a destination that is, or is another way to
/// reach, a kept recording, and checks and writes under the index lock (see `performUnlessKept(at:_:)`), so a
/// recording that is being kept cannot take the destination in between.
///
/// Calls hit the disk (and `retain` copies a file), so make them off the main thread when you can.
/// Every method is thread-safe; the index is guarded by one lock shared by all instances in the process.
public final class RecordingRetention: @unchecked Sendable {
    public static let fileExtension = "mp4"
    static let indexFileName = ".glint-recording-index.json"
    static let indexVersion = 1
    static let presentationPrefix = ".glint-recording-presentation-"
    /// Recordings in the Trash that are still remembered, besides those whose pointer data has yet to follow them.
    static let maxTrashed = 100
    /// Largest index or pointer file that is read, so a damaged or hostile one can't exhaust memory.
    static let maxMetadataBytes = 64 * 1024 * 1024
    /// Guards every index. Tests hold it to stop a call at a known point.
    static let lock = NSRecursiveLock()

    private let preferences: AppPreferences
    private let now: @Sendable () -> Date
    private let moveToTrash: @Sendable (URL) throws -> Void
    private let activeFiles: OutputActiveFiles
    private let workingDirectory: URL

    /// Test seams. `afterStaging` runs, with the staged copy, once it is made and `retain` is about to take the lock;
    /// `beforeRemoval` runs when an expired file has passed its checks and cleanup is about to claim it for the Trash;
    /// `beforeIndexWrite` runs, with the index, before cleanup saves it, and can throw to make that save fail.
    var afterStaging: (@Sendable (URL) -> Void)?
    var beforeRemoval: (@Sendable (URL) -> Void)?
    var beforeIndexWrite: (@Sendable (Index) throws -> Void)?

    /// - Parameter workingDirectory: where `reopen` puts the private copy it hands to the editor.
    public init(preferences: AppPreferences, now: @escaping @Sendable () -> Date = { Date() },
                moveToTrash: @escaping @Sendable (URL) throws -> Void = { try OutputRetention.moveToSystemTrash($0) },
                activeFiles: OutputActiveFiles = .shared,
                workingDirectory: URL = FileManager.default.temporaryDirectory) {
        self.preferences = preferences
        self.now = now
        self.moveToTrash = moveToTrash
        self.activeFiles = activeFiles
        self.workingDirectory = workingDirectory
    }

    /// Finished recordings are kept.
    public var retainsRecordings: Bool { preferences.saveHistory && preferences.keepRecordings }
    /// Expired recordings are moved to the Trash.
    public var cleansUp: Bool { preferences.saveHistory && preferences.outputRetention != .forever }

    // MARK: - Tracking

    /// Copies the finished clip to the Output folder and tracks it. The clip itself is left where it is.
    /// Throws `.disabled` and keeps nothing if keeping is turned off, or the Output folder changes, before the
    /// copy is in place.
    public func retain(_ video: RecordedVideo) throws -> RetainedRecording {
        guard retainsRecordings else { throw RecordingRetentionError.disabled }
        let paths = preferences.outputPaths
        guard let directory = paths.outputDirectory else { throw RecordingRetentionError.disabled }
        guard RecordingProjectState.isValid(duration: video.duration, pixelSize: video.pixelSize), video.duration > 0 else {
            throw RecordingRetentionError.writeFailed("The recording has no usable length or size.")
        }
        // Like a project, copy the clip itself even if the editor was handed a symlink to it.
        let source = video.url.resolvingSymlinksInPath()
        guard case .present(let sourceStamp) = Self.probe(source), sourceStamp.isRegularFile else {
            throw RecordingRetentionError.writeFailed("The recording file is no longer there.")
        }

        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw RecordingRetentionError.writeFailed(error.localizedDescription)
        }

        // The copy is made outside the lock: it can take a while when the Output folder is on another volume. It is
        // staged in a folder made for this call and removed by it, so nothing already on disk is ever touched.
        let stagingFolder = try Self.makeStagingFolder(on: directory)
        defer { try? fileManager.removeItem(at: stagingFolder) }
        let staging = stagingFolder.appendingPathComponent("Recording.\(Self.fileExtension)", isDirectory: false)
        do {
            try fileManager.copyItem(at: source, to: staging)
        } catch {
            throw RecordingRetentionError.writeFailed(error.localizedDescription)
        }
        afterStaging?(staging)

        return try whileKeeping(in: directory) {
            let date = now()
            let url = try Self.moveIntoPlace(staging) { paths.recordingURL(date: date) }
            let id = UUID()
            var sidecar: URL?
            do {
                guard case .present(let stamp) = Self.probe(url), stamp.isRegularFile,
                      Self.isBareFileName(url.lastPathComponent) else {
                    throw RecordingRetentionError.writeFailed("The recording could not be stored in the Output folder.")
                }
                if let presentation = video.presentation {
                    let target = Self.presentationURL(id: id, in: directory)
                    sidecar = target
                    try JSONEncoder().encode(presentation).write(to: target, options: .atomic)
                }
                let entry = Entry(id: id, fileName: url.lastPathComponent, date: date, duration: video.duration,
                                  width: Int(video.pixelSize.width), height: Int(video.pixelSize.height),
                                  size: stamp.size, modified: stamp.modified, hasPresentation: video.presentation != nil)
                var index = Self.readIndex(in: directory)
                // A name that an entry whose file is gone still holds now belongs to this clip; that entry's
                // pointer data goes to the Trash.
                for replaced in index.entries where replaced.fileName == entry.fileName {
                    _ = trashPresentation(of: replaced, in: directory)
                }
                index.entries.removeAll { $0.fileName == entry.fileName }
                index.entries.append(entry)
                try Self.writeIndex(index, in: directory)
                return Self.recording(for: entry, in: directory)
            } catch {
                // An untracked file could never be reopened or expire, so don't leave one behind. Both were made
                // by this call a moment ago.
                try? fileManager.removeItem(at: url)
                if let sidecar { try? fileManager.removeItem(at: sidecar) }
                if let error = error as? RecordingRetentionError { throw error }
                throw RecordingRetentionError.writeFailed(error.localizedDescription)
            }
        }
    }

    /// The newest tracked recording that still exists in the current Output folder, ignoring symlinks and anything
    /// that is not a regular file. Recordings that were put back from the Trash are taken back first (see
    /// `adoptRestored`), and entries whose file is gone are dropped from the index. Not gated by `retainsRecordings`:
    /// recordings that were already kept stay reopenable after keeping is turned off.
    public func latest() -> RetainedRecording? {
        guard let directory = preferences.outputPaths.outputDirectory else { return nil }
        return Self.lock.withLock {
            newestAvailable(in: directory).map { Self.recording(for: $0.entry, in: directory) }
        }
    }

    /// Stops tracking `url`. The recording itself is left alone, and its pointer data goes to the Trash.
    public func discard(_ url: URL) {
        guard url.isFileURL else { return }
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        Self.lock.withLock {
            var index = Self.readIndex(in: directory)
            let dropped = index.entries.filter { $0.fileName == name }
            guard !dropped.isEmpty else { return }
            index.entries.removeAll { $0.fileName == name }
            try? Self.writeIndex(index, in: directory)
            dropped.forEach { _ = trashPresentation(of: $0, in: directory) }
        }
    }

    // MARK: - Reopening

    /// Makes a private working copy of the newest kept recording for the editor: a clone on APFS, a copy elsewhere.
    /// The file is checked on the copy, so it is the copy that gets measured and opened. The result is a temporary
    /// clip the editor deletes when it closes (`deletesFileOnClose`); the kept original is never opened or changed.
    ///
    /// The pointer data comes back only if the kept file is still exactly what Glint wrote. If it changed, it is
    /// opened as the video it is now, without it.
    /// - Throws: `.nothingKept`; `.unavailable` when the file is not a playable video (it is then untracked but not
    ///   deleted); `.copyFailed` when the copy could not be made (the recording stays tracked).
    public func reopen() async throws -> RecordedVideo {
        guard let claim = claimLatest() else { throw RecordingRetentionError.nothingKept }
        defer { activeFiles.end(claim.url) }
        let name = claim.entry.fileName

        let fileManager = FileManager.default
        let copy = workingDirectory.appendingPathComponent("Glint Recording \(UUID().uuidString).\(Self.fileExtension)",
                                                           isDirectory: false)
        do {
            try fileManager.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
            try fileManager.copyItem(at: claim.url, to: copy)
        } catch {
            try? fileManager.removeItem(at: copy)
            if case .missing = Self.probe(claim.url) {
                discard(claim.url)
                throw RecordingRetentionError.unavailable(name)
            }
            throw RecordingRetentionError.copyFailed(error.localizedDescription)
        }

        let measured: Measured?
        do {
            measured = try await Self.measure(copy)
        } catch {
            try? fileManager.removeItem(at: copy)
            throw error
        }
        guard let measured else {
            try? fileManager.removeItem(at: copy)
            discard(claim.url)
            throw RecordingRetentionError.unavailable(name)
        }

        var presentation: PresentationCapture?
        let entry = claim.entry
        let unchanged = claim.stamp.size == entry.size && claim.stamp.modified == entry.modified
            && Int(measured.pixelSize.width) == entry.width && Int(measured.pixelSize.height) == entry.height
        if entry.hasPresentation, unchanged {
            presentation = Self.readPresentation(of: entry, in: claim.directory)
        }
        return RecordedVideo(url: copy, duration: measured.duration, pixelSize: measured.pixelSize,
                             deletesFileOnClose: true, presentation: presentation)
    }

    // MARK: - Cleanup

    /// Moves expired tracked recordings to the Trash, each with its pointer data. A recording expires when its date
    /// is before now minus the retention period, so one exactly at the cutoff is kept. Only tracked regular files
    /// directly inside the current Output folder are considered. Files in use are skipped, and files that changed
    /// since Glint kept them are untracked instead of deleted. The file is looked at again once it is claimed and
    /// taken to the Trash right then, so one that was swapped for another file in between (an export that replaced
    /// it, say) is left alone and untracked. A file that cannot be trashed stays tracked and is listed in `failures`.
    /// A clip that went to the Trash is remembered there so that putting it back restores it (see `adoptRestored`);
    /// its pointer data follows it, and data that cannot be moved to the Trash stays in the Output folder, is listed
    /// in `failures` and is tried again at every pass. Recordings that were put back are taken back at the end of a pass.
    /// Does nothing unless `cleansUp`, which also means a recording is never removed while history is off.
    public func cleanUp() -> OutputCleanupReport {
        var report = OutputCleanupReport()
        guard let start = cleanupTarget() else { return report }
        let expired = Self.lock.withLock {
            Self.readIndex(in: start.directory).entries.filter { $0.date < start.cutoff }.map(\.fileName)
        }
        for name in expired {
            // Each file is judged and removed under the lock on fresh state, so a settings change or a reopen in
            // progress is respected and other callers wait for at most one Trash operation.
            let proceed = Self.lock.withLock { () -> Bool in
                guard let target = cleanupTarget(), Self.isSameFolder(target.directory, start.directory) else { return false }
                var index = Self.readIndex(in: target.directory)
                guard let position = index.entries.firstIndex(where: { $0.fileName == name }),
                      index.entries[position].date < target.cutoff else { return true }
                let entry = index.entries[position]
                let url = Self.fileURL(name, in: target.directory)

                /// Stops tracking the entry once its pointer data is in the Trash (or there was none). If the data
                /// can't be moved, or the index can't be saved, the entry stays, so the next pass tries again.
                func untrack() -> Bool {
                    if let error = trashPresentation(of: entry, in: target.directory) {
                        report.failures.append("\(name): its pointer data could not be moved to the Trash: \(error.localizedDescription)")
                        return false
                    }
                    index.entries.remove(at: position)
                    do {
                        try write(index, in: target.directory)
                    } catch {
                        report.failures.append("\(name): Glint could not save its record of the recording: \(error.localizedDescription)")
                        return false
                    }
                    return true
                }

                /// The index as it is once the clip is in the Trash: the entry becomes a remembered recording there, so
                /// that putting the clip back restores it. Its pointer data follows it to the Trash right after the loop
                /// (`finishTrashing`), and again at each later pass if that can't be done.
                func remembering(clip identity: FileIdentity) -> Index {
                    let hidden = Self.presentationURL(id: entry.id, in: target.directory)
                    let pointer = entry.hasPresentation ? Self.regularFileIdentity(hidden) : nil
                    let tombstone = Trashed(entry: entry, clip: identity,
                                            pointer: pointer.map { Trashed.Pointer(identity: $0, trashedAs: nil) }, date: now())
                    var remembered = index
                    remembered.entries.removeAll { $0.id == entry.id }
                    remembered.trashed = Self.pruned(remembered.trashed + [tombstone])
                    return remembered
                }

                switch Self.probe(url) {
                case .unavailable:
                    break
                case .missing:
                    _ = untrack()
                case .present(let stamp):
                    if stamp.isRegularFile && stamp.size == entry.size && stamp.modified == entry.modified {
                        let identity = Self.identity(of: url)
                        beforeRemoval?(url)
                        var swapped = false, entombed = false
                        var saveFailure: Error?
                        do {
                            // The in-use check, the second look and the move are one step: a reopen or an export
                            // cannot claim the file in between, and one that already holds a claim is skipped.
                            let ran = try activeFiles.removeUnlessActive(url) {
                                guard Self.probe(url) == .present(stamp), Self.identity(of: url) == identity else {
                                    swapped = true
                                    return
                                }
                                guard let clip = identity else {
                                    try moveToTrash(url)
                                    return
                                }
                                // What is to be remembered is saved before the file moves, so that whatever happens
                                // next it is recognised when it is put back. If it can't be saved the file stays.
                                let remembered = remembering(clip: clip)
                                do {
                                    try write(remembered, in: target.directory)
                                } catch {
                                    saveFailure = error
                                    return
                                }
                                do {
                                    try moveToTrash(url)
                                } catch let trashError {
                                    // It stays where it is, so the index goes back to what it was. If that can't be
                                    // saved either, the recording is taken back from its files at the next look.
                                    do {
                                        try write(index, in: target.directory)
                                    } catch {
                                        report.failures.append("\(name): Glint could not save its record of the recording: \(error.localizedDescription)")
                                    }
                                    throw trashError
                                }
                                index = remembered
                                entombed = true
                            }
                            if let saveFailure {
                                report.failures.append("\(name): it was left where it is, because Glint could not save its record of it: \(saveFailure.localizedDescription)")
                            } else if !ran {
                                report.skippedActive.append(url)
                            } else if swapped {
                                if untrack() { report.untracked.append(url) }
                            } else {
                                report.removed.append(url)
                                if !entombed { _ = untrack() }
                            }
                        } catch {
                            report.failures.append("\(name): \(error.localizedDescription)")
                        }
                    } else if activeFiles.contains(url) {
                        report.skippedActive.append(url)
                    } else if untrack() {
                        report.untracked.append(url)
                    }
                }
                return true
            }
            if !proceed { break }
        }
        Self.lock.withLock {
            guard let target = cleanupTarget(), Self.isSameFolder(target.directory, start.directory) else { return }
            finishTrashing(in: target.directory, report: &report)
        }
        return report
    }

    /// Moves pointer data that could not follow its recording to the Trash there now. A recording that was put back
    /// before that is taken back first, as it is, with its pointer data where it still is. Call under the lock.
    ///
    /// The name the pointer data will have in the Trash is saved before it is renamed and moved, so putting it back
    /// is recognised whatever happens next; if that can't be saved it stays where it is. One that can't be moved is
    /// waiting again. Pointer data that is not where it was kept is left alone, and nothing remembered about it is
    /// cleared on the strength of that.
    private func finishTrashing(in directory: URL, report: inout OutputCleanupReport) {
        var index = Self.readIndex(in: directory)
        if adoptRestored(into: &index, in: directory) {
            // Nothing is lost if this can't be saved: the recording is taken back from its files again next time.
            try? write(index, in: directory)
        }
        for position in index.trashed.indices where index.trashed[position].isPointerPending {
            let entry = index.trashed[position].entry
            let hidden = Self.presentationURL(id: entry.id, in: directory)
            guard let pointer = index.trashed[position].pointer, Self.regularFileIdentity(hidden) == pointer.identity else { continue }
            let target = Self.pointerDataURL(for: entry, in: directory)
            var intended = index
            intended.trashed[position].pointer?.trashedAs = target.lastPathComponent
            do {
                try write(intended, in: directory)
            } catch {
                report.failures.append("\(entry.fileName): its pointer data stays where it is, because Glint could not save its record of it: \(error.localizedDescription)")
                continue
            }
            index = intended
            guard case .failed(let error) = trashPointerData(of: entry, in: directory, named: target) else { continue }
            report.failures.append("\(entry.fileName): its pointer data could not be moved to the Trash: \(error.localizedDescription)")
            // Back where it was it is waiting again. If it is not back there, the name that was saved is what finds it.
            guard Self.regularFileIdentity(hidden) == pointer.identity else { continue }
            var waiting = index
            waiting.trashed[position].pointer?.trashedAs = nil
            do {
                try write(waiting, in: directory)
                index = waiting
            } catch {
                report.failures.append("\(entry.fileName): Glint could not save its record of its pointer data: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Internals

    struct Entry: Codable, Equatable {
        /// Names the pointer data file, so a kept clip and its data can't be mixed up.
        var id: UUID
        /// Bare name of an `.mp4` directly inside the folder that holds the index.
        var fileName: String
        var date: Date
        /// The clip's length and size as the recorder measured them.
        var duration: Double
        var width: Int
        var height: Int
        /// File size and modification time (nanoseconds since 1970) as they were when Glint kept the file.
        var size: Int64
        var modified: Int64
        var hasPresentation: Bool

        /// Whether a decoded entry can be trusted: a safe name and measurements the editor could open.
        var isValid: Bool {
            RecordingRetention.isBareFileName(fileName) && date.timeIntervalSince1970.isFinite && size >= 0
                && duration > 0 && RecordingProjectState.isValid(duration: duration,
                                                                 pixelSize: CGSize(width: width, height: height))
        }
    }

    struct Index: Codable, Equatable {
        var version = RecordingRetention.indexVersion
        var entries: [Entry] = []
        /// Recordings that went to the Trash and can be recognised when they are put back.
        var trashed: [Trashed] = []

        init(entries: [Entry] = [], trashed: [Trashed] = []) {
            self.entries = entries
            self.trashed = trashed
        }

        private enum CodingKeys: String, CodingKey { case version, entries, trashed }

        /// One damaged entry is dropped instead of making every other kept recording unreadable, and damaged
        /// remembered recordings never hide the kept ones.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            entries = try container.decodeIfPresent([Lossy<Entry>].self, forKey: .entries)?.compactMap(\.value) ?? []
            trashed = (try? container.decodeIfPresent([Lossy<Trashed>].self, forKey: .trashed))?.compactMap(\.value) ?? []
        }
    }

    /// A recording that expired and went to the Trash, remembered so that putting it back brings it back (see
    /// `adoptRestored`). Glint only ever moves what is here; nothing about it is deleted.
    struct Trashed: Codable, Equatable {
        /// The recording as it was kept. Its `fileName` is the name it has again once it is put back.
        var entry: Entry
        /// Which file the clip was. Only that very file, found under that name, counts as the clip put back.
        var clip: FileIdentity
        /// The pointer data kept with it, when some is left to wait for.
        var pointer: Pointer?
        /// When it went to the Trash; the oldest are forgotten first.
        var date: Date

        struct Pointer: Codable, Equatable {
            var identity: FileIdentity
            /// What it is called in the Trash, which is its name again once put back. Nil while it could not be moved
            /// to the Trash yet and is still in the Output folder under its hidden name.
            var trashedAs: String?
        }

        var isValid: Bool {
            guard entry.isValid else { return false }
            guard let name = pointer?.trashedAs else { return true }
            // Only its own hidden name can carry Glint's prefix, so a remembered recording can't claim another one's data.
            let hiddenName = RecordingRetention.presentationURL(id: entry.id, in: URL(fileURLWithPath: "/")).lastPathComponent
            return RecordingRetention.isPointerDataName(name)
                && (!name.hasPrefix(RecordingRetention.presentationPrefix) || name == hiddenName)
        }

        /// Whether the pointer data still has to be moved to the Trash.
        var isPointerPending: Bool { pointer.map { $0.trashedAs == nil } ?? false }
    }

    private struct Lossy<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct Claim {
        let entry: Entry
        let stamp: OutputRetention.FileStamp
        let directory: URL
        var url: URL { RecordingRetention.fileURL(entry.fileName, in: directory) }
    }

    struct Measured: Equatable {
        var duration: TimeInterval
        var pixelSize: CGSize
    }

    static func indexURL(in directory: URL) -> URL {
        directory.appendingPathComponent(indexFileName, isDirectory: false)
    }

    static func presentationURL(id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(presentationPrefix)\(id.uuidString).json", isDirectory: false)
    }

    /// The folder's index. Missing, corrupt, oversized and newer-versioned files read as empty, entries that are
    /// damaged or whose name could point outside the folder are dropped, and a name or id listed twice keeps its
    /// last entry. Remembered recordings in the Trash are checked the same way and capped (see `pruned`).
    static func readIndex(in directory: URL) -> Index {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = readBounded(indexURL(in: directory)),
              let decoded = try? decoder.decode(Index.self, from: data), decoded.version == indexVersion else { return Index() }
        var names = Set<String>(), ids = Set<UUID>()
        var entries: [Entry] = []
        // Walking backwards keeps the last of any duplicates.
        for entry in decoded.entries.reversed() where entry.isValid {
            guard names.insert(entry.fileName).inserted, ids.insert(entry.id).inserted else { continue }
            entries.append(entry)
        }
        var trashed: [Trashed] = []
        for tombstone in decoded.trashed.reversed() where tombstone.isValid {
            guard ids.insert(tombstone.entry.id).inserted else { continue }
            trashed.append(tombstone)
        }
        return Index(entries: entries.reversed(), trashed: pruned(trashed.reversed()))
    }

    /// `trashed` without the oldest ones beyond `maxTrashed`. Those whose pointer data has yet to follow them to the
    /// Trash are never dropped, and the order of the rest is kept.
    static func pruned(_ trashed: [Trashed]) -> [Trashed] {
        let newest = trashed.enumerated().filter { !$0.element.isPointerPending }
            .sorted { ($0.element.date, $0.offset) > ($1.element.date, $1.offset) }
            .prefix(maxTrashed).map(\.offset)
        let keep = Set(newest)
        return trashed.enumerated().filter { $0.element.isPointerPending || keep.contains($0.offset) }.map(\.element)
    }

    static func writeIndex(_ index: Index, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(index).write(to: indexURL(in: directory), options: .atomic)
    }

    /// Saves `index` in `directory`, unless a test makes it fail.
    private func write(_ index: Index, in directory: URL) throws {
        try beforeIndexWrite?(index)
        try Self.writeIndex(index, in: directory)
    }

    /// The pointer data kept with `entry`, or nil when there is none, it is damaged or it is too large.
    static func readPresentation(of entry: Entry, in directory: URL) -> PresentationCapture? {
        readBounded(presentationURL(id: entry.id, in: directory)).flatMap { try? JSONDecoder().decode(PresentationCapture.self, from: $0) }
    }

    /// How moving pointer data to the Trash went.
    private enum PointerTrashing {
        /// There was none to move.
        case nothing
        /// It is in the Trash.
        case trashed
        /// It could not be moved and is where it was, or, if it could not even be put back there, under its new name.
        case failed(Error)
    }

    /// What pointer data is called once it is renamed after its clip, on its way to the Trash: an unused name.
    private static func pointerDataURL(for entry: Entry, in directory: URL) -> URL {
        FileNaming.uniqueURL(directory: directory,
                             baseName: "\((entry.fileName as NSString).deletingPathExtension) pointer data",
                             ext: "json", fileManager: .default)
    }

    /// Moves the pointer data kept with `entry` to the Trash, never deleting it. It is renamed after the clip first, so
    /// that it can be found next to the clip in the Trash and the two can be put back together. `named` is the name it
    /// gets; one that is saved first must be passed, so that what was saved is what is used.
    private func trashPointerData(of entry: Entry, in directory: URL, named: URL? = nil) -> PointerTrashing {
        guard entry.hasPresentation else { return .nothing }
        let hidden = Self.presentationURL(id: entry.id, in: directory)
        guard case .present(let stamp) = Self.probe(hidden), stamp.isRegularFile else { return .nothing }
        let fileManager = FileManager.default
        let named = named ?? Self.pointerDataURL(for: entry, in: directory)
        let renamed = (try? fileManager.moveItem(at: hidden, to: named)) != nil
        let target = renamed ? named : hidden
        do {
            try moveToTrash(target)
            return .trashed
        } catch {
            if renamed { try? fileManager.moveItem(at: named, to: hidden) }
            return .failed(error)
        }
    }

    /// Moves the pointer data kept with `entry` to the Trash. Returns nil once it is there (or there was none) and the
    /// error if it could not be moved, in which case it stays where it was.
    private func trashPresentation(of entry: Entry, in directory: URL) -> Error? {
        if case .failed(let error) = trashPointerData(of: entry, in: directory) { return error }
        return nil
    }

    private static func readBounded(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxMetadataBytes + 1), data.count <= maxMetadataBytes else { return nil }
        return data
    }

    /// A plain `.mp4` file name: no path, not one of Glint's own hidden files, so an index can never make cleanup
    /// or reopen reach anything but a clip next to it.
    static func isBareFileName(_ name: String) -> Bool {
        OutputRetention.isBareFileName(name) && name != indexFileName && !name.hasPrefix(presentationPrefix)
            && (name as NSString).pathExtension.lowercased() == fileExtension
    }

    /// A plain `.json` file name that is not Glint's index: what pointer data is called in the Trash, or, when it
    /// could not be renamed first, its hidden name.
    static func isPointerDataName(_ name: String) -> Bool {
        OutputRetention.isBareFileName(name) && name != indexFileName && (name as NSString).pathExtension.lowercased() == "json"
    }

    private static func fileURL(_ name: String, in directory: URL) -> URL {
        directory.appendingPathComponent(name, isDirectory: false)
    }

    private static func recording(for entry: Entry, in directory: URL) -> RetainedRecording {
        RetainedRecording(url: fileURL(entry.fileName, in: directory), date: entry.date, duration: entry.duration,
                          pixelSize: CGSize(width: entry.width, height: entry.height), hasPointerData: entry.hasPresentation)
    }

    /// Newest first; of two entries with the same date the one added later wins.
    private static func newestFirst(_ entries: [Entry]) -> [Entry] {
        entries.enumerated().sorted { ($0.element.date, $0.offset) > ($1.element.date, $1.offset) }.map(\.element)
    }

    /// The newest tracked entry whose file is a regular file, after taking back what was put back from the Trash (see
    /// `adoptRestored`). Entries whose file is gone are dropped once their pointer data is in the Trash; one whose data
    /// can't be moved stays, and is tried again. Call under the lock.
    private func newestAvailable(in directory: URL) -> (entry: Entry, stamp: OutputRetention.FileStamp)? {
        var index = Self.readIndex(in: directory)
        var changed = adoptRestored(into: &index, in: directory)
        var missing: [Entry] = []
        var found: (entry: Entry, stamp: OutputRetention.FileStamp)?
        for entry in Self.newestFirst(index.entries) {
            switch Self.probe(Self.fileURL(entry.fileName, in: directory)) {
            case .missing: missing.append(entry)
            case .present(let stamp) where stamp.isRegularFile: found = (entry, stamp)
            case .present, .unavailable: break
            }
            if found != nil { break }
        }
        let released = Set(missing.filter { trashPresentation(of: $0, in: directory) == nil }.map(\.fileName))
        if !released.isEmpty {
            index.entries.removeAll { released.contains($0.fileName) }
            changed = true
        }
        if changed { try? Self.writeIndex(index, in: directory) }
        return found
    }

    /// Takes back the recordings that were put back from the Trash. Each recording that expired is remembered in the
    /// index with which files its clip and its pointer data were, and it is taken back only when those very files are
    /// back under their names: a file that merely looks like the clip, a copy of it, or another file under its name is
    /// left alone. A recording is taken back only when everything that went to the Trash with it is back, so a clip
    /// that is put back alone waits for its pointer data. It is then tracked again as if it had just been kept: it
    /// expires from now on, and its pointer data is where reopening reads it. Nothing is deleted or enrolled that was
    /// not Glint's. Returns whether `index` changed; call under the lock.
    private func adoptRestored(into index: inout Index, in directory: URL) -> Bool {
        guard !index.trashed.isEmpty else { return false }
        var changed = false
        // Oldest first, so of several put back at once the newest recording is the one Reopen Last Video opens.
        let oldestFirst = index.trashed.enumerated()
            .sorted { ($0.element.entry.date, $0.offset) < ($1.element.entry.date, $1.offset) }.map(\.element)
        for tombstone in oldestFirst {
            guard let entry = restoredEntry(for: tombstone, in: directory, tracked: index.entries) else { continue }
            index.entries.append(entry)
            index.trashed.removeAll { $0.entry.id == tombstone.entry.id }
            changed = true
        }
        return changed
    }

    /// The entry to track again for `tombstone`, or nil while its files are not all back. The pointer data is moved
    /// back under its hidden name from the name it was put back under.
    private func restoredEntry(for tombstone: Trashed, in directory: URL, tracked: [Entry]) -> Entry? {
        var entry = tombstone.entry
        guard !tracked.contains(where: { $0.id == entry.id || $0.fileName == entry.fileName }) else { return nil }
        guard let stamp = Self.clipBack(for: tombstone, in: directory),
              stamp.size == entry.size, stamp.modified == entry.modified else { return nil }
        entry.hasPresentation = false
        if let pointer = tombstone.pointer {
            let hidden = Self.presentationURL(id: entry.id, in: directory)
            if Self.regularFileIdentity(hidden) == pointer.identity {
                entry.hasPresentation = true
            } else if let name = pointer.trashedAs {
                // Not put back yet, or not as the same file: the recording waits.
                let back = Self.fileURL(name, in: directory)
                guard Self.regularFileIdentity(back) == pointer.identity,
                      (try? FileManager.default.moveItem(at: back, to: hidden)) != nil else { return nil }
                entry.hasPresentation = true
            }
            // Otherwise it never left the Output folder and is gone from there: the clip comes back without it.
        }
        entry.date = now()
        return entry
    }

    /// Picks the newest available recording and marks it in use before cleanup can look at it again, so it cannot
    /// be moved to the Trash while it is being copied. The caller ends the claim.
    private func claimLatest() -> Claim? {
        guard let directory = preferences.outputPaths.outputDirectory else { return nil }
        return Self.lock.withLock {
            guard let found = newestAvailable(in: directory) else { return nil }
            let claim = Claim(entry: found.entry, stamp: found.stamp, directory: directory)
            activeFiles.begin(claim.url)
            return claim
        }
    }

    /// Looks at `url` itself without following a symlink.
    private static func probe(_ url: URL) -> OutputRetention.FileProbe { OutputRetention.probe(url) }

    /// Which file is at a path, by device and inode and without following a symlink.
    struct FileIdentity: Codable, Equatable {
        var device: Int64
        var inode: UInt64
    }

    static func identity(of url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return FileIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// The identity of the regular file at `url`; nil when there is none, or it is a symlink, a folder or anything else.
    private static func regularFileIdentity(_ url: URL) -> FileIdentity? {
        guard case .present(let stamp) = probe(url), stamp.isRegularFile else { return nil }
        return identity(of: url)
    }

    /// How the clip of `tombstone` looks if it is back under its name: the very file that went to the Trash, found by
    /// device and inode, as a regular file. Nil for anything else under that name, such as a copy or another file.
    private static func clipBack(for tombstone: Trashed, in directory: URL) -> OutputRetention.FileStamp? {
        let clip = fileURL(tombstone.entry.fileName, in: directory)
        guard case .present(let stamp) = probe(clip), stamp.isRegularFile, identity(of: clip) == tombstone.clip else { return nil }
        return stamp
    }

    /// Whether `url` is, or is another way to reach, a recording Glint keeps: the same path through a symlink or a
    /// folder alias, the file under a differently cased name, or a hard link to it in the same folder. It is decided
    /// from the index in the folder the path really leads to, so it needs no preferences and holds wherever the Output
    /// folder is. A tracked name counts even while its file is gone, so an export cannot take the name over before
    /// Glint has let go of it.
    ///
    /// A recording that was put back from the Trash counts as soon as it is back, before Glint takes it back (see
    /// `adoptRestored`): the very file that went to the Trash, found by the identity remembered for it, and the ways
    /// to reach it. Another file under its name, or its name while it is still in the Trash, is not a kept recording's.
    static func isKeptRecording(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        let directory = target.deletingLastPathComponent()
        return lock.withLock {
            let index = readIndex(in: directory)
            guard !index.entries.isEmpty || !index.trashed.isEmpty else { return false }
            let targetFile = identity(of: target)
            let tracked = index.entries.contains { entry in
                let kept = fileURL(entry.fileName, in: directory)
                if kept.path == target.path { return true }
                guard let targetFile, case .present(let stamp) = probe(kept), stamp.isRegularFile else { return false }
                return identity(of: kept) == targetFile
            }
            return tracked || index.trashed.contains { tombstone in
                guard clipBack(for: tombstone, in: directory) != nil else { return false }
                return fileURL(tombstone.entry.fileName, in: directory).path == target.path || targetFile == tombstone.clip
            }
        }
    }

    /// Runs `body` unless `url` is a kept recording (see `isKeptRecording(at:)`), and returns whether it ran. The index
    /// lock is held from the check to the end of `body`, so no recording can be stored at `url` in between: whatever
    /// `body` writes there could not have replaced one. Keep `body` short; every kept recording waits behind it.
    static func performUnlessKept(at url: URL, _ body: () throws -> Void) rethrows -> Bool {
        try lock.withLock {
            guard !isKeptRecording(at: url) else { return false }
            try body()
            return true
        }
    }

    private static func isSameFolder(_ a: URL, _ b: URL) -> Bool { OutputRetention.isSameFolder(a, b) }

    /// The Output folder and expiry cutoff for the current preferences; nil when cleanup is off.
    private func cleanupTarget() -> (directory: URL, cutoff: Date)? {
        guard cleansUp, let days = preferences.outputRetention.days,
              let directory = preferences.outputPaths.outputDirectory else { return nil }
        return (directory, now().addingTimeInterval(-Double(days) * 86_400))
    }

    /// Whether `directory` is the Output folder in the current preferences.
    private func isOutputFolder(_ directory: URL) -> Bool {
        preferences.outputPaths.outputDirectory.map { Self.isSameFolder($0, directory) } ?? false
    }

    /// Runs `body` under the index lock if recordings are still kept and `directory` is still the Output folder, and
    /// throws `.disabled` if not. Copying takes a while, so the user may have changed either meanwhile.
    private func whileKeeping<T>(in directory: URL, _ body: () throws -> T) throws -> T {
        try Self.lock.withLock {
            guard retainsRecordings, isOutputFolder(directory) else { throw RecordingRetentionError.disabled }
            return try body()
        }
    }

    /// Moves `staging` to the first unused URL that `nextURL` offers. An existing file is never replaced.
    private static func moveIntoPlace(_ staging: URL, nextURL: () -> URL?) throws -> URL {
        guard var url = nextURL() else { throw RecordingRetentionError.disabled }
        for _ in 0..<5 {
            do {
                // `moveItem` refuses to replace an existing file.
                try FileManager.default.moveItem(at: staging, to: url)
                return url
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                guard let next = nextURL() else { throw RecordingRetentionError.disabled }
                url = next
            } catch {
                throw RecordingRetentionError.writeFailed(error.localizedDescription)
            }
        }
        throw RecordingRetentionError.writeFailed("No unused file name was available in the Output folder.")
    }

    /// A new, empty folder on the Output folder's volume to stage a copy in, so that putting the copy in place is a
    /// rename. The system makes it for this call alone, and the call removes it.
    private static func makeStagingFolder(on directory: URL) throws -> URL {
        do {
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: directory, create: true)
        } catch {
            throw RecordingRetentionError.writeFailed(error.localizedDescription)
        }
    }

    /// The clip's length and oriented pixel size if it is a playable video Glint could edit, else nil.
    static func measure(_ url: URL) async throws -> Measured? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0,
                  let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let oriented = natural.applying(transform)
            let size = CGSize(width: abs(oriented.width).rounded(), height: abs(oriented.height).rounded())
            guard RecordingProjectState.isValid(duration: duration.seconds, pixelSize: size) else { return nil }
            return Measured(duration: duration.seconds, pixelSize: size)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}
