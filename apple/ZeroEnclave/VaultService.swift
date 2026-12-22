import Foundation
import Observation
import UIKit
import ZeroEnclaveCore

/// Result of an unlock attempt; carries no vault content.
enum UnlockAttempt: Equatable {
    case unlocked
    case wrongPassword
    /// The user dismissed the Face ID prompt; nothing to show.
    case cancelled
    case failed(String)
}

/// Failure with a user-facing message.
struct VaultFailure: Error, Equatable {
    let message: String
    /// The backup belongs to another vault; it can only replace this one.
    let isDifferentVault: Bool
    /// The chosen new password is already in use (another vault or the panic password).
    let isPasswordTaken: Bool
    init(_ message: String, isDifferentVault: Bool = false, isPasswordTaken: Bool = false) {
        self.message = message
        self.isDifferentVault = isDifferentVault
        self.isPasswordTaken = isPasswordTaken
    }
}

/// Owns the vault lifecycle: `noVault -> onboarding -> locked <-> unlocked`.
@MainActor
@Observable
final class VaultService {
    enum State {
        case noVault
        case onboarding
        /// Unlocked after an interrupted onboarding; a fresh recovery key must be confirmed first.
        case recoveryKeyReview
        case locked
        case unlocked(VaultHandle)

        /// Whether the screen can show private content (photos, recovery key) that needs the
        /// privacy cover in the app switcher. The unlock and welcome screens show none.
        var needsPrivacyCover: Bool {
            switch self {
            case .noVault, .locked: false
            case .onboarding, .recoveryKeyReview, .unlocked: true
            }
        }

        var isOnboardingStep: Bool {
            switch self {
            case .onboarding, .recoveryKeyReview: true
            default: false
            }
        }
    }

    nonisolated static let recoveryConfirmedKey = "recoveryKeyConfirmed"
    nonisolated static let vaultFileName = "vault.zev"
    nonisolated static let inactivityMinutesKey = "inactivityTimeoutMinutes"
    nonisolated static let inactivityChoices = [1, 5, 15]
    static let defaultInactivityTimeout: Duration = .seconds(300)
    nonisolated private static let calibrationTargetMs: UInt32 = 800

    private(set) var state: State {
        didSet { PrivacyWindowController.isNeeded = state.needsPrivacyCover }
    }
    /// Shown once during onboarding; cleared by `finishOnboarding`.
    private(set) var pendingRecoveryKey: String?
    private(set) var isWorking = false
    private(set) var isCalibrating = false
    private(set) var throttle = UnlockThrottle()
    /// Inactivity auto-lock in minutes, persisted in the defaults.
    private(set) var inactivityMinutes: Int
    /// Shown on the unlock screen after the vault was locked during an import.
    private(set) var lockNotice: String?
    /// Duress state of the open vault, read from the encrypted core state.
    private(set) var duressEnabled = false
    /// False while the Inner Enclave is open (crypto §6.7). Face ID, PIN, intruder photos, the
    /// panic password and replacing from a backup belong to the main vault.
    private(set) var isMainVault = true
    /// Header slot of the open vault: 0 main vault, 1 or 2 an Inner Enclave.
    private(set) var vaultSlot: UInt8 = 0
    /// The core found vault files that do not match its local state (possible rollback).
    /// Viewing and export work; changes need `acceptCurrentState`.
    private(set) var isReadOnly = false
    /// Face ID is usable: the keychain item and the core slot both exist.
    private(set) var biometricEnabled = false
    /// True once Face ID failed `maxBiometricFailures` times; only a password or recovery unlock clears it.
    private(set) var biometricBlocked = false
    /// System state of Face ID; refreshed on lock and before every prompt.
    private(set) var biometricAvailability = BiometricAvailability.available
    nonisolated static let maxBiometricFailures = 2
    /// PIN unlock is usable: the keychain item and the core slot both exist.
    private(set) var pinEnabled = false
    /// After a wrong PIN or a manual lock the PIN waits for the next password or recovery unlock.
    /// Stored in the core slot and the keychain, not in app defaults.
    private(set) var pinPaused = false
    /// Intruder photos are on (key file exists). Readable while locked.
    private(set) var intruderEnabled = false
    /// Intruder photos kept at the last unlock; shown once, then cleared.
    var intruderReport: IntruderReport?
    /// Premium check for intruder photos; the app sets it from `Entitlements`.
    @ObservationIgnored var intruderPhotosAllowed: () -> Bool = { false }
    /// Password and recovery attempts take at most one photo per 30 seconds.
    @ObservationIgnored private var lastIntruderPhoto: Date?
    /// Running intruder capture; Face ID waits for it, the front camera cannot serve both.
    @ObservationIgnored private var intruderCapture: Task<Void, Never>?
    nonisolated static let intruderPhotoInterval: TimeInterval = 30
    /// A Face ID prompt cancelled after this long had failed scans (two scans take longer).
    nonisolated static let failedFaceIDPromptTime: TimeInterval = 2.5
    /// Decrypted images of the unlocked session; emptied on every lock.
    @ObservationIgnored let imageCache = DecryptedImageCache()

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let defaults: UserDefaults
    /// Persistent domain removed when the vault is erased; nil leaves the defaults alone.
    @ObservationIgnored private let defaultsDomain: String?
    @ObservationIgnored private let biometricStore: BiometricKeyStore
    @ObservationIgnored private let failureCounter: BiometricFailureCounter
    @ObservationIgnored private let pinStore: PinKeyStore
    /// Returns `(bootTime, now)` in Unix seconds.
    @ObservationIgnored private let clock: @Sendable () -> (UInt64, UInt64)
    /// Fixed timeout from the initializer (tests); cleared once the user picks a value.
    @ObservationIgnored private var timeoutOverride: Duration?
    @ObservationIgnored private let calibrate: @Sendable () -> KdfParams
    @ObservationIgnored private var pendingHandle: VaultHandle?
    @ObservationIgnored private var calibration: Task<KdfParams, Never>?
    @ObservationIgnored private var inactivityTask: Task<Void, Never>?
    @ObservationIgnored private var lastActivity: ContinuousClock.Instant?
    @ObservationIgnored private var playbackStops: [UUID: () -> Void] = [:]
    /// Enclave Link: a pass after every change of the library.
    @ObservationIgnored var libraryDidChange: () -> Void = {}
    /// Enclave Link: operations whose result the user keeps need iCloud (sync.md §8.4).
    @ObservationIgnored var beforeKeyChange: () async throws -> Void = {}

