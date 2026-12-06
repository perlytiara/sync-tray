import Foundation
import os

// MARK: - Storage overview
//
// The numbers behind the Storage card (Settings home page) and the menu bar's Storage
// rows: free space on this Mac's own disks, in iCloud, and on every rclone remote.
//
// Refreshing is built to feel instant (`CloudAccountsModel` drives it):
// - the last numbers are kept in UserDefaults and shown at once — at launch, and while a
//   refresh runs; a refresh never blanks a row;
// - local disks are read straight from the mount table and the volume (milliseconds), on
//   every appearance. The mount table is read with MNT_NOWAIT and only local, browsable
//   volumes are ever asked for their size, so a stalled Drive (macFUSE/NFS) mount can't
//   hang the view;
// - iCloud (`brctl quota`) and every remote (`rclone about`) run in parallel, and each row
//   updates as soon as its own answer lands instead of waiting for the slowest one;
// - network numbers are re-fetched when older than `StorageProbe.networkMaxAge` (60 s), or
//   at once with Refresh.
//
// Nothing here reads file contents, and no figure leaves the Mac.

/// One local disk: the startup disk ("This Mac") or an attached drive.
struct DiskSpace: Identifiable, Equatable, Codable {
    /// The mount point, e.g. "/" or "/Volumes/METAL-BACKUP".
    let id: String
    /// The volume's own name, e.g. "Macintosh HD".
    let name: String
    let isRoot: Bool
    let isInternal: Bool
    let total: Int64
    /// What Finder and System Settings call "available": free space plus what macOS can
    /// clear on demand (`volumeAvailableCapacityForImportantUsage`).
    let available: Int64
    /// Free right now, before macOS clears anything (`volumeAvailableCapacity`).
    let freeNow: Int64

    var used: Int64 { max(total - available, 0) }
    var purgeable: Int64 { max(available - freeNow, 0) }
    var fraction: Double { total > 0 ? min(max(Double(used) / Double(total), 0), 1) : 0 }
    var title: String { isRoot ? "This Mac" : name }
    var detail: String { isRoot ? "\(name) · startup disk" : (isInternal ? "Internal disk" : "External disk") }
}

/// Storage one rclone remote reports (`rclone about`). Google Drive fills every field:
/// `used` is what Drive's own files take (trash included), `other` what Gmail and Photos
/// take, and `free` is what can still be uploaded.
struct CloudStorage: Equatable, Codable {
    let used: Int64?
    let total: Int64?
    let free: Int64?
    let trashed: Int64?
    var other: Int64? = nil

    /// Everything counted against the quota. When the provider states what's free, the
    /// quota minus that (which includes `other`), else just `used`.
    var consumed: Int64? {
        if let total, let free { return max(total - free, 0) }
        return used
    }

    var fraction: Double? {
        guard let consumed, let total, total > 0 else { return nil }
        return min(max(Double(consumed) / Double(total), 0), 1)
    }
}

/// iCloud's free space, from `brctl quota`. macOS exposes no supported way to read the
/// plan size, so the total comes from the plan Liam picks (`ICloudPlan`), when he does.
struct ICloudSpace: Equatable, Codable {
    let free: Int64
}

/// The iCloud+ plan sizes Apple sells, in the decimal bytes Apple counts in.
enum ICloudPlan: Int64, CaseIterable, Identifiable {
    case unknown = 0
    case free5GB = 5_000_000_000
    case gb50 = 50_000_000_000
    case gb200 = 200_000_000_000
    case tb2 = 2_000_000_000_000
    case tb6 = 6_000_000_000_000
    case tb12 = 12_000_000_000_000

    var id: Int64 { rawValue }
    static let defaultsKey = "cloudICloudPlanBytes"

    var label: String {
        switch self {
        case .unknown: return "Not set"
        case .free5GB: return "5 GB (free)"
        case .gb50: return "50 GB"
        case .gb200: return "200 GB"
        case .tb2: return "2 TB"
        case .tb6: return "6 TB"
        case .tb12: return "12 TB"
        }
    }

