import CryptoKit
import Foundation
import Testing
import ZeroEnclaveCore

@testable import ZeroEnclave

/// In-memory stand-in for the iCloud container; `failUploads` keeps objects from arriving.
final class MemoryRemoteStore: RemoteStore, @unchecked Sendable {
    private let lock = NSLock()
    private var headerBytes: Data?
    private var objects: [String: Data] = [:]
    private var markerBytes: Data?
    var failUploads = false

    func account() throws -> Data { Data("account".utf8) }

    func header() throws -> RemoteHeaderFile? {
        lock.withLock { headerBytes.map { RemoteHeaderFile(bytes: $0, version: Self.version($0), conflicts: []) } }
    }

    func putHeader(bytes: Data, expected: String?) throws -> PutHeaderResult {
        lock.withLock {
            guard headerBytes.map(Self.version) == expected else { return .stale }
            headerBytes = bytes
            return .done(version: Self.version(bytes))
        }
    }

    func deleteHeader() throws { lock.withLock { headerBytes = nil } }

    func list() throws -> [RemoteObjectInfo] {
        lock.withLock { objects.map { RemoteObjectInfo(id: $0.key, size: UInt64($0.value.count), modifiedMs: 1) } }
    }

    func prefetch(ids: [String]) throws {}

    func download(id: String, dest: String) throws {
        guard let data = lock.withLock({ objects[id] }) else { throw RemoteStoreError.NotFound }
        try data.write(to: URL(filePath: dest))
    }

    func upload(id: String, src: String) throws {
        if failUploads { throw RemoteStoreError.Failed }
        let data = try Data(contentsOf: URL(filePath: src))
        lock.withLock { if objects[id] == nil { objects[id] = data } }
    }

    func delete(id: String) throws {
        guard lock.withLock({ objects.removeValue(forKey: id) }) != nil else { throw RemoteStoreError.NotFound }
    }

    func marker() throws -> Data? { lock.withLock { markerBytes } }
    func putMarker(bytes: Data) throws { lock.withLock { markerBytes = bytes } }
    func clear() throws { lock.withLock { headerBytes = nil; objects = [:]; markerBytes = nil } }

