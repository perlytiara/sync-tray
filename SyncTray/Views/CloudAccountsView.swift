import SwiftUI
import AppKit

// MARK: - Accounts

/// One cloud account or provider Cloud knows about. Nothing here holds a password or a
/// token: rclone remotes come from `rclone config dump` (only the type is read), macOS
/// providers from the folders File Provider and iCloud put in ~/Library.
struct CloudAccount: Identifiable, Equatable, Codable {
    enum Source: String, Equatable, Codable { case rclone, macOS }

    let id: String
    let name: String
    let detail: String
    let symbol: String
    let source: Source
    /// rclone remote name without the trailing colon (rclone accounts only).
    let remote: String?
    let folder: String?
    /// rclone backend type, e.g. "drive" (rclone accounts only).
    var type: String? = nil
}

@MainActor
final class CloudAccountsModel: ObservableObject {
    static let shared = CloudAccountsModel()

    @Published private(set) var accounts: [CloudAccount] = []
    @Published private(set) var disks: [DiskSpace] = []
    @Published private(set) var iCloud: ICloudSpace?
    @Published private(set) var iCloudCheckedAt: Date?
    @Published private(set) var iCloudFailed = false
    @Published private(set) var storage: [String: CloudStorage] = [:]
    @Published private(set) var storageCheckedAt: [String: Date] = [:]
    @Published private(set) var storageFailed: Set<String> = []
    /// Why the last check of "icloud" or an account id failed, for its row.
    @Published private(set) var probeErrors: [String: String] = [:]
    /// What is being fetched right now: "accounts", "icloud", or an account id.
    @Published private(set) var loading: Set<String> = []
    /// When the last network figure (iCloud or a remote) came in.
    @Published private(set) var lastRefresh: Date?

    var refreshing: Bool { !loading.isEmpty }

    private var accountsCheckedAt: Date?
    private var diskReadInFlight = false
    /// When a check last failed. A failed check is retried after `failureRetryAfter` (or at
    /// once with Refresh), so a probe that sits on a firewall prompt isn't re-run every time
    /// the menu opens.
    private var lastFailureAt: [String: Date] = [:]
    /// Loopback RC port of the running mount for each rclone remote, from the last refresh.
    private var rcPorts: [String: Int] = [:]
    private static let accountsMaxAge: TimeInterval = 600
    private static let failureRetryAfter: TimeInterval = 300

    private init() {
        // Last numbers first, so the view never opens empty.
        let cache = StorageSnapshotCache.load()
        accounts = cache.accounts
        disks = cache.disks
        iCloud = cache.iCloud
        iCloudCheckedAt = cache.iCloudCheckedAt
        storage = cache.remotes
        storageCheckedAt = cache.remotesCheckedAt
        lastRefresh = ([cache.iCloudCheckedAt].compactMap { $0 } + Array(cache.remotesCheckedAt.values)).max()
    }

    /// Re-read the local disks (milliseconds) and re-fetch every network figure older than
    /// `StorageProbe.networkMaxAge` — or all of them when `force`. The probes run in
    /// parallel and each row updates when its own answer lands; old figures stay on screen
    /// until then. Cheap enough to call whenever a view appears.
    func refresh(force: Bool = false, rcPorts: [String: Int]? = nil) {
        if let rcPorts { self.rcPorts = rcPorts }
        refreshDisks()
        let now = Date()
        if force || accounts.isEmpty || StorageProbe.isStale(checkedAt: accountsCheckedAt, now: now, maxAge: Self.accountsMaxAge) {
            discoverAccounts(force: force)
        } else {
            probeRemotes(force: force)
        }
        if StorageProbe.isStale(checkedAt: iCloudCheckedAt, now: now, force: force),
           force || !recentlyFailed("icloud", now: now) { probeICloud() }
    }

    private func recentlyFailed(_ id: String, now: Date) -> Bool {
        guard let failedAt = lastFailureAt[id] else { return false }
        return !StorageProbe.isStale(checkedAt: failedAt, now: now, maxAge: Self.failureRetryAfter)
    }

    func isLoading(_ id: String) -> Bool { loading.contains(id) }