    /// Used space for a plan of `planBytes` with `free` left, or nil when the plan is unset
    /// or can't be right (more free space than the plan holds).
    static func used(planBytes: Int64, free: Int64) -> Int64? {
        guard planBytes > 0, free >= 0, free <= planBytes else { return nil }
        return planBytes - free
    }
}

/// The last numbers, kept between launches so the view never opens empty.
struct StorageSnapshotCache: Codable, Equatable {
    var accounts: [CloudAccount] = []
    var disks: [DiskSpace] = []
    var iCloud: ICloudSpace?
    var iCloudCheckedAt: Date?
    var remotes: [String: CloudStorage] = [:]
    var remotesCheckedAt: [String: Date] = [:]

    static let defaultsKey = "cloudStorageSnapshot.v1"

    static func load(_ defaults: UserDefaults = .standard) -> StorageSnapshotCache {
        guard let data = defaults.data(forKey: defaultsKey),
              let cache = try? JSONDecoder().decode(StorageSnapshotCache.self, from: data) else { return .init() }
        return cache
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// One mounted file system, as the mount table describes it.
struct MountFacts: Equatable {
    let path: String
    let fsType: String
    let isLocal: Bool
    let isReadOnly: Bool
    let isBrowsable: Bool
    let isRootFS: Bool
}

enum StorageProbe {
    /// How old an iCloud or remote figure may get before a view that appears re-fetches it.
    static let networkMaxAge: TimeInterval = 60

    /// Whether a figure checked at `checkedAt` should be fetched again.
    static func isStale(checkedAt: Date?, now: Date, maxAge: TimeInterval = networkMaxAge, force: Bool = false) -> Bool {
        if force { return true }
        guard let checkedAt else { return true }
        let age = now.timeIntervalSince(checkedAt)
        return age < 0 || age >= maxAge
    }

    // MARK: Local disks

    /// The mounts worth showing: the startup disk, plus every local, writable volume Finder
    /// shows (an attached drive). Hidden system volumes, read-only disk images and every
    /// network or macFUSE mount (the Drive mount itself) are left out.
    static func storageMountPaths(_ mounts: [MountFacts]) -> [String] {
        let skipTypes: Set<String> = ["devfs", "autofs", "devicefs", "nullfs", "macfuse", "osxfuse", "nfs", "smbfs", "afpfs", "webdav"]
        var paths: [String] = []
        for mount in mounts {
            if mount.isRootFS || mount.path == "/" {
                if !paths.contains("/") { paths.append("/") }
                continue
            }
            guard mount.isLocal, mount.isBrowsable, !mount.isReadOnly,
                  !skipTypes.contains(mount.fsType.lowercased()),
                  !mount.path.hasPrefix("/System/Volumes/") else { continue }
            if !paths.contains(mount.path) { paths.append(mount.path) }
        }
        return paths
    }

    /// The mount table, without waiting on any file system (MNT_NOWAIT). `getfsstat` into a
    /// buffer of our own: `getmntinfo` returns a shared static buffer another call can overwrite.
    static func mountTable() -> [MountFacts] {
        let capacity = Int(getfsstat(nil, 0, MNT_NOWAIT)) + 4  // room for a mount added meanwhile
        guard capacity > 4 else { return [] }
        let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        let count = getfsstat(buffer, Int32(MemoryLayout<statfs>.stride * capacity), MNT_NOWAIT)
        guard count > 0 else { return [] }
        var result: [MountFacts] = []
        for index in 0..<Int(count) {
            var entry = buffer[index]
            let path = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let flags = entry.f_flags
            result.append(MountFacts(
                path: path, fsType: type,
                isLocal: flags & UInt32(MNT_LOCAL) != 0,
                isReadOnly: flags & UInt32(MNT_RDONLY) != 0,
                isBrowsable: flags & UInt32(MNT_DONTBROWSE) == 0,
                isRootFS: flags & UInt32(MNT_ROOTFS) != 0))
        }
        return result
    }

    static func diskSpace(atPath path: String) -> DiskSpace? {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeIsInternalKey]
        guard let values = try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return nil }
        let freeNow = Int64(values.volumeAvailableCapacity ?? 0)
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        return DiskSpace(id: path,
                         name: values.volumeName ?? (path as NSString).lastPathComponent,
                         isRoot: path == "/",
                         isInternal: values.volumeIsInternal ?? (path == "/"),
                         total: Int64(total),
                         available: max(important, freeNow),
                         freeNow: freeNow)
    }

