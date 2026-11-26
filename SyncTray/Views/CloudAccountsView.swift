import SwiftUI
import AppKit

// MARK: - Accounts

/// One cloud account or provider Cloud knows about. Nothing here holds a password or a
/// token: rclone remotes come from `rclone listremotes`/`config dump` (only the type is
/// read), macOS providers from the folders File Provider and iCloud put in ~/Library.
struct CloudAccount: Identifiable, Equatable {
    enum Source: Equatable { case rclone, macOS }

    let id: String
    let name: String
    let detail: String
    let symbol: String
    let source: Source
    /// rclone remote name without the trailing colon (rclone accounts only).
    let remote: String?
    let folder: String?
}

struct CloudStorage: Equatable {
    let used: Int64?
    let total: Int64?
    let free: Int64?
    let trashed: Int64?

    var fraction: Double? {
        guard let used, let total, total > 0 else { return nil }
        return min(max(Double(used) / Double(total), 0), 1)
    }
}

@MainActor
final class CloudAccountsModel: ObservableObject {
    static let shared = CloudAccountsModel()

    @Published private(set) var accounts: [CloudAccount] = []
    @Published private(set) var storage: [String: CloudStorage] = [:]
    @Published private(set) var storageFailed: Set<String> = []
    @Published private(set) var refreshing = false
    @Published private(set) var lastRefresh: Date?

    private init() {}

    /// Refresh at most every 10 minutes unless forced: `rclone about` is a provider API call.
    func refresh(force: Bool = false) {
        if refreshing { return }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 600, !accounts.isEmpty { return }
        refreshing = true
        Task.detached(priority: .utility) {
            let found = Self.discover()
            await MainActor.run { self.accounts = found }
            var sizes: [String: CloudStorage] = [:]
            var failed: Set<String> = []
            for account in found {
                guard let remote = account.remote else { continue }
                if let s = Self.about(remote: remote) { sizes[account.id] = s } else { failed.insert(account.id) }
            }
            await MainActor.run {
                self.storage = sizes
                self.storageFailed = failed
                self.refreshing = false
                self.lastRefresh = Date()
            }
        }
    }