    private func refreshDisks() {
        guard !diskReadInFlight else { return }
        diskReadInFlight = true
        Task.detached(priority: .userInitiated) {
            let found = StorageProbe.localDisks()
            await MainActor.run {
                self.diskReadInFlight = false
                guard !found.isEmpty, found != self.disks else { return }
                self.disks = found
                self.save()
            }
        }
    }

    private func discoverAccounts(force: Bool) {
        guard !loading.contains("accounts") else { return }
        loading.insert("accounts")
        Task.detached(priority: .userInitiated) {
            let found = Self.discover()
            await MainActor.run {
                self.loading.remove("accounts")
                self.accountsCheckedAt = Date()
                if found != self.accounts {
                    self.accounts = found
                    let ids = Set(found.map(\.id))
                    self.storage = self.storage.filter { ids.contains($0.key) }
                    self.storageCheckedAt = self.storageCheckedAt.filter { ids.contains($0.key) }
                    self.storageFailed = self.storageFailed.filter { ids.contains($0) }
                }
                self.probeRemotes(force: force)
                self.save()
            }
        }
    }

    private func probeRemotes(force: Bool) {
        let now = Date()
        for account in accounts {
            guard let remote = account.remote, !loading.contains(account.id),
                  StorageProbe.isStale(checkedAt: storageCheckedAt[account.id], now: now, force: force),
                  force || !recentlyFailed(account.id, now: now) else { continue }
            let id = account.id
            let port = rcPorts[remote]
            loading.insert(id)
            StorageProbe.logger.debug("Storage check started for \(id, privacy: .public) (\(port == nil ? "rclone" : "mount", privacy: .public))")
            Task.detached(priority: .userInitiated) {
                let outcome: (storage: CloudStorage?, error: String?)
                if let port {
                    outcome = await StorageProbe.remoteStorageViaMount(remote: remote, port: port)
                } else {
                    outcome = StorageProbe.remoteStorage(remote: remote)
                }
                await MainActor.run {
                    self.loading.remove(id)
                    if let result = outcome.storage {
                        self.storage[id] = result
                        self.storageCheckedAt[id] = Date()
                        self.storageFailed.remove(id)
                        self.probeErrors[id] = nil
                        self.lastFailureAt[id] = nil
                        self.lastRefresh = Date()
                        self.save()
                    } else {
                        // Keep the last figure on screen; the next appearance retries.
                        let reason = outcome.error ?? "unknown error"
                        StorageProbe.logger.notice("Storage check failed for \(id, privacy: .public): \(reason, privacy: .public)")
                        self.storageFailed.insert(id)
                        self.probeErrors[id] = reason
                        self.lastFailureAt[id] = Date()
                    }
                }
            }
        }
    }

    private func probeICloud() {
        guard !loading.contains("icloud") else { return }
        loading.insert("icloud")
        StorageProbe.logger.debug("Storage check started for icloud")
        Task.detached(priority: .userInitiated) {
            let outcome = StorageProbe.iCloudFree()
            await MainActor.run {
                self.loading.remove("icloud")
                if let free = outcome.free {
                    self.iCloud = ICloudSpace(free: free)
                    self.iCloudCheckedAt = Date()
                    self.iCloudFailed = false
                    self.probeErrors["icloud"] = nil
                    self.lastFailureAt["icloud"] = nil
                    self.lastRefresh = Date()
                    self.save()
                } else {
                    let reason = outcome.error ?? "unknown error"
                    StorageProbe.logger.notice("Storage check failed for icloud: \(reason, privacy: .public)")
                    self.iCloudFailed = true
                    self.probeErrors["icloud"] = reason
                    self.lastFailureAt["icloud"] = Date()
                }
            }
        }
    }

    private func save() {
        StorageSnapshotCache(accounts: accounts, disks: disks, iCloud: iCloud, iCloudCheckedAt: iCloudCheckedAt,
                             remotes: storage, remotesCheckedAt: storageCheckedAt).save()
    }

    /// Whether iCloud Drive is set up on this Mac (its folder exists).
    var hasICloudDrive: Bool { accounts.contains { $0.id == "macos:icloud" } }