    private static func version(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// "Add its contents" (sync.md §8.3): the local vault goes only once everything is in iCloud,
/// and a crash between erase and move never loses the vault.
@MainActor
struct LinkAdoptTests {
    private static let localPassword = "local password 1"
    private static let linkPassword = "link password 1"
    private let defaults = UserDefaults(suiteName: "ze-adopt-\(UUID().uuidString)")!

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "ze-adopt-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "Vault", directoryHint: .isDirectory)
    }

    private func addItem(_ bytes: Data, to handle: VaultHandle) throws {
        let session = try handle.beginImport(
            kind: .photo, meta: ItemMeta(filename: "a.jpg", created: nil, imported: 1, mime: "image/jpeg",
                width: 1, height: 1, duration: nil, size: UInt64(bytes.count), pages: nil))
        let writer = try session.addObject(role: .original)
        try writer.write(data: bytes)
        try writer.finish()
        _ = try session.commit()
    }

    private func originals(_ handle: VaultHandle) throws -> Set<Data> {
        Set(
            try handle.items().compactMap { item in
                guard let object = item.objects.first(where: { $0.role == .original }) else { return nil }
                return try handle.openObject(objectId: object.objectId).readAll()
            })
    }

    /// A Link vault with one photo in `remote`, set up from another device.
    private func remoteVault(_ remote: MemoryRemoteStore) throws {
        let other = makeRoot()
        try VaultService.prepareRoot(other)
        let handle = try vaultCreate(root: other.path, password: Self.linkPassword, params: kdfDefault()).handle
        try addItem(Data("from iCloud".utf8), to: handle)
        let engine = try LinkEngine(root: other.path, remote: remote, model: "iPhone", name: nil)
        try engine.enable(vault: handle, replace: false)
        _ = try engine.sync(vault: handle, nowMs: 1, progress: nil)
    }

    /// This device: an unlocked local vault with one photo and Link bought.
    private func device(_ remote: MemoryRemoteStore, root: URL) async throws -> (VaultService, LinkService) {
        let vault = VaultService(root: root, defaults: defaults, calibrate: { kdfDefault() })
        vault.beginOnboarding()
        #expect(await vault.createVault(password: Self.localPassword) == nil)
        vault.acknowledgeRecoveryKey()
        vault.finishOnboarding()
        try addItem(Data("from this device".utf8), to: try #require(vault.linkHandle))
        let purchases = LinkPurchases(defaults: defaults)
        purchases.grantForTesting()
        let link = LinkService(root: root, vault: vault, purchases: purchases, remote: remote)
        return (vault, link)
    }

    @Test func adoptMovesBothIntoTheLinkVault() async throws {
        let remote = MemoryRemoteStore()
        try remoteVault(remote)
        let root = makeRoot()
        let (vault, link) = try await device(remote, root: root)
        try await link.adopt(localPassword: Self.localPassword, linkPassword: Self.linkPassword)
        #expect(!FileManager.default.fileExists(atPath: VaultService.linkStagingRoot(for: root).path))
        guard case .locked = vault.state else { Issue.record("expected locked"); return }
        guard case .open(let handle) = try vaultUnlock(root: root.path, password: Self.linkPassword, bootTime: 1, now: 2)
        else { Issue.record("expected open"); return }
        #expect(try originals(handle) == [Data("from iCloud".utf8), Data("from this device".utf8)])
    }

    @Test func adoptKeepsTheLocalVaultWhenUploadsFail() async throws {
        let remote = MemoryRemoteStore()
        try remoteVault(remote)
        let root = makeRoot()
        let (vault, link) = try await device(remote, root: root)
        remote.failUploads = true
        await #expect(throws: (any Error).self) {
            try await link.adopt(localPassword: Self.localPassword, linkPassword: Self.linkPassword)
        }
        #expect(vault.isUnlocked)
        #expect(try originals(try #require(vault.linkHandle)) == [Data("from this device".utf8)])
        #expect(!FileManager.default.fileExists(atPath: VaultService.linkStagingRoot(for: root).path))
    }

    @Test func replaceKeepsTheLocalVaultWhenICloudHasNone() async throws {
        let remote = MemoryRemoteStore()
        let root = makeRoot()
        let (vault, link) = try await device(remote, root: root)
        await #expect(throws: (any Error).self) { try await link.replaceLocal(password: Self.localPassword) }
        #expect(vault.isUnlocked)
        #expect(try originals(try #require(vault.linkHandle)) == [Data("from this device".utf8)])
        #expect(!FileManager.default.fileExists(atPath: VaultService.linkStagingRoot(for: root).path))
    }

    @Test func replaceMovesTheICloudVaultIn() async throws {
        let remote = MemoryRemoteStore()
        try remoteVault(remote)
        let root = makeRoot()
        let (vault, link) = try await device(remote, root: root)
        try await link.replaceLocal(password: Self.localPassword)
        guard case .locked = vault.state else { Issue.record("expected locked"); return }
        #expect(link.status == .joining)
        #expect(!FileManager.default.fileExists(atPath: VaultService.linkStagingRoot(for: root).path))
        guard case .open(let handle) = try vaultUnlock(root: root.path, password: Self.linkPassword, bootTime: 1, now: 2)
        else { Issue.record("expected open"); return }
        // Only the header came with the join; the first pass brings the photos.
        let engine = try LinkEngine(root: root.path, remote: remote, model: "iPhone", name: nil)
        _ = try engine.sync(vault: handle, nowMs: 2, progress: nil)
        #expect(try originals(handle) == [Data("from iCloud".utf8)])
    }

    @Test func backWhileJoiningKeepsWhatOnlyThisDeviceHas() async throws {
        let remote = MemoryRemoteStore()
        try remoteVault(remote)
        let root = makeRoot()
        let vault = VaultService(root: root, defaults: defaults, calibrate: { kdfDefault() })
        let purchases = LinkPurchases(defaults: defaults)
        purchases.grantForTesting()
        let link = LinkService(root: root, vault: vault, purchases: purchases, remote: remote)
        try await link.join()
        #expect(link.status == .joining)
        // An object iCloud does not have: Back refuses and deletes nothing.
        remote.failUploads = true
        let id = String(repeating: "ab", count: 16)
        let shard = root.appending(path: "objects/ab", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
        try Data("only here".utf8).write(to: shard.appending(path: "\(id).zeo"))
        await #expect(throws: (any Error).self) { try await link.cancelJoin() }
        #expect(VaultService.vaultExists(at: root))
        // Only copies from iCloud: Back clears the device.
        try FileManager.default.removeItem(at: shard.appending(path: "\(id).zeo"))
        try await link.cancelJoin()
        #expect(!VaultService.vaultExists(at: root))
        #expect(link.status == .off)
    }

    @Test func aCrashBetweenEraseAndMoveIsResumedAtLaunch() throws {
        let root = makeRoot()
        let staging = VaultService.linkStagingRoot(for: root)
        try VaultService.prepareRoot(staging)
        let handle = try vaultCreate(root: staging.path, password: Self.linkPassword, params: kdfDefault()).handle
        try addItem(Data("staged".utf8), to: handle)
        handle.lock()
        // Erased root, staging complete: the move finishes.
        #expect(LinkService.resumeInterruptedAdopt(root: root))
        #expect(VaultService.vaultExists(at: root))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        guard case .open(let opened) = try vaultUnlock(root: root.path, password: Self.linkPassword, bootTime: 1, now: 2)
        else { Issue.record("expected open"); return }
        #expect(try originals(opened) == [Data("staged".utf8)])
        // A staging copy next to an existing vault is from before the erase and goes.
        try VaultService.prepareRoot(staging)
        #expect(!LinkService.resumeInterruptedAdopt(root: root))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }
}
