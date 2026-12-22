import Foundation
import UIKit
import ZeroEnclaveCore

#if ZE_LINK

/// Enclave Link on this device: runs sync passes of the core engine (sync.md §5) and keeps the
/// state the UI shows. The engine is blocking; passes run off the main actor, one at a time.
@MainActor
@Observable
final class LinkService {
    /// Seconds between passes while the app is open.
    nonisolated static let interval: Duration = .seconds(60)
    /// Next pass while files are still on their way.
    nonisolated static let followUp: Duration = .seconds(3)

    private(set) var status: LinkStatus = .off
    private(set) var percent: UInt8 = 100
    /// What the UI shows: drops at once, then climbs to `percent` over a second or two, so a
    /// pass that finished at once is still visible as progress.
    private(set) var shownPercent: UInt8 = 100
    @ObservationIgnored private var easing: Task<Void, Never>?
    private(set) var lastSynced: Date?
    private(set) var isSyncing = false
    /// A header conflict waits for the vault that can resolve it.
    private(set) var conflict = false
    /// Shown once, then cleared with `dismissNotice`.
    private(set) var notices: [LinkNotice] = []
    /// Bumped when a pass changed the open vault's library.
    private(set) var revision = 0
    /// Nil until checked; for the welcome screen.
    private(set) var remoteHasVault: Bool?
    /// iCloud holds this device's own vault (e.g. after a restore): one tap reconnects.
    private(set) var remoteMatchesLocal = false
    /// Progress of "add its contents", 0...1; nil when not running.
    private(set) var adoptProgress: Double?

    @ObservationIgnored let root: URL
    @ObservationIgnored private let engine: LinkEngine?
    @ObservationIgnored private let remote: any RemoteStore
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private let model: String
    @ObservationIgnored private let deviceName: String?
    @ObservationIgnored private weak var vault: VaultService?
    @ObservationIgnored private let purchases: LinkPurchases
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var passQueued = false
    @ObservationIgnored private var query: NSMetadataQuery?
    @ObservationIgnored private var queryObserver: NSObjectProtocol?
    @ObservationIgnored private var queryDebounce: Task<Void, Never>?

    init(
        root: URL = VaultService.defaultRoot(),
        vault: VaultService,
        purchases: LinkPurchases,
        containerID: String = ICloudRemote.defaultContainerID,
        remote: (any RemoteStore)? = nil
    ) {
        // Before any Link use or unlock reads `link.zes`.
        LinkDeviceKey.install()
        self.root = root
        self.vault = vault
        self.purchases = purchases
        self.remote = remote ?? ICloudRemote(containerID: containerID)
        // A move from an interrupted "add its contents" finishes before anything else.
        if Self.resumeInterruptedAdopt(root: root) { vault.vaultAppeared() }
        model = Self.deviceModel
        deviceName = Self.userAssignedName
        engine = try? LinkEngine(root: root.path, remote: self.remote, model: model, name: deviceName)
        status = engine?.status() ?? .off
        Self.excludeFromBackup(root: root)
    }

    var isOn: Bool { status != .off }

    /// From the hardware: the app is iPhone-only, so on an iPad the idiom is the phone's.
    nonisolated static var deviceModel: String {
        var info = utsname()
        uname(&info)
        var machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { machine = simulated }
        return machine.hasPrefix("iPad") ? "iPad" : "iPhone"
    }

    /// The name the user gave the device. iOS hands it out only with the user-assigned device
    /// name entitlement; without it the name is the generic model, which is not sent.
    static var userAssignedName: String? {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic: Set<String> = [UIDevice.current.model, UIDevice.current.localizedModel, "iPhone", "iPad"]
        return name.isEmpty || generic.contains(name) ? nil : name
    }

    /// A valid purchase. Without one Link does nothing with iCloud: no pass, no download, no
    /// set-up; only turning it off stays possible. Nothing is deleted.
    var isEntitled: Bool { purchases.hasLink }

    private func requirePurchase() throws {
        guard purchases.hasLink else {
            throw VaultFailure(String(localized: "Enclave Link is not purchased with this Apple Account."))
        }
    }