    init(
        root: URL = VaultService.defaultRoot(),
        defaults: UserDefaults = .standard,
        defaultsDomain: String? = Bundle.main.bundleIdentifier,
        biometricStore: BiometricKeyStore = SecureEnclaveKeyStore(),
        failureCounter: BiometricFailureCounter = KeychainBiometricFailureCounter(),
        pinStore: PinKeyStore = SecureEnclavePinStore(),
        clock: @escaping @Sendable () -> (UInt64, UInt64) = { (SystemClock.bootTime(), SystemClock.now()) },
        inactivityTimeout: Duration? = nil,
        calibrate: @escaping @Sendable () -> KdfParams = {
            kdfCalibrate(targetMs: VaultService.calibrationTargetMs)
        }
    ) {
        self.root = root
        self.defaults = defaults
        self.defaultsDomain = defaultsDomain
        self.biometricStore = biometricStore
        self.failureCounter = failureCounter
        self.pinStore = pinStore
        self.clock = clock
        timeoutOverride = inactivityTimeout
        let stored = defaults.integer(forKey: Self.inactivityMinutesKey)
        inactivityMinutes = Self.inactivityChoices.contains(stored) ? stored : 5
        self.calibrate = calibrate
        state = Self.vaultExists(at: root) ? .locked : .noVault
        // didSet does not run during init.
        PrivacyWindowController.isNeeded = state.needsPrivacyCover
        refreshBiometricState()
        refreshPinState()
        biometricBlocked = failureCounter.count >= Self.maxBiometricFailures
        biometricAvailability = biometricStore.availability
    }

    /// Re-reads the system Face ID state (e.g. after the user unlocked with the passcode).
    func refreshBiometricAvailability() {
        biometricAvailability = biometricStore.availability
    }

    /// User-facing explanation for a Face ID state that is not usable; nil if available.
    static func message(for availability: BiometricAvailability) -> String? {
        switch availability {
        case .available: nil
        case .lockedOut:
            String(localized: "iOS has locked Face ID. The device passcode is needed to turn it on again.")
        case .notEnrolled:
            String(localized: "Face ID is not set up on this device.")
        case .unavailable:
            String(localized: "Face ID is not available on this device.")
        }
    }

    private var inactivityTimeout: Duration {
        timeoutOverride ?? .seconds(inactivityMinutes * 60)
    }

    static func defaultRoot() -> URL {
        URL.applicationSupportDirectory.appending(path: "Vault", directoryHint: .isDirectory)
    }

