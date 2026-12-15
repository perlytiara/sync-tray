import Foundation

protocol LogWatcherDelegate: AnyObject {
    func logWatcher(_ watcher: LogWatcher, didReceiveNewLines lines: [String])
}

final class LogWatcher {
    private var logPath: String
    /// Profile name for telemetry attribution (set by SyncManager)
    var profileName: String = ""
    private var fileHandle: FileHandle?
    private var source: DispatchSourceFileSystemObject?
    private var lastReadPosition: UInt64 = 0
    private var lineBuffer: String = ""  // Buffer for partial lines between reads
    private var lastKnownInode: UInt64 = 0  // Track file inode to detect file replacement

    // Polling fallback for reliability
    private var pollTimer: DispatchSourceTimer?
    private var isActivelySyncing: Bool = false
    private let pollQueue = DispatchQueue(label: "com.synctray.logwatcher.poll", qos: .utility)
    private static let heartbeatInterval: TimeInterval = 5.0
    private static let activePollingInterval: TimeInterval = 2.5

    weak var delegate: LogWatcherDelegate?

    init(logPath: String) {
        self.logPath = logPath
    }

    func updateLogPath(_ path: String) {
        stopWatching()
        self.logPath = path
        startWatching()
    }

    func startWatching() {
        stopWatching()
        lineBuffer = ""  // Reset buffer on start
        lastKnownInode = 0  // Reset inode tracking

        // Create log file and directory if they don't exist
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: logPath) {
            let directory = (logPath as NSString).deletingLastPathComponent
            try? fileManager.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            fileManager.createFile(atPath: logPath, contents: nil)
        }

        guard let handle = FileHandle(forReadingAtPath: logPath) else {
            print("Failed to open log file: \(logPath)")
            return
        }

        fileHandle = handle

        // Seek to end to only watch new content
        handle.seekToEndOfFile()
        lastReadPosition = handle.offsetInFile