    nonisolated static func discover() -> [CloudAccount] {
        var result: [CloudAccount] = []
        let service = RcloneConfigService.shared
        // One rclone run: `config dump` names every remote and its type. `listremotes` is
        // only the fallback for a dump that fails.
        let dump = service.dumpConfig()
        let names = dump.map { Array($0.keys).sorted() }
            ?? service.listRemotes().map { $0.hasSuffix(":") ? String($0.dropLast()) : $0 }
        for name in names {
            let type = dump?[name]?["type"] ?? ""
            let provider = RemoteProvider(rawValue: type == "webdav" && dump?[name]?["vendor"] == "synology" ? "synology" : type)
            result.append(CloudAccount(
                id: "rclone:\(name)",
                name: provider?.displayName ?? (type.isEmpty ? name : type.capitalized),
                detail: "rclone remote “\(name)”",
                symbol: provider?.iconName ?? "cloud",
                source: .rclone,
                remote: name,
                folder: nil,
                type: type.isEmpty ? nil : type))
        }

        let fm = FileManager.default
        let home = NSHomeDirectory()
        let icloud = "\(home)/Library/Mobile Documents/com~apple~CloudDocs"
        if fm.fileExists(atPath: icloud) {
            result.append(CloudAccount(id: "macos:icloud", name: "iCloud Drive", detail: "Managed by macOS",
                                       symbol: "icloud", source: .macOS, remote: nil, folder: icloud))
        }
        let cloudStorage = "\(home)/Library/CloudStorage"
        for entry in ((try? fm.contentsOfDirectory(atPath: cloudStorage)) ?? []).sorted() where !entry.hasPrefix(".") {
            // Folder names are "<Provider>-<account>", e.g. "GoogleDrive-me@example.com".
            let parts = entry.split(separator: "-", maxSplits: 1).map(String.init)
            let provider = parts.first ?? entry
            let pretty: String
            switch provider {
            case "GoogleDrive": pretty = "Google Drive"
            case "OneDrive": pretty = "OneDrive"
            case "Dropbox": pretty = "Dropbox"
            case "Box": pretty = "Box"
            default: pretty = provider
            }
            let account = parts.count > 1 ? parts[1] : ""
            result.append(CloudAccount(
                id: "macos:\(entry)", name: pretty,
                detail: account.isEmpty ? "macOS File Provider" : "\(account) · macOS File Provider",
                symbol: "externaldrive.badge.icloud", source: .macOS, remote: nil,
                folder: "\(cloudStorage)/\(entry)"))
        }
        return result
    }
}

// MARK: - Subscriptions

enum BillingCycle: String, Codable, CaseIterable, Identifiable {
    case weekly, monthly, quarterly, yearly
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var perMonth: Double {
        switch self {
        case .weekly: return 52.0 / 12.0
        case .monthly: return 1
        case .quarterly: return 1.0 / 3.0
        case .yearly: return 1.0 / 12.0
        }
    }
    var component: (Calendar.Component, Int) {
        switch self {
        case .weekly: return (.day, 7)
        case .monthly: return (.month, 1)
        case .quarterly: return (.month, 3)
        case .yearly: return (.year, 1)
        }
    }
}

struct CloudSubscription: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var price: Double
    var currency: String = "EUR"
    var cycle: BillingCycle = .monthly
    /// Any known renewal date; the next one is rolled forward from it by `cycle`.
    var renewal: String
    var note: String = ""

    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var renewalDate: Date? { Self.dateFormat.date(from: renewal) }

    var nextRenewal: Date? {
        guard var date = renewalDate else { return nil }
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let (unit, step) = cycle.component
        var guardCount = 0
        while date < today, guardCount < 2000, let next = cal.date(byAdding: unit, value: step, to: date) {
            date = next; guardCount += 1
        }
        return date
    }

    var daysUntilRenewal: Int? {
        guard let next = nextRenewal else { return nil }
        return Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()), to: next).day
    }

    var formattedPrice: String { Self.money(price, currency) }

    static func money(_ value: Double, _ currency: String) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = currency
        return f.string(from: NSNumber(value: value)) ?? String(format: "%.2f %@", value, currency)
    }
}

