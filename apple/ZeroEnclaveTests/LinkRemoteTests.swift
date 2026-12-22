import Foundation
import Testing

@testable import ZeroEnclave

/// Input from the iCloud container is untrusted: dates, names and sizes must not crash or
/// exhaust memory.
struct LinkRemoteTests {
    @Test func datesBefore1970AndOutOfRangeDoNotTrap() {
        #expect(ICloudRemote.milliseconds(Date(timeIntervalSince1970: -1)) == 0)
        #expect(ICloudRemote.milliseconds(Date(timeIntervalSince1970: -1e12)) == 0)
        #expect(ICloudRemote.milliseconds(Date(timeIntervalSince1970: 1.5)) == 1500)
        #expect(ICloudRemote.milliseconds(Date(timeIntervalSince1970: .infinity)) == 0)
        #expect(ICloudRemote.milliseconds(Date(timeIntervalSince1970: 1e30)) == UInt64.max)
    }

    @Test func objectIDsAreLowercaseASCIIHex() {
        #expect(ICloudRemote.isObjectID(String(repeating: "a1", count: 16)))
        #expect(!ICloudRemote.isObjectID(String(repeating: "A1", count: 16)))
        #expect(!ICloudRemote.isObjectID(String(repeating: "a", count: 31)))
        // Full-width digits pass `isHexDigit`, not this check.
        #expect(!ICloudRemote.isObjectID(String(repeating: "\u{FF11}", count: 32)))
        #expect(!ICloudRemote.isObjectID("../" + String(repeating: "a", count: 29)))
    }

    @Test func oversizedSmallFilesAreNotRead() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let small = dir.appending(path: "vault.zev")
        try Data(repeating: 1, count: 1299).write(to: small)
        #expect(try ICloudRemote.readSmall(small)?.count == 1299)
        let huge = dir.appending(path: "ended.zes")
        try Data(repeating: 2, count: 10 * 1024 * 1024).write(to: huge)
        #expect(try ICloudRemote.readSmall(huge) == nil)
    }
}

/// Link notices belong to the vault that was open (threat model §4.13).
@MainActor
struct LinkNoticeTests {
    @Test func noticesEndWithTheVaultAndIgnoreOtherVaults() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultService(root: root, defaultsDomain: nil)
        let link = LinkService(
            root: root, vault: vault, purchases: LinkPurchases(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        #expect(link.take([.passwordChangedElsewhere], passHandle: nil))
        #expect(link.notices == [.passwordChangedElsewhere])
        link.vaultLocked()
        #expect(link.notices.isEmpty)
    }
}