        // Store initial inode
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logPath) {
            lastKnownInode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }

        let fd = handle.fileDescriptor
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.extend, .write, .rename, .delete],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            self?.handleFileChange()
        }

        source.setCancelHandler { [weak self] in
            self?.fileHandle?.closeFile()
            self?.fileHandle = nil
        }

        self.source = source
        source.resume()

        // Start polling fallback timer
        startPollTimer()

        // Read recent content for context (last 50 lines)
        readRecentLines(count: 50)
    }

    func stopWatching() {
        pollTimer?.cancel()
        pollTimer = nil
        source?.cancel()
        source = nil
        fileHandle?.closeFile()
        fileHandle = nil
        lineBuffer = ""  // Clear buffer on stop
    }

    /// Reopen the log file after it has been replaced (e.g., by atomic write during truncation)
    private func reopenFile() {
        // Cancel current DispatchSource
        source?.cancel()
        source = nil

        // Close current file handle
        fileHandle?.closeFile()
        fileHandle = nil

        // Reset state
        lineBuffer = ""
        lastReadPosition = 0
        lastKnownInode = 0

        // Reopen file
        guard let handle = FileHandle(forReadingAtPath: logPath) else {
            SyncTraySettings.debugLog("LogWatcher: Failed to reopen file: \(logPath)")
            return
        }
        fileHandle = handle

        // Seek to end (only want new content going forward)
        handle.seekToEndOfFile()
        lastReadPosition = handle.offsetInFile

        // Store new inode
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logPath) {
            lastKnownInode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }

        // Create new DispatchSource
        let fd = handle.fileDescriptor
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.extend, .write, .rename, .delete],
            queue: .main
        )

        newSource.setEventHandler { [weak self] in
            self?.handleFileChange()
        }

        newSource.setCancelHandler { [weak self] in
            self?.fileHandle?.closeFile()
            self?.fileHandle = nil
        }

        source = newSource
        newSource.resume()

        SyncTraySettings.debugLog("LogWatcher: Successfully reopened file with new inode \(lastKnownInode)")
        TelemetryService.shared.recordLogWatcherRecovery(reason: "file_replaced", profileName: profileName)
    }

    /// Deliver whatever the log has gained since the last read, right now, instead of waiting
    /// for the next file event or poll. For a caller about to change how it reads this log's
    /// lines — an abort finishing — so every line written before that point is handled under
    /// the old rules first. Main thread only, like the file-event handler it runs.
    func readPendingLines() {
        handleFileChange()
    }

    /// Adjust polling frequency based on sync activity
    func setActivelySyncing(_ active: Bool) {
        guard isActivelySyncing != active else { return }
        isActivelySyncing = active

        // Restart poll timer with new interval
        if pollTimer != nil {
            startPollTimer()
        }
    }

    // MARK: - Polling Fallback

    private func startPollTimer() {
        pollTimer?.cancel()

        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        let interval = isActivelySyncing ? Self.activePollingInterval : Self.heartbeatInterval
        timer.schedule(deadline: .now() + interval, repeating: interval)

        timer.setEventHandler { [weak self] in
            self?.pollForChanges()
        }

        pollTimer = timer
        timer.resume()
    }

    /// What one poll does about the log's current size and inode.
    enum PollAction: Equatable {
        /// The path names another file now (an atomic write replaced it): reopen it.
        case reopen
        /// The file shrank: it was truncated in place (`LogRotation` caps a Stream profile's
        /// log this way). `handleFileChange` reads it from its start, which holds only lines
        /// written after the cut.
        case readTruncated
        /// The file grew by this many bytes that no file event delivered.
        case readMissed(UInt64)
        /// Nothing new.
        case nothingNew
    }

    /// Pure: the poll's decision (`ConfigSelfTest` AC-LOG3). A truncation used to be ignored
    /// here (only growth was), so one the file events missed went unread until the log grew
    /// past the old offset again, up to `LogRotation.maxBytes` later.
    static func pollAction(
        currentSize: UInt64, currentInode: UInt64, lastReadPosition: UInt64, lastKnownInode: UInt64
    ) -> PollAction {
        if lastKnownInode != 0 && currentInode != lastKnownInode { return .reopen }
        if currentSize < lastReadPosition { return .readTruncated }
        if currentSize > lastReadPosition { return .readMissed(currentSize - lastReadPosition) }
        return .nothingNew
    }

    private func pollForChanges() {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: logPath)
            let currentSize = attributes[.size] as? UInt64 ?? 0
            let currentInode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

            switch Self.pollAction(
                currentSize: currentSize, currentInode: currentInode,
                lastReadPosition: lastReadPosition, lastKnownInode: lastKnownInode
            ) {
            case .reopen:
                // Detect file replacement (inode changed) - atomic writes create new files
                SyncTraySettings.debugLog("LogWatcher: Polling detected file replacement (inode changed from \(lastKnownInode) to \(currentInode))")
                DispatchQueue.main.async { [weak self] in
                    self?.reopenFile()
                }
            case .readTruncated:
                SyncTraySettings.debugLog("LogWatcher: Polling detected truncation (\(lastReadPosition) -> \(currentSize) bytes)")
                DispatchQueue.main.async { [weak self] in
                    self?.handleFileChange()
                }
            case .readMissed(let missedBytes):
                // Missed content - read it
                SyncTraySettings.debugLog("LogWatcher: Polling detected \(missedBytes) missed bytes")
                let name = self.profileName
                DispatchQueue.main.async { [weak self] in
                    self?.handleFileChange()
                    TelemetryService.shared.recordLogWatcherRecovery(
                        reason: "missed_bytes",
                        profileName: name,
                        missedBytes: missedBytes
                    )
                }
            case .nothingNew:
                break
            }
        } catch {
            // File may have been deleted - trigger recovery
            SyncTraySettings.debugLog("LogWatcher: Polling error - \(error.localizedDescription)")
            let name = self.profileName
            DispatchQueue.main.async { [weak self] in
                self?.stopWatching()
                TelemetryService.shared.recordLogWatcherRecovery(reason: "polling_error", profileName: name)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self?.startWatching()
                }
            }
        }
    }

    private func handleFileChange() {
        guard let handle = fileHandle else { return }

        // Check if file was truncated, rotated, or replaced
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: logPath)
            let fileSize = attributes[.size] as? UInt64 ?? 0
            let currentInode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

            // Detect file replacement (inode changed) - atomic writes create new files
            if lastKnownInode != 0 && currentInode != lastKnownInode {
                SyncTraySettings.debugLog("LogWatcher: File replaced (inode changed from \(lastKnownInode) to \(currentInode)), reopening")
                reopenFile()
                return
            }
            lastKnownInode = currentInode

            if fileSize < lastReadPosition {
                // File was truncated, restart from beginning
                handle.seek(toFileOffset: 0)
                lastReadPosition = 0
                lineBuffer = ""  // Clear buffer on truncation
            }
        } catch {
            // File might have been deleted, try to reopen
            stopWatching()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.startWatching()
            }
            return
        }

        handle.seek(toFileOffset: lastReadPosition)
        let newData = handle.readDataToEndOfFile()
        lastReadPosition = handle.offsetInFile

        guard !newData.isEmpty,
              let content = String(data: newData, encoding: .utf8) else {
            return
        }

        // Prepend any buffered partial line from previous read
        let fullContent = lineBuffer + content

        // Split into lines
        var lines = fullContent.components(separatedBy: "\n")

        // If content doesn't end with newline, last element is partial - buffer it
        if !content.hasSuffix("\n") && !lines.isEmpty {
            lineBuffer = lines.removeLast()
        } else {
            lineBuffer = ""
        }

        // Process complete lines only
        let completeLines = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if !completeLines.isEmpty {
            delegate?.logWatcher(self, didReceiveNewLines: completeLines)
        }
    }

    private func readRecentLines(count: Int) {
        guard let handle = fileHandle else { return }

        // Only read the last 64KB max to avoid memory issues with large logs
        let maxBytes: UInt64 = 64 * 1024
        let fileSize = handle.seekToEndOfFile()

        if fileSize > maxBytes {
            handle.seek(toFileOffset: fileSize - maxBytes)
        } else {
            handle.seek(toFileOffset: 0)
        }

        let data = handle.readDataToEndOfFile()
        lastReadPosition = handle.offsetInFile
        lineBuffer = ""  // Clear buffer when reading recent lines

        guard let content = String(data: data, encoding: .utf8) else { return }

        // For recent lines, we want complete lines only
        // Split and take only lines that end with newline (all but potentially last)
        var allLines = content.components(separatedBy: "\n")

        // If content doesn't end with newline, last line is partial - discard it
        if !content.hasSuffix("\n") && !allLines.isEmpty {
            allLines.removeLast()
        }

        let cleanLines = allLines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let recentLines = Array(cleanLines.suffix(count))
        if !recentLines.isEmpty {
            delegate?.logWatcher(self, didReceiveNewLines: recentLines)
        }
    }

    deinit {
        stopWatching()
    }
}