    /// The startup disk first, then attached drives by name.
    static func localDisks() -> [DiskSpace] {
        storageMountPaths(mountTable()).compactMap(diskSpace(atPath:)).sorted {
            if $0.isRoot != $1.isRoot { return $0.isRoot }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    // MARK: iCloud

    /// `brctl quota` prints "<n> bytes of quota remaining in personal account".
    static func parseICloudQuota(_ output: String) -> Int64? {
        for line in output.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ")
            guard words.count >= 2, words[1] == "bytes", let value = Int64(words[0]), value >= 0 else { continue }
            return value
        }
        return nil
    }

    static func iCloudFree(timeout: TimeInterval = 8) -> (free: Int64?, error: String?) {
        let result = run("/usr/bin/brctl", ["quota"], timeout: timeout)
        if result.exitCode == 0, let free = parseICloudQuota(result.stdout) { return (free, nil) }
        return (nil, failureText(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr))
    }

    // MARK: Remotes

    /// Asks the running mount (its loopback RC API, `operations/about`) instead of starting
    /// rclone. This is the normal path: a network tool started by an app can sit waiting on a
    /// firewall or privacy prompt for "<tool> via Cloud" (Little Snitch holds the connection
    /// until someone answers), while the mount's own rclone, run by launchd, already talks to
    /// the remote. Measured: about 0.4–4 s (the mount's `--tpslimit` can queue it).
    static func remoteStorageViaMount(remote: String, port: Int, timeout: TimeInterval = 12) async -> (storage: CloudStorage?, error: String?) {
        var request = VFSCacheService.rcRequest("operations/about", port: port)
        request.timeoutInterval = timeout
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["fs": "\(remote):"])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { return (nil, "the Drive mount answered \(status)") }
            if let storage = parseAbout(String(decoding: data, as: UTF8.self)) { return (storage, nil) }
            return (nil, "the remote doesn’t report storage")
        } catch {
            return (nil, "the Drive mount didn’t answer (\(error.localizedDescription))")
        }
    }

    /// `rclone about <remote>: --json` in a fresh process: the fallback for a remote no
    /// running mount serves.
    static func remoteStorage(remote: String, timeout: TimeInterval = 15) -> (storage: CloudStorage?, error: String?) {
        let r = RcloneConfigService.shared.runRclone(["about", "\(remote):", "--json"], timeout: timeout)
        if r.exitCode == 0, let storage = parseAbout(r.stdout) { return (storage, nil) }
        if r.exitCode == 0 { return (nil, "the remote doesn’t report storage") }
        return (nil, failureText(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr))
    }

    /// Why a check failed, short enough for a row: the exit code and the first line the
    /// tool printed. A run the watchdog stopped says so.
    static func failureText(exitCode: Int32, stdout: String, stderr: String) -> String {
        let line = (stderr + "\n" + stdout).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let code = exitCode == 15 ? "timed out" : "exit code \(exitCode)"
        return line.isEmpty ? code : "\(code): \(line.prefix(160))"
    }

    /// Failures are logged (unified log, subsystem com.synctray.app, category storage), so a
    /// row that keeps saying "couldn’t check" can be explained. No paths or tokens are logged.
    static let logger = Logger(subsystem: "com.synctray.app", category: "storage")

    static func parseAbout(_ json: String) -> CloudStorage? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func n(_ key: String) -> Int64? { (object[key] as? NSNumber)?.int64Value }
        let storage = CloudStorage(used: n("used"), total: n("total"), free: n("free"), trashed: n("trashed"), other: n("other"))
        return (storage.used == nil && storage.total == nil && storage.free == nil) ? nil : storage
    }

    // MARK: Process

    /// Run a tool with a hard timeout; stdout and stderr are drained so a chatty tool can't block.
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (-1, "", "\(error.localizedDescription)") }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let (data, errData) = RcloneConfigService.drainPipes(stdout: out, stderr: err)
        process.waitUntilExit()
        watchdog.cancel()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }
}