    var isActive: Bool {
        if case .active = status { return true }
        return false
    }

    var pauseReason: LinkPause? {
        if case .paused(let reason) = status { return reason }
        return nil
    }

    // MARK: Passes

    /// Starts periodic passes while the app is in the foreground.
    func start() {
        // The keychain may have been locked at launch (before the first unlock after a reboot).
        LinkDeviceKey.install()
        status = engine?.status() ?? .off
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                // Work left (files still on their way): look again soon, else once a minute.
                let busy = (self?.percent ?? 100) < 100 && (self?.isOn ?? false)
                try? await Task.sleep(for: busy ? Self.followUp : Self.interval)
            }
        }
        watchContainer()
    }

    /// The app goes to the background: one more pass in the time iOS grants. The vault is
    /// locked by then, so the pass only moves ciphertext; iCloud finishes the uploads on its own.
    func finishInBackground() {
        stop()
        guard isOn, purchases.hasLink, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Enclave Link") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
        Task { [weak self] in
            await self?.sync()
            // A running pass takes this one over (queued); wait for both.
            while self?.isSyncing == true {
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func stop() {
        timer?.cancel()
        timer = nil
        query?.stop()
        query = nil
        if let observer = queryObserver { NotificationCenter.default.removeObserver(observer) }
        queryObserver = nil
    }

    /// Runs a pass when iCloud brings new or changed files into the container (sync.md §5).
    private func watchContainer() {
        guard query == nil, isOn else { return }
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDataScope]
        q.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*")
        queryObserver = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidUpdate, object: q, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.containerChanged() }
        }
        q.start()
        query = q
    }

    /// Several changes arrive in bursts; one pass two seconds after the last.
    private func containerChanged() {
        queryDebounce?.cancel()
        queryDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// A pass soon: after commits, unlocks and container changes. Coalesces.
    func trigger() {
        Task { await sync() }
    }

    /// One pass with the open vault, if any. A pass that is requested while one runs is run
    /// once more afterwards.
    func sync() async {
        guard let engine, isOn else {
            status = engine?.status() ?? .off
            return
        }
        guard purchases.hasLink else { return }
        if isSyncing {
            passQueued = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            passQueued = false
            let handle = vault?.linkHandle
            let meter = PassProgress { [weak self] percent in
                Task { @MainActor in self?.setPercent(percent) }
            }
            let report: LinkReport? = await Task.detached(priority: .utility) {
                try? engine.sync(vault: handle, nowMs: Self.nowMs(), progress: meter)
            }.value
            guard let report else {
                status = engine.status()
                // A pass that stopped because the vault locked runs again without it.
                if passQueued { continue }
                return
            }
            apply(report, passHandle: handle)
        } while passQueued
        Self.excludeFromBackup(root: root)
    }

    private func apply(_ report: LinkReport, passHandle: VaultHandle?) {
        status = report.status
        setPercent(report.percent)
        conflict = report.conflict
        if case .active = report.status { lastSynced = Date() }
        let sameVault = take(report.notices, passHandle: passHandle)
        if sameVault, report.notices.contains(.vaultDeleted) {
            // The core already dropped the keys of the vault that was deleted elsewhere.
            vault?.lock()
        }
        if report.changed { revision += 1 }
    }

    /// Notices of a pass count only while the vault it ran with is still the open one, so a
    /// notice from an Inner Enclave never shows in the main vault (threat model §4.13).
    @discardableResult
    func take(_ new: [LinkNotice], passHandle: VaultHandle?) -> Bool {
        guard passHandle === vault?.linkHandle else { return false }
        for notice in new where !notices.contains(notice) {
            notices.append(notice)
        }
        return true
    }

    /// Locking ends the notices of the vault that was open.
    func vaultLocked() {
        notices.removeAll()
    }

    private func setPercent(_ value: UInt8) {
        percent = value
        if value < shownPercent { shownPercent = value }
        guard easing == nil, shownPercent < percent else { return }
        easing = Task { @MainActor [weak self] in
            while let self, self.shownPercent < self.percent {
                try? await Task.sleep(for: .milliseconds(50))
                // About 30 steps for the remaining way, at least one point per step.
                let gap = Int(self.percent) - Int(self.shownPercent)
                self.shownPercent = UInt8(min(Int(self.percent), Int(self.shownPercent) + max(1, gap / 30)))
            }
            self?.easing = nil
        }
    }

    func dismissNotice(_ notice: LinkNotice) {
        notices.removeAll { $0 == notice }
    }

    nonisolated static func nowMs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }

    // MARK: Lifecycle

    /// Turns Link on from the open main vault; `replace` clears a remote with another vault.
    func enable(replace: Bool = false) async throws {
        try requirePurchase()
        guard let engine, let handle = vault?.linkHandle else { throw ZeError.Locked }
        try await Task.detached(priority: .userInitiated) {
            try engine.enable(vault: handle, replace: replace)
        }.value
        status = engine.status()
        watchContainer()
        await sync()
    }

    /// Checks whether iCloud holds a vault this device can open (welcome screen).
    func checkRemote() async {
        guard let engine else {
            remoteHasVault = false
            return
        }
        let (has, same) = await Task.detached(priority: .utility) {
            ((try? engine.remoteHasVault()) ?? false, (try? engine.remoteMatchesLocal()) ?? false)
        }.value
        remoteHasVault = has
        remoteMatchesLocal = same
    }

    /// New device without a vault: takes the header from iCloud. The user then unlocks as usual.
    func join() async throws {
        try requirePurchase()
        guard let engine else { throw ZeError.RemoteUnavailable }
        try VaultService.prepareRoot(root)
        try await Task.detached(priority: .userInitiated) { try engine.join() }.value
        Self.excludeFromBackup(root: root)
        status = engine.status()
        watchContainer()
    }

    /// Back from the lock screen after joining: this device never opened the vault, so its
    /// files are only copies from iCloud. iCloud stays as it is.
    func cancelJoin() async throws {
        guard let engine, status == .joining else { return }
        // Only copies from iCloud may go. Something added here after an unlock goes up first;
        // the second pass sends the segment the first one wrote.
        await sync()
        await sync()
        let localOnly = await Task.detached(priority: .userInitiated) { try? engine.localOnlyCount() }.value
        guard localOnly == 0 else {
            throw VaultFailure(String(localized: "Not everything is in iCloud yet. This vault stays on this device. Try again later."))
        }
        let root = root
        try await Task.detached(priority: .userInitiated) {
            try engine.disable(vault: nil, everywhere: false, nowMs: Self.nowMs())
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                try fm.removeItem(at: root.appending(path: name))
            }
        }.value
        status = engine.status()
        notices.removeAll()
        vault?.joinedVaultRemoved()
    }

    /// Off on this device, or everywhere (main vault; deletes the copy in iCloud).
    func disable(everywhere: Bool) async throws {
        guard let engine else { return }
        let handle = vault?.linkHandle
        try await Task.detached(priority: .userInitiated) {
            try engine.disable(vault: handle, everywhere: everywhere, nowMs: Self.nowMs())
        }.value
        status = engine.status()
        notices.removeAll()
    }

    /// "Upload again" after the data in iCloud went missing.
    func uploadAgain() async {
        guard purchases.hasLink else { return }
        guard let engine else { return }
        try? await Task.detached(priority: .userInitiated) { try engine.uploadAgain() }.value
        status = engine.status()
        await sync()
    }

    /// "Keep this vault" after the vault in iCloud was replaced: Link off here.
    func keepLocalVault() async {
        try? await disable(everywhere: false)
    }

    /// Files of the open vault in iCloud, for "What the cloud sees".
    func cloudFiles() async -> [CloudFile] {
        guard let engine, let handle = vault?.linkHandle else { return [] }
        return await Task.detached(priority: .userInitiated) {
            (try? engine.cloudFiles(vault: handle)) ?? []
        }.value
    }

    /// Items of the open vault whose original is in iCloud: photos (Live Photos included),
    /// videos and documents, without the trash. Other vaults are never counted.
    struct Counts: Equatable {
        var photos = 0
        var videos = 0
        var documents = 0
    }

    func syncedCounts() async -> Counts? {
        guard let engine, let handle = vault?.linkHandle else { return nil }
        return await Task.detached(priority: .utility) { () -> Counts? in
            guard let files = try? engine.cloudFiles(vault: handle), let items = try? handle.items() else {
                return nil
            }
            let inCloud = Set(files.map(\.id))
            var counts = Counts()
            for item in items where item.trashedAt == nil {
                guard let original = item.objects.first(where: { $0.role == .original })?.objectId,
                    inCloud.contains(original)
                else { continue }
                switch item.kind {
                case .photo, .live: counts.photos += 1
                case .video: counts.videos += 1
                case .document: counts.documents += 1
                default: break
                }
            }
            return counts
        }.value
    }

    func devices() async -> [LinkDeviceInfo] {
        guard let engine, let handle = vault?.linkHandle else { return [] }
        return await Task.detached(priority: .userInitiated) {
            (try? engine.devices(vault: handle)) ?? []
        }.value
    }

    /// True if the object is on this device; false while Link still has to load it.
    func isLocal(_ objectID: String) -> Bool {
        guard objectID.count == 32 else { return true }
        let path = root.appending(path: "objects/\(objectID.prefix(2))/\(objectID).zeo", directoryHint: .notDirectory)
        return FileManager.default.fileExists(atPath: path.path)
    }

    /// Loads one object ahead of the pass (a photo being opened); true once it is here.
    func fetch(_ objectID: String) async -> Bool {
        guard let engine, isOn, purchases.hasLink else { return false }
        return await Task.detached(priority: .userInitiated) {
            (try? engine.fetch(objectId: objectID)) ?? false
        }.value
    }

    /// Operations whose result the user must keep (new recovery key, new Inner Enclave) need
    /// a reachable iCloud while Link is on (sync.md §8.4).
    func requireConnection() async throws {
        guard isOn, purchases.hasLink else { return }
        await sync()
        if pauseReason == .unavailable { throw ZeError.RemoteUnavailable }
    }

    // MARK: Add its contents (sync.md §8.3)

    /// Moves the local main vault into the vault in iCloud: both are unlocked, every item is
    /// re-encrypted, then the local vault is erased and the joined one takes its place.
    func adopt(localPassword: String, linkPassword: String) async throws {
        try requirePurchase()
        guard let vault, let localHandle = vault.linkHandle, localHandle.isMainVault() else {
            throw ZeError.MainVaultOnly
        }
        let staging = VaultService.linkStagingRoot(for: root)
        let remote = remote
        let model = model
        let name = deviceName
        adoptProgress = 0
        defer { adoptProgress = nil }
        let progress = AdoptProgress { [weak self] done, total in
            Task { @MainActor in
                self?.adoptProgress = total == 0 ? 1 : Double(done) / Double(total)
            }
        }
        vault.linkStagingInUse = true
        defer { vault.linkStagingInUse = false }
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            // A fresh join every time: a header left from an earlier attempt may be outdated.
            try? fm.removeItem(at: staging)
            do {
                try VaultService.prepareRoot(staging)
                Self.excludeDirectoryFromBackup(staging)
                let stagedEngine = try LinkEngine(root: staging.path, remote: remote, model: model, name: name)
                try stagedEngine.join()
                let (boot, now) = (SystemClock.bootTime(), SystemClock.now())
                guard case .open(let target) = try vaultUnlock(
                    root: staging.path, password: linkPassword, bootTime: boot, now: now)
                else { throw ZeError.WrongPassword }
                defer { target.lock() }
                // Load the vault first, so new items land next to the existing ones.
                _ = try stagedEngine.sync(vault: target, nowMs: Self.nowMs(), progress: nil)
                try localHandle.linkAdoptInto(target: target, progress: progress)
                let report = try stagedEngine.sync(vault: target, nowMs: Self.nowMs(), progress: nil)
                // The local vault may go only once everything is in iCloud.
                guard case .active = report.status, report.percent == 100 else {
                    throw VaultFailure(String(localized: "Not everything is in iCloud yet. This vault stays on this device. Try again later."))
                }
            } catch {
                try? fm.removeItem(at: staging)
                throw error
            }
        }.value
        // The local vault goes; the joined one takes its place.
        if let message = await vault.eraseVault(password: localPassword) {
            try? FileManager.default.removeItem(at: staging)
            throw VaultFailure(message)
        }
        try await Task.detached(priority: .userInitiated) {
            try Self.moveVault(from: staging, to: self.root)
        }.value
        vault.vaultAppeared()
        status = engine?.status() ?? .off
    }

    /// After a crash between erasing the local vault and moving the joined one in, the only
    /// copy is in the staging directory: finish the move. A staging copy next to a vault is
    /// from an attempt that stopped before the erase and goes. True if a vault was moved in.
    nonisolated static func resumeInterruptedAdopt(root: URL) -> Bool {
        let fm = FileManager.default
        let staging = VaultService.linkStagingRoot(for: root)
        guard fm.fileExists(atPath: staging.path) else { return false }
        if !VaultService.vaultExists(at: root), VaultService.vaultExists(at: staging) {
            try? moveVault(from: staging, to: root)
            return VaultService.vaultExists(at: root)
        }
        try? fm.removeItem(at: staging)
        return false
    }

    /// "Replace this vault": joins the vault in iCloud into a staging directory first; only
    /// once that worked is the local vault erased and the joined one moved in.
    func replaceLocal(password: String) async throws {
        try requirePurchase()
        guard let vault else { return }
        let staging = VaultService.linkStagingRoot(for: root)
        let remote = remote
        let (model, name) = (model, deviceName)
        vault.linkStagingInUse = true
        defer { vault.linkStagingInUse = false }
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.removeItem(at: staging)
            do {
                try VaultService.prepareRoot(staging)
                Self.excludeDirectoryFromBackup(staging)
                try LinkEngine(root: staging.path, remote: remote, model: model, name: name).join()
            } catch {
                try? fm.removeItem(at: staging)
                throw error
            }
        }.value
        if let message = await vault.eraseVault(password: password) {
            try? FileManager.default.removeItem(at: staging)
            throw VaultFailure(message)
        }
        try await Task.detached(priority: .userInitiated) {
            try Self.moveVault(from: staging, to: self.root)
        }.value
        status = engine?.status() ?? .off
        watchContainer()
        vault.vaultAppeared()
    }

    /// Moves every top-level entry with one rename each, the header last: until the header is
    /// in place a restart resumes the move (`resumeInterruptedAdopt`), and entries already moved
    /// are no longer in the staging directory.
    nonisolated private static func moveVault(from staging: URL, to root: URL) throws {
        let fm = FileManager.default
        try VaultService.prepareRoot(root)
        let names = try fm.contentsOfDirectory(atPath: staging.path)
        let ordered = names.filter { $0 != VaultService.vaultFileName } + names.filter { $0 == VaultService.vaultFileName }
        for name in ordered {
            let dest = root.appending(path: name)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: staging.appending(path: name), to: dest)
        }
        try fm.removeItem(at: staging)
        excludeFromBackup(root: root)
    }

    /// The staging directory holds ciphertext only; it stays out of device backups.
    nonisolated private static func excludeDirectoryFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: Device identity (sync.md §9)

    /// A device restored from a backup must not reuse this device's journal id or link state.
    nonisolated static func excludeFromBackup(root: URL) {
        for name in ["local/device.id", "local/link.zes"] {
            var url = root.appending(path: name, directoryHint: .notDirectory)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }
}

/// Live percentage of a pass from the core.
private final class PassProgress: LinkProgress, @unchecked Sendable {
    let report: @Sendable (UInt8) -> Void
    init(_ report: @escaping @Sendable (UInt8) -> Void) { self.report = report }
    func progress(percent: UInt8) { report(percent) }
}

/// Progress of "add its contents" from the core.
private final class AdoptProgress: ProgressCallback, @unchecked Sendable {
    let report: @Sendable (UInt64, UInt64) -> Void
    init(_ report: @escaping @Sendable (UInt64, UInt64) -> Void) { self.report = report }
    func progress(done: UInt64, total: UInt64) { report(done, total) }
}

#endif