// MARK: - Log rotation

/// Caps a log file that long-lived processes keep appending to, without breaking those
/// processes or the `LogWatcher` reading it (CLAUDE.md "Log files").
///
/// A Stream mount's rclone logs at INFO for as long as the mount is up, which can be weeks, so
/// its log never stops growing by itself (a busy Drive mount wrote about 10 MB a day, mostly
/// `vfs cache: cleaned` lines). Past `maxBytes`, `capIfNeeded` keeps the log's last
/// `keepBytes`, from its first whole line, in `{log}.1` (replacing the previous one) and
/// truncates the log to zero IN PLACE:
/// - never renamed, deleted or rewritten atomically: rclone and launchd keep the file open for
///   the mount's whole life and would carry on writing into an unlinked inode;
/// - every writer of these logs appends (`>>`, launchd's StandardOutPath, Python's `'a'`), so
///   each one carries on at the new end of the file instead of leaving a hole of NUL bytes;
/// - cut to nothing, not to its tail: `LogWatcher` reads a file that shrank from offset 0, so
///   whatever was left in it would be handled a second time as new lines (repeated file
///   changes and notifications, stale states).
/// Lines written between reading the tail and the truncation (microseconds) are lost, which
/// is the price of never replaying any.
///
/// Synchronous file I/O, so call it off the main actor. The sync script does the same at each
/// mount start (`cap_log` in `SyncSetupService.generateSyncScript`, which interpolates these
/// numbers), and `SyncManager.capStreamLogs` at launch and on the 5-minute heartbeat.
enum LogRotation {
    /// A log is rotated once it is larger than this: 10 MiB.
    static let maxBytes: UInt64 = 10 * 1024 * 1024
    /// How much of the log's end a rotation keeps in `{log}.1`: 5 MiB.
    static let keepBytes: UInt64 = 5 * 1024 * 1024

    /// Where a rotation keeps the end of the log at `logPath`.
    static func rotatedPath(for logPath: String) -> String {
        logPath + ".1"
    }

    enum Outcome: Equatable {
        /// No regular file at the path: missing, or a symlink, which is never followed.
        case notAFile
        /// At or under the cap, so left as it is.
        case underCap
        /// `keptBytes` went to `{log}.1` and the log was truncated to zero.
        case rotated(keptBytes: Int)
        /// The log could not be read or truncated and was left as it is, or it was truncated
        /// but `{log}.1` could not be written.
        case failed(String)
    }

    /// Rotate the log at `logPath` when it is larger than `maxBytes` (see the type's notes).
    @discardableResult
    static func capIfNeeded(
        _ logPath: String,
        maxBytes: UInt64 = LogRotation.maxBytes,
        keepBytes: UInt64 = LogRotation.keepBytes
    ) -> Outcome {
        let fd = open(logPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            return code == ENOENT || code == ELOOP ? .notAFile : .failed(String(cString: strerror(code)))
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failed(String(cString: strerror(errno))) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .notAFile }
        let size = UInt64(info.st_size)
        guard size > maxBytes else { return .underCap }

        // The tail as it is now: read to the end of the file, which may have grown since fstat.
        let start = size > keepBytes ? size - keepBytes : 0
        guard lseek(fd, off_t(start), SEEK_SET) >= 0 else {
            return .failed(String(cString: strerror(errno)))
        }
        var tail = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return .failed(String(cString: strerror(errno)))
            }
            if count == 0 { break }
            tail.append(buffer, count: count)
        }
        // Truncate right after the read, so the window in which a line can be lost stays tiny.
        guard ftruncate(fd, 0) == 0 else { return .failed(String(cString: strerror(errno))) }

        // Whole lines only: drop the part of a line the cut landed in.
        if start > 0 {
            if let newline = tail.firstIndex(of: 0x0A) {
                tail = Data(tail[tail.index(after: newline)...])
            } else {
                tail = Data()
            }
        }
        let rotated = rotatedPath(for: logPath)
        guard FileManager.default.createFile(
            atPath: rotated, contents: tail, attributes: [.posixPermissions: 0o600]) else {
            return .failed("could not write \(rotated)")
        }
        return .rotated(keptBytes: tail.count)
    }
}