    /// Enclave Link stages the vault from iCloud next to the root while it adds this vault's
    /// contents (LinkService.adopt).
    nonisolated static func linkStagingRoot(for root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: "VaultLink", directoryHint: .isDirectory)
    }

    /// Set while an "add its contents" run needs its staging copy across the erase.
    @ObservationIgnored var linkStagingInUse = false

    nonisolated static func vaultExists(at root: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: root.appending(path: vaultFileName, directoryHint: .notDirectory).path)
    }

    var isUnlocked: Bool {
        if case .unlocked = state { return true }
        return false
    }

    /// True while the one-time recovery key is held in memory.
    var isHoldingRecoveryKey: Bool { pendingRecoveryKey != nil }

    // MARK: Onboarding

    /// Leaves the welcome screen and starts KDF calibration in the background.
    func beginOnboarding() {
        guard case .noVault = state else { return }
        state = .onboarding
        let calibrate = calibrate
        isCalibrating = true
        calibration = Task.detached(priority: .userInitiated) { calibrate() }
    }

    /// Back to the welcome screen before the vault exists.
    func cancelOnboarding() {
        guard case .onboarding = state, pendingHandle == nil, !isWorking else { return }
        calibration = nil
        isCalibrating = false
        state = .noVault
    }

    /// Creates the vault. Returns an error message on failure.
    func createVault(password: String) async -> String? {
        guard case .onboarding = state, pendingHandle == nil, !isWorking else { return nil }
        isWorking = true
        defer { isWorking = false }
        let params = await calibration?.value ?? kdfDefault()
        isCalibrating = false
        let root = root
        do {
            try Self.prepareRoot(root)
            let created = try await Task.detached(priority: .userInitiated) {
                try vaultCreate(root: root.path, password: password, params: params)
            }.value
            defaults.set(false, forKey: Self.recoveryConfirmedKey)
            pendingHandle = created.handle
            pendingRecoveryKey = created.recoveryKey
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    /// The user confirmed the recovery key; it is dropped from memory.
    func acknowledgeRecoveryKey() {
        defaults.set(true, forKey: Self.recoveryConfirmedKey)
        pendingRecoveryKey = nil
    }

    /// Ends onboarding after the recovery key was confirmed; the vault stays open.
    func finishOnboarding() {
        guard state.isOnboardingStep, !isHoldingRecoveryKey, let handle = pendingHandle else {
            return
        }
        pendingHandle = nil
        // A new vault has nothing to catch up on.
        WhatsNew.markSeen(defaults)
        open(handle)
    }

    // MARK: Unlock

    func unlock(password: String) async -> UnlockAttempt {
        guard case .locked = state, !isWorking, throttle.remaining() == 0 else {
            return .failed(String(localized: "Please wait before trying again."))
        }
        isWorking = true
        defer { isWorking = false }
        let root = root
        let clock = clock
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let (boot, now) = clock()
                return try vaultUnlock(root: root.path, password: password, bootTime: boot, now: now)
            }.value
            switch result {
            case .duress(let handle):
                // Duress is indistinguishable from a normal unlock; the core already removed
                // the biometric slot, the Secure Enclave key goes silently.
                biometricStore.deleteKey()
                pinStore.deleteKey()
                try? FileManager.default.removeItem(at: Self.linkStagingRoot(for: root))
                resetBiometricFailures()
                refreshPinState()
                open(handle)
                return .unlocked
            case .open(let handle):
                // Quick unlock and onboarding belong to the main vault; the Inner Enclave
                // password leaves them alone.
                guard handle.isMainVault() else {
                    open(handle)
                    return .unlocked
                }
                resetBiometricFailures()
                resumePin()
                if !defaults.bool(forKey: Self.recoveryConfirmedKey) {
                    return await reviewRecoveryKey(handle, password: password)
                }
                open(handle)
                return .unlocked
            case .wrongPassword:
                throttle.recordFailure()
                photographIntruder(.password)
                return .wrongPassword
            }
        } catch {
            return .failed(Self.message(for: error))
        }
    }

    func unlock(recoveryKey: String) async -> UnlockAttempt {
        guard case .locked = state, !isWorking else { return .failed("") }
        isWorking = true
        defer { isWorking = false }
        let root = root
        let clock = clock
        do {
            let handle = try await Task.detached(priority: .userInitiated) {
                let (boot, now) = clock()
                return try vaultUnlockRecovery(
                    root: root.path, recoveryKey: recoveryKey, bootTime: boot, now: now)
            }.value
            if handle.isMainVault() {
                resetBiometricFailures()
                resumePin()
            }
            open(handle)
            return .unlocked
        } catch {
            // Typos (format, checksum) are not attempts; a well-formed wrong key is.
            if case ZeError.WrongRecoveryKey = error { photographIntruder(.recovery) }
            return .failed(Self.message(for: error))
        }
    }

    /// Face ID unlock: decrypts `bio_key` with the Secure Enclave key and opens the vault.
    /// Never falls back to the device passcode and never counts as a password attempt.
    func unlockWithBiometrics() async -> UnlockAttempt {
        guard case .locked = state, !isWorking, biometricEnabled, !biometricBlocked else { return .cancelled }
        refreshBiometricAvailability()
        if let text = Self.message(for: biometricAvailability) { return .failed(text) }
        isWorking = true
        defer { isWorking = false }
        // A photo of the previous attempt may still hold the front camera.
        await intruderCapture?.value
        intruderCapture = nil
        let promptStart = Date()
        let root = root
        let clock = clock
        let store = biometricStore
        do {
            let handle = try await Task.detached(priority: .userInitiated) {
                var key = try store.loadKey(reason: String(localized: "Unlock your vault"))
                defer { key.wipe() }
                let (boot, now) = clock()
                return try vaultUnlockBiometric(
                    root: root.path, bioKey: key, bootTime: boot, now: now)
            }.value
            resetBiometricFailures()
            open(handle)
            return .unlocked
        } catch BiometricKeyError.cancelled {
            return .cancelled
        } catch let error as BiometricKeyError where error == .mismatch || error == .userCancelled {
            // Non-matches and user dismissals count; system/app cancellations do not.
            // One failed prompt already includes the two face scans iOS allows. After them iOS
            // offers only "Cancel", which arrives as a user cancel: a cancel after a longer prompt
            // means the scans failed; a quick cancel is the owner choosing the PIN or password.
            if error == .mismatch || Date().timeIntervalSince(promptStart) >= Self.failedFaceIDPromptTime {
                photographIntruder(.biometric)
            }
            biometricBlocked = failureCounter.recordFailure() >= Self.maxBiometricFailures
            return biometricBlocked
                ? .failed(String(localized: "Face ID is temporarily off."))
                : .cancelled
        } catch BiometricKeyError.lockout {
            // The system lock is its own gate; it adds no in-app failure.
            refreshBiometricAvailability()
            return .failed(Self.message(for: .lockedOut) ?? "")
        } catch BiometricKeyError.notEnrolled {
            refreshBiometricAvailability()
            return .failed(Self.message(for: .notEnrolled) ?? "")
        } catch BiometricKeyError.unavailable {
            refreshBiometricAvailability()
            return .failed(Self.message(for: .unavailable) ?? "")
        } catch BiometricKeyError.invalidated {
            return invalidateBiometrics()
        } catch let error as ZeError {
            switch error {
            case .BiometricExpired:
                return .failed(Self.biometricExpiredMessage)
            case .BiometricInvalid, .NotFound:
                return invalidateBiometrics()
            default:
                return .failed(Self.message(for: error))
            }
        } catch {
            // Face ID stays offered; the user can retry or type the password, no message needed.
            return .cancelled
        }
    }

    /// PIN unlock: one attempt. A wrong PIN pauses PIN unlock until the next password or recovery
    /// unlock; then the same PIN works again. Never counts as a password attempt.
    /// `beforeOpen` runs after the PIN was accepted and before the vault appears, e.g. for feedback.
    func unlock(pin: String, beforeOpen: () async -> Void = {}) async -> UnlockAttempt {
        guard case .locked = state, !isWorking, pinEnabled, !pinPaused, UnlockPin.isValid(pin) else {
            return .cancelled
        }
        isWorking = true
        defer { isWorking = false }
        let root = root
        let clock = clock
        let store = pinStore
        do {
            let handle = try await Task.detached(priority: .userInitiated) {
                var secret = try store.loadKey(pin: pin)
                defer { secret.wipe() }
                let (boot, now) = clock()
                return try vaultUnlockPin(root: root.path, seSecret: secret, pin: pin, bootTime: boot, now: now)
            }.value
            resetBiometricFailures()
            await beforeOpen()
            open(handle)
            return .unlocked
        } catch ZeError.PinExpired {
            return .failed(Self.pinExpiredMessage)
        } catch PinKeyError.invalidated {
            // Key material is gone: PIN unlock cannot work any more.
            pinStore.deleteKey()
            try? vaultRemovePin(root: root.path)
            refreshPinState()
            return .failed(Self.message(for: ZeError.PinInvalid))
        } catch {
            // Whichever side rejected the PIN, PIN and Face ID stay paused until the master password.
            pauseAfterWrongPin()
            photographIntruder(.pin)
            return .failed(Self.wrongPinMessage)
        }
    }

    nonisolated static var wrongPinMessage: String {
        String(localized: "Wrong PIN.")
    }

    nonisolated private static var pinExpiredMessage: String {
        String(localized: "Enter your master password. PIN unlock needs it after a restart and every 7 days.")
    }

    /// The Secure Enclave key or the slot is unusable: remove both and ask for the password.
    private func invalidateBiometrics() -> UnlockAttempt {
        biometricStore.deleteKey()
        resetBiometricFailures()
        try? vaultRemoveBiometric(root: root.path)
        refreshBiometricState()
        return .failed(
            String(localized: "Face ID was turned off because your biometrics changed."))
    }

    /// After a successful unlock: Face ID counts from zero.
    private func resetBiometricFailures() {
        failureCounter.reset()
        biometricBlocked = false
    }

    nonisolated private static var biometricExpiredMessage: String {
        String(localized: "Enter your master password. Face ID needs it after a restart and every 7 days.")
    }

    /// The key from an interrupted onboarding was never confirmed: replace it and show the new one.
    private func reviewRecoveryKey(_ handle: VaultHandle, password: String) async -> UnlockAttempt {
        do {
            let key = try await Task.detached(priority: .userInitiated) {
                try handle.rotateRecovery(password: password)
            }.value
            pendingHandle = handle
            pendingRecoveryKey = key
            state = .recoveryKeyReview
            throttle.reset()
            return .unlocked
        } catch {
            handle.lock()
            return .failed(Self.message(for: error))
        }
    }

    // MARK: Locking

    /// Drops the handle; the core wipes all keys. A pending onboarding key is kept.
    /// Manual lock: the next unlock requires the master password once (Face ID is blocked until then).
    func lockManually() {
        while failureCounter.count < Self.maxBiometricFailures {
            failureCounter.recordFailure()
        }
        biometricBlocked = true
        pausePin()
        lock()
    }

    func lock() {
        imageCache.removeAll()
        stopPlayback()
        SnapshotCleaner.removeSnapshots()
        CameraImportSource.removeStale()
        guard case .unlocked(let handle) = state else { return }
        handle.lock()
        state = .locked
        cancelInactivityTimer()
        refreshBiometricAvailability()
    }

    /// Auto-lock entry point for background and memory warnings.
    func lockIfNeeded() {
        imageCache.removeAll()
        stopPlayback()
        guard !isHoldingRecoveryKey else { return }
        if state.isOnboardingStep, let handle = pendingHandle {
            handle.lock()
            pendingHandle = nil
            state = .locked
            return
        }
        lock()
    }

    /// Restarts the inactivity timer while unlocked.
    func noteActivity() {
        guard isUnlocked else { return }
        let now = ContinuousClock.now
        if let last = lastActivity, now - last < .seconds(1), inactivityTask != nil { return }
        lastActivity = now
        let timeout = inactivityTimeout
        inactivityTask?.cancel()
        inactivityTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.lock()
        }
    }

    /// Sets the inactivity auto-lock; ignores values outside `inactivityChoices`.
    func setInactivityMinutes(_ minutes: Int) {
        guard Self.inactivityChoices.contains(minutes) else { return }
        defaults.set(minutes, forKey: Self.inactivityMinutesKey)
        inactivityMinutes = minutes
        timeoutOverride = nil
        lastActivity = nil
        noteActivity()
    }

    // MARK: Playback

    /// Registers a stop action that runs before the vault locks; returns the token to unregister.
    func registerPlayback(stop: @escaping () -> Void) -> UUID {
        let token = UUID()
        playbackStops[token] = stop
        return token
    }

    func unregisterPlayback(_ token: UUID) {
        playbackStops[token] = nil
    }

    private func stopPlayback() {
        let stops = Array(playbackStops.values)
        for stop in stops { stop() }
    }

    // MARK: Settings

    private var unlockedHandle: VaultHandle? {
        if case .unlocked(let handle) = state { return handle }
        return nil
    }

    /// The open vault for Enclave Link passes; nil while locked or during onboarding.
    var linkHandle: VaultHandle? { unlockedHandle }

    /// A vault came from Enclave Link (joined, or contents added): the lock screen follows.
    /// Its recovery key was shown on the device that created the vault.
    func vaultAppeared() {
        guard Self.vaultExists(at: root) else { return }
        defaults.set(true, forKey: Self.recoveryConfirmedKey)
        state = .locked
    }

    /// The joined vault was taken back before it was opened (Enclave Link): welcome screen.
    func joinedVaultRemoved() {
        guard !Self.vaultExists(at: root), !isUnlocked else { return }
        finishErase()
    }

    /// Re-wraps the vault key under a new password. Salt and KDF parameters are shared by all
    /// vaults on this device and stay as they are (crypto §6.7), so nothing is calibrated and
    /// the panic password stays on. In the main vault Face ID and PIN are turned off.
    /// Returns an error message.
    func changePassword(old: String, new: String) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        // Ignored by the core; the header keeps its parameters.
        let params = KdfParams(mKib: 65536, t: 3, p: 4)
        do {
            try await Task.detached(priority: .userInitiated) {
                try handle.changePassword(old: old, new: new, params: params)
            }.value
            refreshHandleState()
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    /// Replaces the recovery key; the old one stops working. Returns the new key.
    /// The core verifies the master password before it replaces the key.
    func rotateRecoveryKey(password: String) async -> Result<String, VaultFailure> {
        guard let handle = unlockedHandle, !isWorking else { return .failure(.init(Self.busyMessage)) }
        isWorking = true
        defer { isWorking = false }
        do {
            try await beforeKeyChange()
            let key = try await Task.detached(priority: .userInitiated) {
                try handle.rotateRecovery(password: password)
            }.value
            return .success(key)
        } catch {
            return .failure(.init(Self.message(for: error)))
        }
    }

    /// The core verifies the master password first.
    func setDuress(masterPassword: String, duress: String) async -> String? {
        let failure = await withHandle { try $0.setDuress(password: masterPassword, duressPassword: duress) }
        refreshHandleState()
        return failure
    }

    /// The core verifies the master password first.
    func disableDuress(masterPassword: String) async -> String? {
        let failure = await withHandle { try $0.disableDuress(password: masterPassword) }
        refreshHandleState()
        return failure
    }

    /// Ends read-only mode: the owner confirms the vault files as they are.
    func acceptCurrentState(password: String) async -> String? {
        let failure = await withHandle { try $0.acceptCurrentState(password: password) }
        refreshHandleState()
        return failure
    }

    /// Turns Face ID on after the master password was re-entered. Returns an error message.
    func enableBiometrics(password: String) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        let clock = clock
        let store = biometricStore
        do {
            try await Task.detached(priority: .userInitiated) {
                // Checked before the key is created; the core checks again.
                try handle.verifyPassword(password: password)
                var key = try store.createKey()
                defer { key.wipe() }
                do {
                    let (boot, now) = clock()
                    try handle.enableBiometric(password: password, bioKey: key, bootTime: boot, now: now)
                } catch {
                    store.deleteKey()
                    throw error
                }
            }.value
            refreshHandleState()
            return nil
        } catch BiometricKeyError.unavailable {
            return String(localized: "Face ID is not available on this device.")
        } catch is BiometricKeyError {
            return String(localized: "Face ID could not be set up.")
        } catch {
            return Self.message(for: error)
        }
    }

    /// Turns PIN unlock on after the master password was re-entered. Returns an error message.
    func enablePin(password: String, pin: String) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        guard UnlockPin.isValid(pin) else { return String(localized: "Enter six digits.") }
        isWorking = true
        defer { isWorking = false }
        let clock = clock
        let store = pinStore
        do {
            try await Task.detached(priority: .userInitiated) {
                // Checked before the key is created; the core checks again.
                try handle.verifyPassword(password: password)
                var secret = try store.createKey(pin: pin)
                defer { secret.wipe() }
                do {
                    let (boot, now) = clock()
                    try handle.enablePin(password: password, seSecret: secret, pin: pin, bootTime: boot, now: now)
                } catch {
                    store.deleteKey()
                    throw error
                }
            }.value
            refreshHandleState()
            return nil
        } catch is PinKeyError {
            return String(localized: "PIN unlock could not be set up. A device passcode is required.")
        } catch {
            return Self.message(for: error)
        }
    }

    /// Deletes the Secure Enclave key, the keychain item and the core slot.
    func disablePin() async -> String? {
        pinStore.deleteKey()
        let failure = await withHandle { try $0.disablePin() }
        refreshHandleState()
        return failure
    }

    /// Checks the master password of the unlocked vault; false for a wrong or the duress password.
    func verifyPassword(_ password: String) async -> Bool {
        guard let handle = unlockedHandle else { return false }
        return await Task.detached(priority: .userInitiated) {
            (try? handle.verifyPassword(password: password)) != nil
        }.value
    }

    /// Deletes the Secure Enclave key, the keychain item and the core slot.
    func disableBiometrics() async -> String? {
        let store = biometricStore
        store.deleteKey()
        resetBiometricFailures()
        let failure = await withHandle { try $0.disableBiometric() }
        refreshHandleState()
        return failure
    }

    // MARK: Erase

    /// Permanently destroys the vault after the master password was verified, removes the
    /// Secure Enclave key, resets the app defaults and returns to the start screen. In the
    /// Inner Enclave only the Inner Enclave goes; the app returns to the lock screen and keeps
    /// everything that belongs to the main vault.
    func eraseVault(password: String) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        imageCache.removeAll()
        stopPlayback()
        let isMain = handle.isMainVault()
        do {
            try await Task.detached(priority: .userInitiated) { try handle.erase(password: password) }.value
        } catch {
            if !Self.vaultExists(at: root) {
                finishErase()
            } else if handle.isLocked() {
                lock()
            }
            // A wrong password leaves the vault untouched and open.
            return Self.message(for: error)
        }
        if isMain {
            finishErase()
        } else {
            lock()
        }
        return nil
    }

    // MARK: Inner Enclave

    /// Main vault only: creates an Inner Enclave in a free slot after the master password was
    /// verified. Returns its recovery key. Never replaces one; fails if both are set up.
    func createInnerEnclave(password: String, innerPassword: String) async -> Result<String, VaultFailure> {
        guard let handle = unlockedHandle, !isWorking else { return .failure(.init(Self.busyMessage)) }
        isWorking = true
        defer { isWorking = false }
        do {
            try await beforeKeyChange()
            let key = try await Task.detached(priority: .userInitiated) {
                try handle.createInner(password: password, innerPassword: innerPassword)
            }.value
            return .success(key)
        } catch {
            let taken: Bool =
                switch error as? ZeError {
                case .PasswordInUse, .DuressEqualsPassword: true
                default: false
                }
            let message = taken ? Self.message(for: ZeError.PasswordInUse) : Self.message(for: error)
            return .failure(.init(message, isPasswordTaken: taken))
        }
    }

    /// Main vault only: deletes every Inner Enclave after the master password was verified,
    /// for lost passwords. Behaves the same whether or not one exists.
    func deleteInnerEnclaves(password: String) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try handle.deleteInnerVaults(password: password)
            }.value
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    private func finishErase() {
        if !linkStagingInUse {
            try? FileManager.default.removeItem(at: Self.linkStagingRoot(for: root))
        }
        biometricStore.deleteKey()
        pinStore.deleteKey()
        resetBiometricFailures()
        if let defaultsDomain { defaults.removePersistentDomain(forName: defaultsDomain) }
        SnapshotCleaner.removeSnapshots()
        cancelInactivityTimer()
        pendingHandle = nil
        pendingRecoveryKey = nil
        lockNotice = nil
        throttle.reset()
        duressEnabled = false
        biometricEnabled = false
        state = .noVault
    }

    private func withHandle(_ body: @escaping @Sendable (VaultHandle) throws -> Void) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        do {
            try await Task.detached(priority: .userInitiated) { try body(handle) }.value
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    // MARK: Backup

    /// Writes the encrypted backup to `url`; `progress` receives (done, total) on the main actor.
    func exportBackup(
        to url: URL, progress: @escaping @MainActor (UInt64, UInt64) -> Void
    ) async -> String? {
        guard let handle = unlockedHandle else { return Self.busyMessage }
        let callback = ClosureProgress { done, total in
            Task { @MainActor in progress(done, total) }
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                try handle.exportTo(path: url.path, progress: callback)
            }.value
            return nil
        } catch {
            return Self.backupMessage(for: error)
        }
    }

    /// Merges a backup of this vault into the open vault.
    func importBackup(from url: URL, secret: ImportSecret) async -> Result<ImportOutcome, VaultFailure> {
        guard let handle = unlockedHandle else { return .failure(.init(Self.busyMessage)) }
        noteActivity()
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try handle.importInto(path: url.path, secret: secret)
            }.value
            noteActivity()
            // The core turned duress off.
            duressEnabled = handle.isDuressEnabled()
            return .success(outcome)
        } catch {
            var different = false
            if let error = error as? ZeError, case .DifferentVault = error { different = true }
            return .failure(.init(Self.backupMessage(for: error), isDifferentVault: different))
        }
    }

    /// Replaces the open vault with a backup. The core verifies the master password and the
    /// whole backup before it erases anything; on success the vault is locked and the
    /// restored one opens with the backup's secret.
    func replaceFromBackup(currentPassword: String, url: URL, secret: ImportSecret) async -> String? {
        guard let handle = unlockedHandle, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        imageCache.removeAll()
        stopPlayback()
        do {
            try await Task.detached(priority: .userInitiated) {
                try handle.replaceFromBackup(currentPassword: currentPassword, path: url.path, secret: secret)
            }.value
        } catch {
            if !Self.vaultExists(at: root) {
                finishErase()
            } else if handle.isLocked() {
                lock()
            }
            // Anything before the erase leaves the vault untouched and open.
            return Self.replaceMessage(for: error)
        }
        // The quick-unlock slots of the old vault are gone; the owner holds the backup's recovery key.
        biometricStore.deleteKey()
        pinStore.deleteKey()
        resetBiometricFailures()
        SnapshotCleaner.removeSnapshots()
        cancelInactivityTimer()
        defaults.set(true, forKey: Self.recoveryConfirmedKey)
        duressEnabled = false
        biometricEnabled = false
        pinEnabled = false
        lockNotice = Self.restoreNotice
        state = .locked
        return nil
    }

    /// Restores a backup into the empty vault directory of a fresh install.
    func restoreBackup(from url: URL, secret: ImportSecret) async -> String? {
        guard case .noVault = state, !isWorking else { return Self.busyMessage }
        isWorking = true
        defer { isWorking = false }
        let root = root
        do {
            try Self.prepareRoot(root)
            _ = try await Task.detached(priority: .userInitiated) {
                try vaultImportFrom(root: root.path, exportPath: url.path, secret: secret)
            }.value
            // The owner already holds a recovery key of this vault; do not force a new one.
            defaults.set(true, forKey: Self.recoveryConfirmedKey)
            lockNotice = Self.duressResetNotice
            state = .locked
            return nil
        } catch {
            return Self.backupMessage(for: error)
        }
    }

    // MARK: Helpers

    func noteImportCancelledByLock() {
        lockNotice = String(localized: "Import cancelled because the vault was locked.")
    }

    private func open(_ handle: VaultHandle) {
        lockNotice = nil
        throttle.reset()
        lastIntruderPhoto = nil
        state = .unlocked(handle)
        refreshHandleState()
        noteActivity()
        Task { await keepIntruderPhotos(handle) }
    }

    // MARK: Intruder photos (crypto §12)

    /// After a failed attempt: one front-camera frame, sealed at once to the intruder key.
    /// Only with Premium, the feature on and camera access granted; never prompts.
    private func photographIntruder(_ attempt: IntruderAttempt) {
        guard intruderPhotosAllowed(), vaultIntruderEnabled(root: root.path), IntruderCamera.isAuthorized else {
            return
        }
        if attempt == .password || attempt == .recovery, let last = lastIntruderPhoto,
            Date().timeIntervalSince(last) < Self.intruderPhotoInterval
        {
            return
        }
        lastIntruderPhoto = Date()
        let root = root
        let at = UInt64((Date().timeIntervalSince1970 * 1000).rounded())
        intruderCapture = Task.detached(priority: .userInitiated) {
            guard let jpeg = await IntruderCamera.capture() else { return }
            _ = try? vaultCaptureIntruder(root: root.path, atMs: at, attempt: attempt, jpeg: jpeg)
        }
    }

    /// After unlock: keeps the sealed photos as intruder items and reports them once.
    private func keepIntruderPhotos(_ handle: VaultHandle) async {
        guard !isReadOnly else { return }
        let kept = await Task.detached(priority: .userInitiated) { () -> IntruderReport? in
            guard let pending = try? handle.pendingIntruders() else { return nil }
            let pipeline = ImportPipeline(handle: handle)
            var entries: [IntruderReport.Entry] = []
            for photo in pending.photos {
                guard let id = try? pipeline.importIntruder(photo) else { continue }
                entries.append(.init(id: id, attempt: photo.attempt,
                    date: Date(timeIntervalSince1970: Double(photo.atMs) / 1000),
                    image: UIImage(data: photo.jpeg)))
            }
            try? handle.discardPendingIntruders()
            return entries.isEmpty ? nil : IntruderReport(entries: entries.reversed())
        }.value
        guard let kept, case .unlocked(let current) = state, current === handle else { return }
        intruderReport = kept
    }

    /// Turns intruder photos on or off in the open vault.
    func setIntruderPhotos(_ on: Bool) async -> Bool {
        guard let handle = unlockedHandle else { return false }
        let ok = await Task.detached(priority: .userInitiated) {
            (try? on ? handle.enableIntruder() : handle.disableIntruder()) != nil
        }.value
        intruderEnabled = vaultIntruderEnabled(root: root.path)
        return ok
    }

    /// Reads the duress and Face ID state from the open vault.
    private func refreshHandleState() {
        isMainVault = unlockedHandle?.isMainVault() ?? true
        vaultSlot = unlockedHandle?.vaultSlot() ?? 0
        intruderEnabled = isMainVault && vaultIntruderEnabled(root: root.path)
        duressEnabled = unlockedHandle?.isDuressEnabled() ?? false
        isReadOnly = unlockedHandle?.isReadOnly() ?? false
        refreshBiometricState()
        refreshPinState()
    }

    /// Like `refreshBiometricState` for the PIN.
    private func refreshPinState() {
        let hasKey = pinStore.hasKey
        let hasSlot = vaultIsPinEnabled(root: root.path)
        if hasKey != hasSlot {
            pinStore.deleteKey()
            try? vaultRemovePin(root: root.path)
        }
        pinEnabled = hasKey && hasSlot
        let corePaused = vaultIsPinPaused(root: root.path)
        if pinEnabled, pinStore.isPaused != corePaused {
            // Half paused (the app was killed mid-attempt): treat it as a wrong PIN.
            pinStore.pause()
            try? vaultPauseAfterWrongPin(root: root.path)
        }
        pinPaused = pinEnabled && (pinStore.isPaused || vaultIsPinPaused(root: root.path))
    }

    /// Keychain and core slot together; the core slot alone would already block the PIN.
    private func pausePin() {
        guard pinEnabled else { return }
        pinStore.pause()
        try? vaultPausePin(root: root.path)
        refreshPinState()
    }

    /// A wrong PIN: PIN and Face ID wait for the master password (crypto §12).
    private func pauseAfterWrongPin() {
        guard pinEnabled else { return }
        pinStore.pause()
        try? vaultPauseAfterWrongPin(root: root.path)
        refreshPinState()
        refreshBiometricState()
    }

    /// After a password or recovery unlock; the core has already reactivated its slot.
    private func resumePin() {
        pinStore.resume()
        refreshPinState()
        refreshBiometricState()
    }

    /// Face ID counts as enabled only if the keychain item and the core slot both exist;
    /// a leftover on one side is removed. A slot paused by a wrong PIN still exists, but Face ID
    /// is not offered until the master password resumes it.
    private func refreshBiometricState() {
        let hasKey = biometricStore.hasKey
        let paused = vaultIsBiometricPaused(root: root.path)
        let hasSlot = paused || vaultIsBiometricEnabled(root: root.path)
        if hasKey != hasSlot {
            biometricStore.deleteKey()
            try? vaultRemoveBiometric(root: root.path)
        }
        biometricEnabled = hasKey && hasSlot && !paused
    }

    private func cancelInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = nil
        lastActivity = nil
    }

    /// Creates the vault directory with complete file protection; also tightens an existing one.
    nonisolated static func prepareRoot(_ root: URL) throws {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: attributes)
        }
        try fm.setAttributes(attributes, ofItemAtPath: root.path)
    }

    private static var busyMessage: String { String(localized: "Please wait before trying again.") }

    /// Shown after every restore or import: the core always turns duress off.
    nonisolated static var duressResetNotice: String {
        String(localized: "The panic password was turned off.")
    }

    private static var restoreNotice: String {
        String(localized: "Backup restored. Unlock with the password from that backup.") + " " + duressResetNotice
    }

    /// Messages for replacing the vault; the core reports a wrong master password and a
    /// wrong backup password alike.
    nonisolated static func replaceMessage(for error: Error) -> String {
        guard let error = error as? ZeError else { return message(for: error) }
        return switch error {
        case .WrongPassword:
            String(localized: "Wrong master password or backup password.")
        default:
            backupMessage(for: error)
        }
    }

    /// Messages for export and import errors.
    nonisolated static func backupMessage(for error: Error) -> String {
        guard let error = error as? ZeError else { return message(for: error) }
        return switch error {
        case .WrongPassword:
            String(localized: "The password does not match this backup.")
        case .WrongRecoveryKey:
            String(localized: "The recovery key does not match this backup.")
        case .DifferentVault:
            String(localized: "This backup is from another vault.")
        case .ExportFormat, .ExportConflict:
            String(localized: "The backup file is damaged or was changed.")
        case .ReadOnly, .Locked:
            String(localized: "The vault is locked or read-only.")
        default:
            message(for: error)
        }
    }

    nonisolated static func message(for error: Error) -> String {
        if let failure = error as? VaultFailure { return failure.message }
        guard let error = error as? ZeError else {
            return String(localized: "Something went wrong.")
        }
        return switch error {
        case .RecoveryKeyFormat, .RecoveryKeyChecksum, .WrongRecoveryKey:
            String(localized: "This recovery key is not valid.")
        case .HeaderTampered, .HeaderFormat, .Corrupt, .JournalCorrupt, .RollbackDetected,
            .NotAVault:
            String(localized: "The vault could not be verified. Its data may be damaged or changed.")
        case .Io, .Exists:
            String(localized: "The vault could not be read or written.")
        case .BiometricExpired:
            biometricExpiredMessage
        case .PinExpired:
            pinExpiredMessage
        case .PinInvalid:
            wrongPinMessage
        case .EmptyPassword:
            String(localized: "Enter a password.")
        case .WrongPassword:
            String(localized: "Wrong master password.")
        case .DuressEqualsPassword:
            String(localized: "The panic password must differ from your master password.")
        case .PasswordInUse:
            String(localized: "This password cannot be used.")
        case .NoFreeSlot:
            String(localized: "There are already 2 Inner Enclaves.")
        case .RemoteUnavailable:
            String(localized: "No internet connection.")
        case .RemoteQuota:
            String(localized: "iCloud storage is full")
        case .RemoteOccupied:
            String(localized: "iCloud already holds another vault.")
        case .RemoteEmpty:
            String(localized: "There is no vault in iCloud.")
        default:
            String(localized: "Something went wrong.")
        }
    }
}

/// Intruder photos kept at the last unlock, newest first.
struct IntruderReport: Identifiable {
    struct Entry: Identifiable {
        let id: String
        let attempt: IntruderAttempt
        let date: Date
        let image: UIImage?
    }

    let id = UUID()
    let entries: [Entry]
}