    nonisolated static func discover() -> [CloudAccount] {
        var result: [CloudAccount] = []
        let service = RcloneConfigService.shared
        let dump = service.dumpConfig() ?? [:]
        for remote in service.listRemotes() {
            let name = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
            let type = dump[name]?["type"] ?? ""
            let provider = RemoteProvider(rawValue: type == "webdav" && dump[name]?["vendor"] == "synology" ? "synology" : type)
            result.append(CloudAccount(
                id: "rclone:\(name)",
                name: provider?.displayName ?? (type.isEmpty ? name : type.capitalized),
                detail: "rclone remote “\(name)”",
                symbol: provider?.iconName ?? "cloud",
                source: .rclone,
                remote: name,
                folder: nil))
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

    nonisolated static func about(remote: String) -> CloudStorage? {
        let r = RcloneConfigService.shared.runRclone(["about", "\(remote):", "--json"], timeout: 25)
        guard r.exitCode == 0, let data = r.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func n(_ key: String) -> Int64? { (json[key] as? NSNumber)?.int64Value }
        let s = CloudStorage(used: n("used"), total: n("total"), free: n("free"), trashed: n("trashed"))
        return (s.used == nil && s.total == nil) ? nil : s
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
    }
}

// MARK: - Menu bar section

struct CloudMenuSection: View {
    @EnvironmentObject var syncManager: SyncManager
    @ObservedObject private var accounts = CloudAccountsModel.shared
    @ObservedObject private var subs = SubscriptionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Accounts").font(.caption).foregroundColor(.secondary)
                Spacer()
                if accounts.refreshing { ProgressView().controlSize(.mini) }
            }
            if accounts.accounts.isEmpty && !accounts.refreshing {
                Text("No cloud accounts found").font(.system(size: 11)).foregroundColor(.secondary)
            }
            ForEach(accounts.accounts) { account in
                let status = syncManager.cloudStatus(for: account)
                HStack(spacing: 8) {
                    Image(systemName: account.symbol).font(.system(size: 11)).frame(width: 16)
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(account.name).font(.system(size: 12))
                            Circle().fill(status.color).frame(width: 5, height: 5)
                            Text(status.text).font(.system(size: 9)).foregroundColor(.secondary).lineLimit(1)
                        }
                        if let s = accounts.storage[account.id] {
                            HStack(spacing: 6) {
                                if let f = s.fraction { StorageBar(fraction: f).frame(width: 90) }
                                Text(s.total != nil ? "\(bytes(s.used)) of \(bytes(s.total))" : "\(bytes(s.used)) used")
                                    .font(.system(size: 9)).foregroundColor(.secondary).monospacedDigit()
                            }
                        }
                    }
                    Spacer()
                }
            }

            Text("Subscriptions").font(.caption).foregroundColor(.secondary).padding(.top, 4)
            if subs.items.isEmpty {
                Text("None yet. Add them in Accounts & Subscriptions.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            } else {
                ForEach(subs.sortedByRenewal.prefix(3)) { s in
                    HStack {
                        Text(s.name).font(.system(size: 12)).lineLimit(1)
                        Spacer()
                        Text(s.formattedPrice).font(.system(size: 11)).monospacedDigit()
                        Text(renewalText(s)).font(.system(size: 9)).foregroundColor(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                }
                HStack {
                    Text("Per month").font(.system(size: 10)).foregroundColor(.secondary)
                    Spacer()
                    Text(subs.monthlyTotals.map { CloudSubscription.money($0.1, $0.0) }.joined(separator: " + "))
                        .font(.system(size: 10, weight: .medium)).monospacedDigit()
                }
            }
        }
        .onAppear { accounts.refresh() }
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
    @State private var editing: CloudSubscription?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Accounts & Subscriptions").font(.largeTitle.weight(.semibold))
                    Text("Every cloud account on this Mac, and what you pay for. No passwords or tokens are stored here.")
                        .foregroundColor(.secondary)
                }

                accountsCard
                subscriptionsCard
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .onAppear { accounts.refresh() }
        .sheet(item: $editing) { sub in
            SubscriptionEditor(subscription: sub) { saved in
                if let i = subs.items.firstIndex(where: { $0.id == saved.id }) { subs.items[i] = saved }
                else { subs.items.append(saved) }
            }
        }
    }

    private var accountsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Cloud accounts").font(.headline)
                Spacer()
                if accounts.refreshing { ProgressView().controlSize(.small) }
                Button { accounts.refresh(force: true) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(accounts.refreshing)
            }
            .padding(.bottom, 10)

            if accounts.accounts.isEmpty && !accounts.refreshing {
                Text("No rclone remotes or macOS cloud folders found.").foregroundColor(.secondary).padding(.vertical, 8)
            }
            ForEach(accounts.accounts) { account in
                let status = syncManager.cloudStatus(for: account)
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor.opacity(0.12))
                        Image(systemName: account.symbol).font(.system(size: 16)).foregroundColor(.accentColor)
                    }
                    .frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.name).font(.system(size: 14, weight: .medium))
                        Text(account.detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        HStack(spacing: 5) {
                            Circle().fill(status.color).frame(width: 6, height: 6)
                            Text(status.text).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 20)
                    storageColumn(account)
                    if let folder = account.folder {
                        Button { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("Show in Finder")
                    }
                }
                .padding(.vertical, 10)
                Divider()
            }
            if let last = accounts.lastRefresh {
                Text("Storage checked \(last.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundColor(.secondary).padding(.top, 8)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private func storageColumn(_ account: CloudAccount) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            if let s = accounts.storage[account.id] {
                Text(s.total != nil ? "\(bytes(s.used)) of \(bytes(s.total))" : "\(bytes(s.used)) used")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                if let f = s.fraction { StorageBar(fraction: f).frame(width: 160) }
                if let free = s.free { Text("\(bytes(free)) free").font(.caption2).foregroundColor(.secondary) }
            } else if account.source == .macOS {
                Text("Storage shown in System Settings").font(.caption).foregroundColor(.secondary)
            } else if accounts.storageFailed.contains(account.id) {
                Text("Provider doesn’t report storage").font(.caption).foregroundColor(.secondary)
            } else {
                Text("Checking…").font(.caption).foregroundColor(.secondary)
            }
        }
        .frame(width: 180, alignment: .trailing)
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