/// Subscriptions live in a plain JSON file Liam can edit by hand:
/// ~/.config/cloud/subscriptions.json. No passwords, card numbers or tokens.
@MainActor
final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()

    @Published var items: [CloudSubscription] = [] { didSet { if loaded { save() } } }
    @Published private(set) var loadError: String?
    private var loaded = false

    static var fileURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/cloud/subscriptions.json")
    }

    private init() { reload() }

    func reload() {
        loaded = false
        defer { loaded = true }
        guard let data = try? Data(contentsOf: Self.fileURL) else { items = []; loadError = nil; return }
        do {
            items = try JSONDecoder().decode([CloudSubscription].self, from: data)
            loadError = nil
        } catch {
            loadError = "subscriptions.json could not be read: \(error.localizedDescription)"
        }
    }

    private func save() {
        guard loadError == nil else { return } // never overwrite a file we failed to parse
        let url = Self.fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(items) { try? data.write(to: url, options: .atomic) }
    }

    var sortedByRenewal: [CloudSubscription] {
        items.sorted { ($0.nextRenewal ?? .distantFuture) < ($1.nextRenewal ?? .distantFuture) }
    }

    /// Monthly totals per currency, e.g. ["EUR": 23.97].
    var monthlyTotals: [(String, Double)] {
        var totals: [String: Double] = [:]
        for s in items { totals[s.currency, default: 0] += s.price * s.cycle.perMonth }
        return totals.sorted { $0.key < $1.key }
    }
}

// MARK: - Shared row pieces

private func bytes(_ v: Int64?) -> String {
    guard let v else { return "—" }
    return ByteCountFormatter.string(fromByteCount: v, countStyle: .file)
}

struct StorageBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(fraction > 0.9 ? Color.orange : Color.accentColor)
                    .frame(width: max(4, geo.size.width * fraction))
            }
        }
        .frame(height: 5)
        .accessibilityElement()
        .accessibilityLabel("\(Int((fraction * 100).rounded())) percent used")
    }
}

// MARK: - Storage rows (shared by the menu bar and the Settings page)

/// What one storage row says: the Mac's disks, iCloud, and each rclone remote.
struct StorageLine: Identifiable, Equatable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
    /// The headline figure, e.g. "257 GB available".
    let value: String
    /// The short figure for the menu bar, e.g. "257 GB free" or "3.7 TB used".
    let shortValue: String
    let caption: String?
    let fraction: Double?
    let loading: Bool
    let folder: String?
    let isICloud: Bool
}

extension CloudAccountsModel {
    /// Every storage row, in the order shown: this Mac, attached drives, iCloud, remotes.
    func storageLines(iCloudPlanBytes: Int64) -> [StorageLine] {
        var lines: [StorageLine] = []
        for disk in disks {
            var detail = disk.detail
            if disk.purgeable >= 1_000_000_000 {
                detail += " · \(bytes(disk.freeNow)) free now, \(bytes(disk.purgeable)) more macOS can clear"
            }
            lines.append(StorageLine(
                id: "disk:\(disk.id)", symbol: disk.isRoot ? "laptopcomputer" : (disk.isInternal ? "internaldrive" : "externaldrive"),
                title: disk.title, detail: detail,
                value: "\(bytes(disk.available)) available", shortValue: "\(bytes(disk.available)) free",
                caption: "\(bytes(disk.used)) used of \(bytes(disk.total))",
                fraction: disk.fraction, loading: false, folder: disk.id, isICloud: false))
        }
        if hasICloudDrive || iCloud != nil {
            let loadingICloud = isLoading("icloud")
            if let iCloud {
                let used = ICloudPlan.used(planBytes: iCloudPlanBytes, free: iCloud.free)
                lines.append(StorageLine(
                    id: "icloud", symbol: "icloud", title: "iCloud",
                    detail: iCloudFailed ? "Couldn’t check just now (\(probeErrors["icloud"] ?? "no answer")); last figure shown" : "Apple account storage",
                    value: "\(bytes(iCloud.free)) available", shortValue: "\(bytes(iCloud.free)) free",
                    caption: used.map { "\(bytes($0)) used of \(bytes(iCloudPlanBytes))" }
                        ?? (iCloudPlanBytes > 0 ? "Plan smaller than the free space; check the plan" : "Pick your plan to see what’s used"),
                    fraction: used.map { min(max(Double($0) / Double(iCloudPlanBytes), 0), 1) },
                    loading: loadingICloud, folder: accounts.first { $0.id == "macos:icloud" }?.folder, isICloud: true))
            } else {
                lines.append(StorageLine(
                    id: "icloud", symbol: "icloud", title: "iCloud",
                    detail: probeErrors["icloud"].map { "Couldn’t check (\($0)). macOS or your firewall may be waiting for an answer about Cloud." }
                        ?? "Apple account storage",
                    value: loadingICloud ? "Checking…" : (iCloudFailed ? "Couldn’t check" : "—"),
                    shortValue: loadingICloud ? "…" : "—", caption: nil, fraction: nil,
                    loading: loadingICloud, folder: accounts.first { $0.id == "macos:icloud" }?.folder, isICloud: true))
            }
        }
        for account in accounts where account.remote != nil {
            let id = account.id
            let isLoading = isLoading(id)
            if let s = storage[id] {
                var parts: [String] = [account.detail]
                if account.type == "drive" {
                    if let used = s.used { parts.append("Drive files \(bytes(used))") }
                    if let other = s.other, other > 0 { parts.append("Gmail & Photos \(bytes(other))") }
                } else if let other = s.other, other > 0 {
                    parts.append("Other \(bytes(other))")
                }
                var caption: String?
                if let total = s.total {
                    caption = "\(bytes(s.consumed)) used of \(bytes(total))"
                    if let trashed = s.trashed, trashed > 0 { caption! += " · \(bytes(trashed)) in trash" }
                }
                let value = s.free.map { "\(bytes($0)) available" } ?? "\(bytes(s.used)) used"
                lines.append(StorageLine(
                    id: id, symbol: account.symbol, title: account.name,
                    detail: storageFailed.contains(id) ? "\(account.detail) · couldn’t check just now (\(probeErrors[id] ?? "no answer")); last figure shown" : parts.joined(separator: " · "),
                    value: value, shortValue: s.free.map { "\(bytes($0)) free" } ?? "\(bytes(s.used)) used",
                    caption: caption, fraction: s.fraction, loading: isLoading, folder: nil, isICloud: false))
            } else {
                lines.append(StorageLine(
                    id: id, symbol: account.symbol, title: account.name,
                    detail: probeErrors[id].map { "\(account.detail) · \($0)" } ?? account.detail,
                    value: isLoading ? "Checking…" : (storageFailed.contains(id) ? "Couldn’t check" : "—"),
                    shortValue: isLoading ? "…" : "—", caption: nil, fraction: nil,
                    loading: isLoading, folder: nil, isICloud: false))
            }
        }
        return lines
    }
}

struct AccountStatus {
    let text: String
    let color: Color
}

extension SyncManager {
    /// Status for an account, from the profiles that use it.
    @MainActor
    func cloudStatus(for account: CloudAccount) -> AccountStatus {
        guard let remote = account.remote else { return AccountStatus(text: "Managed by macOS", color: .secondary) }
        let profiles = profileStore.profiles.filter {
            let r = $0.rcloneRemote.hasSuffix(":") ? String($0.rcloneRemote.dropLast()) : $0.rcloneRemote
            let f = $0.fallbackRemote.hasSuffix(":") ? String($0.fallbackRemote.dropLast()) : $0.fallbackRemote
            return r == remote || f == remote
        }
        guard let profile = profiles.first else { return AccountStatus(text: "Not used by a profile", color: .secondary) }
        if isPaused(for: profile.id) { return AccountStatus(text: "\(profile.name) · Paused", color: .gray) }
        if profile.isMountMode {
            let m = mountState(for: profile.id)
            let color: Color
            switch m {
            case .mounted: color = .green
            case .mounting: color = .blue
            case .failed: color = .red
            case .unmounted: color = .secondary
            }
            return AccountStatus(text: "\(profile.name.isEmpty ? "Drive" : profile.name) · \(m.statusText)", color: color)
        }
        let s = state(for: profile.id)
        let color: Color
        switch s {
        case .idle: color = .green
        case .syncing: color = .blue
        case .error: color = .red
        default: color = .orange
        }
        return AccountStatus(text: "\(profile.name) · \(s == .idle ? "Up to date" : s.statusText)", color: color)
    }
}

/// Refreshes whenever the view appears and whenever the app or one of its windows comes
/// forward (the menu bar panel stays alive between openings, so `onAppear` alone isn't
/// enough). Each call is cheap: disks are read locally, network figures only when stale.
private struct RefreshesStorage: ViewModifier {
    let model: CloudAccountsModel
    @EnvironmentObject private var syncManager: SyncManager

    func body(content: Content) -> some View {
        content
            .onAppear(perform: refresh)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
    }

    private func refresh() { model.refresh(rcPorts: syncManager.storageRCPorts()) }
}

extension SyncManager {
    /// The loopback RC port of every mounted Stream profile, keyed by its rclone remote, so
    /// the storage view can ask the running mount instead of starting rclone itself.
    @MainActor
    func storageRCPorts() -> [String: Int] {
        var ports: [String: Int] = [:]
        for profile in profileStore.profiles where profile.isMountMode && profile.rcPort > 0 {
            guard case .mounted = mountState(for: profile.id) else { continue }
            ports[profile.primaryRemoteName] = ports[profile.primaryRemoteName] ?? profile.rcPort
        }
        return ports
    }
}

/// One row of the Settings page's Storage card.
struct StorageRowView: View {
    let line: StorageLine
    @Binding var iCloudPlanBytes: Int

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor.opacity(0.12))
                Image(systemName: line.symbol).font(.system(size: 16)).foregroundStyle(Color.accentColor)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text(line.title).font(.system(size: 14, weight: .medium))
                Text(line.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if line.isICloud {
                    Picker("Plan", selection: $iCloudPlanBytes) {
                        ForEach(ICloudPlan.allCases) { plan in Text(plan.label).tag(Int(plan.rawValue)) }
                    }
                    .pickerStyle(.menu).fixedSize().controlSize(.small)
                    .help("macOS doesn’t tell apps your iCloud plan. Pick it to see what’s used.")
                }
            }
            Spacer(minLength: 20)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    if line.loading { ProgressView().controlSize(.mini) }
                    Text(line.value).font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
                if let fraction = line.fraction { StorageBar(fraction: fraction).frame(width: 170) }
                if let caption = line.caption {
                    Text(caption).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            }
            .frame(width: 230, alignment: .trailing)
            if let folder = line.folder {
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(line.title) in Finder")
            }
        }
        .padding(.vertical, 10)
    }
}

// MARK: - Menu bar section

struct CloudMenuSection: View {
    @EnvironmentObject var syncManager: SyncManager
    @ObservedObject private var accounts = CloudAccountsModel.shared
    @ObservedObject private var subs = SubscriptionStore.shared
    @AppStorage(ICloudPlan.defaultsKey) private var iCloudPlanBytes = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Storage").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if accounts.refreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Button { accounts.refresh(force: true, rcPorts: syncManager.storageRCPorts()) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).font(.system(size: 10))
                        .help("Check storage now").accessibilityLabel("Check storage now")
                }
            }
            ForEach(accounts.storageLines(iCloudPlanBytes: Int64(iCloudPlanBytes))) { line in
                HStack(spacing: 8) {
                    Image(systemName: line.symbol).font(.system(size: 11)).frame(width: 16)
                        .foregroundStyle(Color.accentColor)
                    Text(line.title).font(.system(size: 12)).lineLimit(1)
                    Spacer(minLength: 6)
                    if let f = line.fraction { StorageBar(fraction: f).frame(width: 70) }
                    Text(line.shortValue)
                        .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                        .frame(minWidth: 76, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                .help(line.caption.map { "\(line.value) · \($0)" } ?? line.value)
            }

            let synced = accounts.accounts.filter { $0.remote != nil }
            if !synced.isEmpty {
                Text("Accounts").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                ForEach(synced) { account in
                    let status = syncManager.cloudStatus(for: account)
                    HStack(spacing: 5) {
                        Image(systemName: account.symbol).font(.system(size: 11)).frame(width: 16)
                            .foregroundStyle(Color.accentColor)
                        Text(account.name).font(.system(size: 12))
                        Circle().fill(status.color).frame(width: 5, height: 5)
                        Text(status.text).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                    }
                }
            }

            Text("Subscriptions").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
            if subs.items.isEmpty {
                Text("None yet. Add them in Accounts & Subscriptions.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                ForEach(subs.sortedByRenewal.prefix(3)) { s in
                    HStack {
                        Text(s.name).font(.system(size: 12)).lineLimit(1)
                        Spacer()
                        Text(s.formattedPrice).font(.system(size: 11)).monospacedDigit()
                        Text(renewalText(s)).font(.system(size: 9)).foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                }
                HStack {
                    Text("Per month").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Text(subs.monthlyTotals.map { CloudSubscription.money($0.1, $0.0) }.joined(separator: " + "))
                        .font(.system(size: 10, weight: .medium)).monospacedDigit()
                }
            }
        }
        .modifier(RefreshesStorage(model: accounts))
    }

    private func renewalText(_ s: CloudSubscription) -> String {
        guard let d = s.daysUntilRenewal else { return "" }
        switch d {
        case 0: return "today"
        case 1: return "tomorrow"
        default: return "in \(d) days"
        }
    }
}

// MARK: - Settings window page

struct CloudOverviewView: View {
    @EnvironmentObject var syncManager: SyncManager
    @ObservedObject private var accounts = CloudAccountsModel.shared
    @ObservedObject private var subs = SubscriptionStore.shared
    @AppStorage(ICloudPlan.defaultsKey) private var iCloudPlanBytes = 0
    @State private var editing: CloudSubscription?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Accounts & Subscriptions").font(.largeTitle.weight(.semibold))
                    Text("Your storage, every cloud account on this Mac, and what you pay for. No passwords or tokens are stored here.")
                        .foregroundStyle(.secondary)
                }

                storageCard
                accountsCard
                subscriptionsCard
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .modifier(RefreshesStorage(model: accounts))
        .sheet(item: $editing) { sub in
            SubscriptionEditor(subscription: sub) { saved in
                if let i = subs.items.firstIndex(where: { $0.id == saved.id }) { subs.items[i] = saved }
                else { subs.items.append(saved) }
            }
        }
    }

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Storage").font(.headline)
                Spacer()
                if accounts.refreshing { ProgressView().controlSize(.small) }
                Button { accounts.refresh(force: true, rcPorts: syncManager.storageRCPorts()) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(accounts.refreshing)
            }
            .padding(.bottom, 10)

            ForEach(accounts.storageLines(iCloudPlanBytes: Int64(iCloudPlanBytes))) { line in
                StorageRowView(line: line, iCloudPlanBytes: $iCloudPlanBytes)
                Divider()
            }
            Text(checkedText).font(.caption2).foregroundStyle(.secondary).padding(.top, 8)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private var checkedText: String {
        var text = "Disks are read live. "
        if let last = accounts.lastRefresh {
            text += "Cloud figures checked \(last.formatted(date: .omitted, time: .shortened)); they refresh when this page or the menu opens. Drive’s figure comes from the running Drive mount. "
        }
        text += "Google updates Drive usage with a delay after files are deleted or the trash is emptied."
        return text
    }

    private var accountsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Cloud accounts").font(.headline)
                Spacer()
                if accounts.isLoading("accounts") { ProgressView().controlSize(.small) }
            }
            .padding(.bottom, 10)

            if accounts.accounts.isEmpty && !accounts.isLoading("accounts") {
                Text("No rclone remotes or macOS cloud folders found.").foregroundStyle(.secondary).padding(.vertical, 8)
            }
            ForEach(accounts.accounts) { account in
                let status = syncManager.cloudStatus(for: account)
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor.opacity(0.12))
                        Image(systemName: account.symbol).font(.system(size: 16)).foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.name).font(.system(size: 14, weight: .medium))
                        Text(account.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        HStack(spacing: 5) {
                            Circle().fill(status.color).frame(width: 6, height: 6)
                            Text(status.text).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 20)
                    if let folder = account.folder {
                        Button { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(account.name) in Finder")
                    }
                }
                .padding(.vertical, 10)
                Divider()
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private var subscriptionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Subscriptions").font(.headline)
                Spacer()
                Menu {
                    ForEach(["iCloud+", "Google One", "Dropbox", "OneDrive / Microsoft 365", "Claude", "ChatGPT", "Adobe Creative Cloud", "GitHub"], id: \.self) { name in
                        Button(name) { editing = CloudSubscription(name: name, price: 0, renewal: today) }
                    }
                    Divider()
                    Button("Other…") { editing = CloudSubscription(name: "", price: 0, renewal: today) }
                } label: { Label("Add", systemImage: "plus") }
                .fixedSize()
                Button { NSWorkspace.shared.activateFileViewerSelecting([SubscriptionStore.fileURL]) } label: {
                    Image(systemName: "doc.text")
                }
                .help("Show subscriptions.json in Finder")
                .disabled(!FileManager.default.fileExists(atPath: SubscriptionStore.fileURL.path))
                Button { subs.reload() } label: { Image(systemName: "arrow.clockwise") }.help("Reload from file")
            }
            .padding(.bottom, 10)

            if let err = subs.loadError {
                Text(err).font(.caption).foregroundColor(.red).padding(.bottom, 8)
            }
            if subs.items.isEmpty {
                Text("Add the services you pay for to see their price and next renewal in one place.")
                    .foregroundColor(.secondary).padding(.vertical, 8)
            }
            ForEach(subs.sortedByRenewal) { s in
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.name).font(.system(size: 14, weight: .medium))
                        Text(s.note.isEmpty ? s.cycle.label : "\(s.cycle.label) · \(s.note)")
                            .font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(s.formattedPrice).font(.system(size: 13, weight: .medium)).monospacedDigit()
                        if let next = s.nextRenewal {
                            Text("Renews \(next.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundColor((s.daysUntilRenewal ?? 99) <= 7 ? .orange : .secondary)
                        }
                    }
                    Button { editing = s } label: { Image(systemName: "pencil") }.buttonStyle(.borderless)
                    Button(role: .destructive) { subs.items.removeAll { $0.id == s.id } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 9)
                Divider()
            }
            if !subs.items.isEmpty {
                HStack {
                    Text("Total per month").font(.subheadline).foregroundColor(.secondary)
                    Spacer()
                    Text(subs.monthlyTotals.map { CloudSubscription.money($0.1, $0.0) }.joined(separator: " + "))
                        .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                }
                .padding(.top, 10)
                HStack {
                    Text("Per year").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Text(subs.monthlyTotals.map { CloudSubscription.money($0.1 * 12, $0.0) }.joined(separator: " + "))
                        .font(.caption).foregroundColor(.secondary).monospacedDigit()
                }
                .padding(.top, 2)
            }
            Text("Saved in ~/.config/cloud/subscriptions.json, which you can also edit by hand.")
                .font(.caption2).foregroundColor(.secondary).padding(.top, 10)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private var today: String { CloudSubscription.dateFormat.string(from: Date()) }
}

struct SubscriptionEditor: View {
    @State var subscription: CloudSubscription
    let onSave: (CloudSubscription) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(subscription.name.isEmpty ? "New subscription" : subscription.name).font(.headline)
            Form {
                TextField("Name", text: $subscription.name)
                HStack {
                    TextField("Price", value: $subscription.price, format: .number.precision(.fractionLength(2)))
                    Picker("", selection: $subscription.currency) {
                        ForEach(["EUR", "USD", "GBP", "CHF", "CAD"], id: \.self) { Text($0) }
                    }
                    .labelsHidden().frame(width: 80)
                }
                Picker("Billed", selection: $subscription.cycle) {
                    ForEach(BillingCycle.allCases) { Text($0.label).tag($0) }
                }
                DatePicker("Renews on", selection: $date, displayedComponents: .date)
                TextField("Note", text: $subscription.note, prompt: Text("Plan, account, card…"))
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    subscription.renewal = CloudSubscription.dateFormat.string(from: date)
                    onSave(subscription)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(subscription.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { date = subscription.renewalDate ?? Date() }
    }
}
